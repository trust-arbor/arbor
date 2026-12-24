defmodule Arbor.LLM.ToolLoop do
  @moduledoc """
  Multi-turn tool-use loop for the unified LLM client.

  Sends a request with tools, executes any tool calls the LLM makes,
  feeds results back, and repeats until the LLM produces a final text
  response or a turn limit is reached.

  ## Options

    * `:max_turns` - Maximum tool-use round trips (default: 50)
    * `:workdir` - Working directory for file operations (default: ".")
    * `:on_tool_call` - Optional callback `fn name, args, result -> :ok end`
    * `:tools` - Tool definitions (default: the configured host executor's `definitions/0`)
    * `:tool_executor` - Module implementing `execute/4` (default: the configured host executor)
    * `:authorization` - Marks a run carrying host authorization. Requires immutable
      `:execution_principal`, `:caller_id`, `:author_id`, `:task_id`, and
      `:session_id` bindings (the last two may be `nil`).
    * `:run_authorization` - Opaque immutable run authority from the host
      (when present). Forwarded unchanged on every tool executor invocation;
      ToolLoop does not inspect or reconstruct it.
    * `:execution_manifest`, `:execution_manifest_digest`,
      `:pinned_action_bindings`, `:pinned_handler_bindings` - Immutable
      execution-binding fields forwarded alongside identity when present.
    * `:terminal_tools` - Optional closed list of tool names that submit a final
      structured result. A successful sole terminal-tool call terminates the
      loop immediately and returns ONLY that action result as
      `PipelineResponse.content` (never accumulated prose). A failed terminal
      call may be returned to the model for correction. Free-form final text
      and normal `max_turns` exhaustion each allow exactly one reserved
      terminal-only LLM request (forced `tool_choice`, terminal definitions
      only, prior conversation preserved); a second miss fails closed. Invalid,
      mixed, or multiple calls during that reserved request fail closed with a
      typed diagnostic. Mixed or multiple terminal submissions during ordinary
      rounds fail closed as ambiguous. Absent/`[]` preserves existing free-form
      final-text / max_turns wrap-up behavior.
    * `:on_steer_check` - Optional process-local arity-1 callback invoked exactly
      once after each completed tool round with
      `{attempt_ref, positive_boundary_sequence}`. It returns `:none` or
      `{:ok, [%Arbor.Contracts.Session.SteeringMessage{}]}`. A closed
      `{:error, :steering_read_ambiguous}` Session-read result maps to
      `{:steering_delivery_ambiguous, :session_read}`. Accepted messages are
      atomically bounded, appended as user messages in order, joined into
      aggregate tool/provider taint, and audited without content.
    * `:llm_call_authorizer` - Optional process-local arity-1 or arity-2 callback
      invoked immediately before every individual `Client.complete/3` or
      `Client.complete_streaming/4` attempt (including stream-not-supported
      fallback, max-turn wrap-up, empty-final retry, and terminal-only
      correction). Arity 1 receives the exact `%Arbor.LLM.Request{}`. Arity 2
      also receives the current exact `%Arbor.Contracts.Security.Taint{}`;
      absent `:tool_taint` is conservatively represented as untrusted/internal/
      unverified. Only exact `:allow` admits the attempt. Absent preserves
      current behavior. Present nil/malformed/deny/pending-like/raise/throw/exit
      fails closed with
      `{:llm_call_authorization_failed, reason}` and zero external calls for
      that attempt. Never forwarded to adapters, executors, requests, responses,
      signals, or logs.
    * `:tool_taint` - Optional exact `%Arbor.Contracts.Security.Taint{}` label
      for model-produced tool calls. When present, it is forwarded to every
      executor invocation as aggregate `:taint` plus a complete `:param_taint`
      map covering every normalized argument key. It is process-local and is
      never forwarded to an LLM client or provider adapter. A malformed present
      value fails closed; absence preserves the legacy behavior.

  ## Logs and signals

  At `:info` and above the log carries names, counts, sizes, outcomes and the
  shape of a failure, never model output or a tool's result. Short previews of
  the reasoning and of each result are logged at `:debug` only, after
  `Arbor.Common.SensitiveData.redact_secrets/1`.

  The `:tool_loop_response` and `:tool_call_completed` signals carry a
  `:sensitivity` label: the provider gate's classification of the request, raised
  by what the model answered and the tool returned. Their preview keys
  (`:text_preview`, `:args_preview`, `:result_preview`) are present only when the
  label is `:public`, and are redacted then too. What cannot be classified is
  `:restricted`.

  ## Example

      tools = HostTools.definitions()
      request = %Request{
        provider: "your-provider",
        model: "your-model",
        messages: [Message.new(:system, "..."), Message.new(:user, "...")],
        tools: tools
      }
      {:ok, response} = ToolLoop.run(client, request, workdir: "/path/to/project")
  """

  alias Arbor.Common.SensitiveData
  alias Arbor.Contracts.Pipeline.Response, as: PipelineResponse
  alias Arbor.Contracts.Security.Taint
  alias Arbor.Contracts.Session.SteeringMessage
  alias Arbor.Contracts.Tool.CallFailure

  alias Arbor.LLM.Client

  alias Arbor.LLM.Config

  alias Arbor.LLM.ContentPart

  alias Arbor.LLM.ExternalTerm

  alias Arbor.LLM.Message

  alias Arbor.LLM.ProviderRegistry

  alias Arbor.LLM.Request

  alias Arbor.LLM.ResponseBudget

  alias Arbor.LLM.ToolResultBudget

  @prompt_sanitizer Arbor.Common.PromptSanitizer

  @preview_chars 201
  @reasoning_preview_chars 1_200
  @preview_scan_bytes 16_384
  @args_preview_max_args 16

  @default_max_turns 50
  @terminal_diagnostic_max_tool_names 8
  @terminal_diagnostic_max_tool_name_bytes 128
  @terminal_diagnostic_tool_name_re ~r/^[A-Za-z][A-Za-z0-9_.\/-]*$/
  @decoded_json_limits [
    max_bytes: 1_048_576,
    max_nodes: 10_000,
    max_depth: 32,
    max_map_keys: 2_000,
    max_list_items: 10_000
  ]

  @spec run(Client.t(), Request.t(), keyword()) ::
          {:ok, PipelineResponse.t()} | {:error, term()}
  def run(client, %Request{} = request, opts \\ []) do
    with :ok <- validate_credential_exclusivity(opts),
         :ok <-
           validate_memory_write_runtime(client, request, Keyword.get(opts, :memory_write_policy)),
         {:ok, identity} <- execution_identity(opts),
         {:ok, tool_taint} <- normalize_tool_taint(opts),
         {:ok, steer_check} <- normalize_steer_check(opts),
         {:ok, terminal_tools} <- normalize_terminal_tools(Keyword.get(opts, :terminal_tools)),
         {:ok, tool_executor, tools} <- tool_configuration(opts) do
      max_turns = Keyword.get(opts, :max_turns, @default_max_turns)
      workdir = Keyword.get(opts, :workdir, ".")
      on_tool_call = Keyword.get(opts, :on_tool_call)
      signer = Keyword.get(opts, :signer)
      signing_authority_present? = Keyword.has_key?(opts, :signing_authority)
      signing_authority = Keyword.get(opts, :signing_authority)

      case ensure_terminal_tools_subset(terminal_tools, tools) do
        :ok ->
          request = %{request | tools: tools}

          run_loop(
            client,
            request,
            opts,
            identity,
            max_turns,
            workdir,
            on_tool_call,
            tool_executor,
            signer,
            signing_authority,
            signing_authority_present?,
            terminal_tools,
            tools,
            tool_taint,
            steer_check
          )

        {:error, _} = error ->
          error
      end
    end
  end

  # The host's default catalog remains independent of an explicit executor
  # override, as it was before extraction. Standalone callers can supply both.
  defp tool_configuration(opts) do
    default = Config.tool_executor()
    executor = Keyword.get(opts, :tool_executor, default)

    if collaborator?(executor, :execute, 4) do
      case Keyword.fetch(opts, :tools) do
        {:ok, tools} ->
          {:ok, executor, tools}

        :error ->
          if collaborator?(default, :definitions, 0),
            do: {:ok, executor, apply(default, :definitions, [])},
            else: {:error, :tool_definitions_unavailable}
      end
    else
      {:error, :tool_executor_unavailable}
    end
  end

  defp collaborator?(module, function, arity) do
    is_atom(module) and module not in [nil, true, false] and
      Code.ensure_loaded?(module) and function_exported?(module, function, arity)
  end

  # The legacy "acp" provider launches native tools through Client, even when
  # the runtime label is "arbor". Provider and client stay unchanged throughout
  # this loop, including correction and wrap-up requests; provider fallbacks
  # enter run/3 again and must pass this admission before any adapter call.
  defp validate_memory_write_runtime(_client, _request, nil), do: :ok

  defp validate_memory_write_runtime(client, request, _restricted) do
    provider = if is_nil(request.provider), do: client.default_provider, else: request.provider

    if (is_atom(provider) or is_binary(provider)) and
         ProviderRegistry.normalize(provider) == "acp" do
      {:error, :memory_write_policy_runtime_unsupported}
    else
      :ok
    end
  end

  defp run_loop(
         client,
         request,
         opts,
         identity,
         max_turns,
         workdir,
         on_tool_call,
         tool_executor,
         signer,
         signing_authority,
         signing_authority_present?,
         terminal_tools,
         tools,
         tool_taint,
         steer_check
       ) do
    loop(client, request, opts, %{
      max_turns: max_turns,
      workdir: workdir,
      on_tool_call: on_tool_call,
      tool_executor: tool_executor,
      agent_id: identity.execution_principal,
      executor_opts: identity.executor_opts,
      signer: signer,
      signing_authority: signing_authority,
      signing_authority_present?: signing_authority_present?,
      prompt_sanitizer_nonce:
        Keyword.get_lazy(opts, :prompt_sanitizer_nonce, fn ->
          @prompt_sanitizer.generate_nonce()
        end),
      turn: 0,
      total_usage: %{prompt_tokens: 0, completion_tokens: 0, total_tokens: 0},
      # Turn time budget. A chat turn's wall clock is dominated by PROVIDER
      # round trips, not Arbor: measured 2026-08-25, the whole DOT pipeline
      # around the call (build_prompt/select_mode/memory_checks/start) came to
      # ~290ms against a 20-25s call_llm. Per-round `llm_ms` already went out as
      # a signal, but nothing made the split legible in a log, so "the chat is
      # slow" could not be attributed without a dashboard. Accumulate here and
      # print one line per round.
      llm_ms_total: 0,
      tool_ms_total: 0,
      llm_calls: 0,
      discovered_tools: [],
      accumulated_text: "",
      tool_result_budget: ToolResultBudget.new(),
      # Steering authority remains process-local. One opaque attempt reference
      # scopes every positive boundary sequence for this ToolLoop.run/3 call.
      on_steer_check: steer_check,
      steering_attempt_ref: make_ref(),
      steering_boundary_sequence: 0,
      steering_message_count: 0,
      steering_byte_count: 0,
      steering_accepted?: false,
      # Per-tool CONSECUTIVE failure counter (reset on success). Backs the runaway guard:
      # exponential backoff before retrying a recently-failed tool, and a hard cap that stops
      # executing a tool that keeps failing so a broken/rate-limited tool can't loop forever.
      tool_failures: %{},
      # {tool name, argument digest} of calls whose outcome was unknown on a tool
      # not declared safe to repeat. An identical call is refused for the rest of
      # this run instead of being re-run after backoff: it may already have taken
      # effect (the live counterpart of EffectRecoveryCore's indeterminate effect).
      indeterminate_calls: MapSet.new(),
      terminal_tools: terminal_tools,
      terminal_correction_attempted: false,
      tool_taint: tool_taint,
      # Label of the current round for signals; unknown until the model answers.
      sensitivity: :restricted,
      # Full tool set retained so a terminal-only correction turn can be built without
      # losing non-terminal tools from the original request.
      all_tools: tools
    })
  end

  defp normalize_steer_check(opts) when is_list(opts) do
    case Keyword.fetch(opts, :on_steer_check) do
      :error ->
        {:ok, nil}

      {:ok, check} when is_function(check, 1) ->
        {:ok, check}

      {:ok, _malformed} ->
        {:error, {:invalid_steering_callback, :expected_arity_1}}
    end
  end

  defp normalize_steer_check(_opts),
    do: {:error, {:invalid_steering_callback, :expected_keyword_options}}

  defp ensure_terminal_tools_subset(terminals, tools) do
    cond do
      not is_struct(terminals, MapSet) ->
        :ok

      MapSet.size(terminals) == 0 ->
        :ok

      true ->
        available = MapSet.new(callable_tool_names(tools))
        missing = MapSet.difference(terminals, available)

        if MapSet.size(missing) == 0 do
          :ok
        else
          {:error, {:terminal_tools_not_in_resolved_tools, Enum.sort(MapSet.to_list(missing))}}
        end
    end
  end

  defp validate_credential_exclusivity(opts) do
    if Keyword.has_key?(opts, :signing_authority) and Keyword.has_key?(opts, :signer) do
      {:error, :mixed_signing_credentials}
    else
      :ok
    end
  end

  defp normalize_tool_taint(opts) when is_list(opts) do
    case Keyword.fetch(opts, :tool_taint) do
      :error ->
        {:ok, nil}

      {:ok, %Taint{} = taint} ->
        if valid_tool_taint?(taint), do: {:ok, taint}, else: {:error, :invalid_tool_taint}

      {:ok, _malformed} ->
        {:error, :invalid_tool_taint}
    end
  end

  defp normalize_tool_taint(_opts), do: {:error, :invalid_tool_taint}

  defp valid_tool_taint?(taint) do
    Enum.sort(Map.keys(taint)) == Enum.sort(Map.keys(%Taint{})) and
      Map.get(taint, :level) in Taint.levels() and
      Map.get(taint, :sensitivity) in Taint.sensitivities() and
      is_integer(Map.get(taint, :sanitizations)) and
      Map.get(taint, :sanitizations) in 0..255 and
      Map.get(taint, :confidence) in Taint.confidences() and
      (is_nil(Map.get(taint, :source)) or is_binary(Map.get(taint, :source))) and
      is_list(Map.get(taint, :chain)) and Enum.all?(Map.get(taint, :chain), &is_binary/1)
  end

  # Closed list of terminal tool names as a MapSet. Absent / empty / nil => disabled.
  # Names stay binaries — never converted to atoms.
  defp normalize_terminal_tools(nil), do: {:ok, MapSet.new()}
  defp normalize_terminal_tools([]), do: {:ok, MapSet.new()}

  defp normalize_terminal_tools(names) when is_list(names) do
    Enum.reduce_while(names, {:ok, MapSet.new()}, fn name, {:ok, acc} ->
      case normalize_terminal_tool_name(name) do
        {:ok, normalized} -> {:cont, {:ok, MapSet.put(acc, normalized)}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp normalize_terminal_tools(csv) when is_binary(csv) do
    csv
    |> String.split(",", trim: true)
    |> normalize_terminal_tools()
  end

  defp normalize_terminal_tools(_), do: {:error, :invalid_terminal_tools}

  defp normalize_terminal_tool_name(name) when is_binary(name) do
    trimmed = String.trim(name)

    cond do
      trimmed == "" ->
        {:error, :invalid_terminal_tool_name}

      not String.valid?(trimmed) ->
        {:error, :invalid_terminal_tool_name}

      String.contains?(trimmed, <<0>>) ->
        {:error, :invalid_terminal_tool_name}

      byte_size(trimmed) > 128 ->
        {:error, :invalid_terminal_tool_name}

      # Tool names are action identifiers (letters, digits, underscore, hyphen, dot).
      Regex.match?(~r/^[A-Za-z][A-Za-z0-9_.\/-]*$/, trimmed) ->
        {:ok, trimmed}

      true ->
        {:error, :invalid_terminal_tool_name}
    end
  end

  defp normalize_terminal_tool_name(_), do: {:error, :invalid_terminal_tool_name}

  defp terminal_tools_enabled?(%{terminal_tools: tools}) when is_struct(tools, MapSet),
    do: MapSet.size(tools) > 0

  defp terminal_tools_enabled?(_), do: false

  # Classify a tool-call round under a terminal-tool contract.
  # :continue — no terminal tools involved (or failed sole terminal; model may correct)
  # {:terminal_success, content} — sole successful terminal submission
  # {:error, reason} — ambiguous mixed/multiple terminal submissions
  defp classify_terminal_round(_tool_calls, _tool_results, terminals)
       when not is_struct(terminals, MapSet) do
    :continue
  end

  defp classify_terminal_round(tool_calls, tool_results, terminals) do
    if MapSet.size(terminals) == 0 do
      :continue
    else
      terminal_calls =
        Enum.filter(tool_calls, fn tc -> MapSet.member?(terminals, tc.name) end)

      non_terminal_calls =
        Enum.reject(tool_calls, fn tc -> MapSet.member?(terminals, tc.name) end)

      cond do
        terminal_calls == [] ->
          :continue

        length(terminal_calls) > 1 or non_terminal_calls != [] ->
          {:error, :ambiguous_terminal_tool_submission}

        true ->
          [tc] = terminal_calls

          case Enum.find(tool_results, fn {_id, name, _result} -> name == tc.name end) do
            {_id, _name, {:ok, :pending_approval, _proposal_id}} ->
              :continue

            {_id, _name, {:ok, result}} ->
              case terminal_result_content(result) do
                {:ok, content} -> {:terminal_success, content}
                {:error, reason} -> {:error, reason}
              end

            {_id, _name, {:error, _reason}} ->
              # Failed sole terminal call is returned to the model for correction.
              :continue

            nil ->
              {:error, :ambiguous_terminal_tool_submission}

            {_id, _name, _invalid_result} ->
              {:error, :invalid_terminal_tool_result}
          end
      end
    end
  end

  defp terminal_result_content(content) when is_binary(content) and content != "" do
    case ToolResultBudget.account(content, ToolResultBudget.new()) do
      {:ok, _budget} -> {:ok, content}
      {:error, _reason} = error -> error
    end
  end

  defp terminal_result_content(map) when is_map(map) do
    case ToolResultBudget.encode(map, ToolResultBudget.new()) do
      {:ok, json, _budget} -> {:ok, json}
      {:error, _reason} = error -> error
    end
  end

  defp terminal_result_content(_), do: {:error, :invalid_terminal_tool_result}

  defp terminal_correction_request(request, state) do
    terminal_names = MapSet.to_list(state.terminal_tools)
    terminal_tool_defs = filter_tools_by_names(state.all_tools || request.tools, terminal_names)

    tool_choice =
      case terminal_names do
        [single] ->
          %{"type" => "function", "function" => %{"name" => single}}

        _ ->
          "required"
      end

    names_csv = Enum.join(terminal_names, ", ")

    # Covers both free-form final replies and normal max_turns exhaustion:
    # the reserved call is the only chance left to submit via a terminal tool.
    correction_msg =
      Message.new(
        :user,
        "A terminal tool submission is required to complete this turn. " <>
          "Either you replied with free-form text, or normal tool-call rounds are exhausted. " <>
          "Call exactly one of these tools now with the required arguments and " <>
          "do not emit free-form final text or non-terminal tool calls: #{names_csv}."
      )

    %{
      request
      | tools: terminal_tool_defs,
        tool_choice: tool_choice,
        messages: request.messages ++ [correction_msg]
    }
  end

  defp filter_tools_by_names(tools, names) when is_list(tools) and is_list(names) do
    allowed = MapSet.new(names)

    Enum.filter(tools, fn
      %{"function" => %{"name" => name}} -> MapSet.member?(allowed, name)
      %{function: %{name: name}} -> MapSet.member?(allowed, name)
      _ -> false
    end)
  end

  defp filter_tools_by_names(_tools, _names), do: []

  defp ambiguous_terminal_call_shape?(tool_calls, terminals)
       when is_list(tool_calls) and is_struct(terminals, MapSet) do
    terminal_count =
      Enum.count(tool_calls, fn tc -> MapSet.member?(terminals, tc.name) end)

    terminal_count > 1 or (terminal_count == 1 and length(tool_calls) > 1)
  end

  defp ambiguous_terminal_call_shape?(_tool_calls, _terminals), do: false

  defp reserved_terminal_call_diagnostic(
         tool_calls,
         %{terminal_correction_attempted: true, terminal_tools: terminals}
       )
       when is_list(tool_calls) and is_struct(terminals, MapSet) do
    call_count = length(tool_calls)

    terminal_call_count =
      Enum.count(tool_calls, fn call ->
        MapSet.member?(terminals, Map.get(call, :name))
      end)

    case reserved_terminal_call_shape(call_count, terminal_call_count) do
      :valid ->
        nil

      call_shape ->
        tool_calls
        |> bounded_tool_call_names()
        |> Map.merge(%{
          call_shape: call_shape,
          tool_call_count: call_count,
          terminal_tool_call_count: terminal_call_count,
          non_terminal_tool_call_count: call_count - terminal_call_count
        })
    end
  end

  defp reserved_terminal_call_diagnostic(_tool_calls, _state), do: nil

  defp reserved_terminal_call_shape(1, 1), do: :valid
  defp reserved_terminal_call_shape(0, 0), do: :missing_tool_calls
  defp reserved_terminal_call_shape(1, 0), do: :single_non_terminal

  defp reserved_terminal_call_shape(call_count, 0) when call_count > 1,
    do: :multiple_non_terminal

  defp reserved_terminal_call_shape(call_count, call_count) when call_count > 1,
    do: :multiple_terminal

  defp reserved_terminal_call_shape(_call_count, _terminal_call_count),
    do: :mixed_terminal_and_non_terminal

  defp bounded_tool_call_names(tool_calls) do
    {tool_names, redacted_count} =
      tool_calls
      |> Enum.take(@terminal_diagnostic_max_tool_names)
      |> Enum.map_reduce(0, fn call, redacted_count ->
        case safe_diagnostic_tool_name(Map.get(call, :name)) do
          {:ok, name} -> {name, redacted_count}
          :error -> {"<invalid-tool-name>", redacted_count + 1}
        end
      end)

    omitted_count = max(length(tool_calls) - @terminal_diagnostic_max_tool_names, 0)

    %{
      tool_names: tool_names,
      tool_names_truncated: omitted_count > 0,
      tool_names_omitted_count: omitted_count,
      tool_names_redacted_count: redacted_count
    }
  end

  defp safe_diagnostic_tool_name(name) when is_binary(name) do
    if String.valid?(name) and byte_size(name) <= @terminal_diagnostic_max_tool_name_bytes and
         Regex.match?(@terminal_diagnostic_tool_name_re, name) do
      {:ok, name}
    else
      :error
    end
  end

  defp safe_diagnostic_tool_name(_name), do: :error

  # Tool and argument names are the model's text too. One that does not read as a
  # name is output, so diagnostics say only that it was malformed.
  defp diagnostic_name(name) do
    case safe_diagnostic_tool_name(name) do
      {:ok, name} -> name
      :error -> "<invalid-tool-name>"
    end
  end

  defp execution_identity(opts) do
    if Keyword.get(opts, :authorization, false) == true do
      authorized_execution_identity(opts)
    else
      execution_principal = Keyword.get(opts, :agent_id, "system")

      executor_opts =
        [agent_id: execution_principal]
        |> maybe_put_executor_opt(:caller_id, Keyword.get(opts, :caller_id))
        |> maybe_put_executor_opt(:author_id, Keyword.get(opts, :author_id))
        |> maybe_put_executor_opt(:task_id, Keyword.get(opts, :task_id))
        |> maybe_put_executor_opt(:session_id, Keyword.get(opts, :session_id))
        |> maybe_put_executor_opt(:memory_write_policy, Keyword.get(opts, :memory_write_policy))
        |> Keyword.merge(Keyword.take(opts, [:conversation_source]))

      {:ok, %{execution_principal: execution_principal, executor_opts: executor_opts}}
    end
  end

  defp authorized_execution_identity(opts) do
    with {:ok, execution_principal} <- required_identity(opts, :execution_principal),
         {:ok, caller_id} <- required_identity(opts, :caller_id),
         {:ok, author_id} <- required_identity(opts, :author_id),
         {:ok, task_id} <- required_scope_binding(opts, :task_id),
         {:ok, session_id} <- required_scope_binding(opts, :session_id) do
      {:ok,
       %{
         execution_principal: execution_principal,
         executor_opts:
           [
             execution_principal: execution_principal,
             agent_id: execution_principal,
             caller_id: caller_id,
             author_id: author_id,
             task_id: task_id,
             session_id: session_id
           ]
           |> forward_immutable_execution_bindings(opts)
       }}
    end
  end

  defp required_identity(opts, key) do
    case Keyword.fetch(opts, key) do
      {:ok, value} ->
        validate_authorized_id(value, key)

      :error ->
        {:error, {:missing_authorized_tool_binding, key}}
    end
  end

  defp required_scope_binding(opts, key) do
    case Keyword.fetch(opts, key) do
      {:ok, nil} ->
        {:ok, nil}

      {:ok, value} ->
        validate_authorized_id(value, key)

      :error ->
        {:error, {:missing_authorized_tool_binding, key}}
    end
  end

  defp validate_authorized_id(value, key) when is_binary(value) do
    if String.valid?(value) do
      trimmed = String.trim(value)

      if trimmed != "" and not String.contains?(trimmed, <<0>>) do
        {:ok, trimmed}
      else
        {:error, {:invalid_authorized_tool_binding, key}}
      end
    else
      {:error, {:invalid_authorized_tool_binding, key}}
    end
  end

  defp validate_authorized_id(_value, key), do: {:error, {:invalid_authorized_tool_binding, key}}

  defp forward_immutable_execution_bindings(executor_opts, opts) do
    # :run_authorization is an opaque immutable value from the authorized run
    # (typically %RunAuthorization{} from arbor_orchestrator). Forward it
    # unchanged so nested action execution can project lineage digests. Do not
    # inspect, reconstruct, or depend on its module from arbor_llm.
    Enum.reduce(
      [
        :run_authorization,
        :execution_manifest,
        :execution_manifest_digest,
        :pinned_action_bindings,
        :pinned_handler_bindings,
        :memory_write_policy,
        :conversation_source,
        :signing_authority
      ],
      executor_opts,
      fn key, acc ->
        if Keyword.has_key?(opts, key),
          do: Keyword.put(acc, key, Keyword.fetch!(opts, key)),
          else: acc
      end
    )
  end

  defp maybe_put_executor_opt(opts, _key, nil), do: opts
  defp maybe_put_executor_opt(opts, key, value), do: Keyword.put(opts, key, value)

  defp loop(client, request, opts, state) do
    client
    |> do_loop(request, opts, state)
    |> maybe_wrap_steering_error(state)
  end

  defp do_loop(client, request, opts, %{turn: turn, max_turns: max} = state)
       when turn >= max do
    if terminal_tools_enabled?(state) do
      if state.terminal_correction_attempted do
        # Reservation already consumed (or exhausted again after the reserved call).
        {:error, {:terminal_tool_submission_required, turn, state.total_usage}}
      else
        # After normal max_turns exhaustion, reserve exactly one terminal-only LLM
        # request. Do not fall back to free-form text under a terminal contract.
        require Logger

        Logger.info(
          "[ToolLoop] Hit #{max} turn limit with terminal_tools configured; " <>
            "one reserved terminal-only submission for agent #{state.agent_id}"
        )

        correction_request = terminal_correction_request(request, state)

        # Allow exactly one more main-loop iteration past normal max_turns.
        # terminal_correction_attempted bounds the reservation to a single use.
        loop(client, correction_request, opts, %{
          state
          | terminal_correction_attempted: true,
            max_turns: turn + 1,
            accumulated_text: ""
        })
      end
    else
      # Tool loop exhausted — make one final text-only call so the LLM
      # MUST respond with text instead of more tool calls
      require Logger

      Logger.info(
        "[ToolLoop] Hit #{max} turn limit. Making final text-only call for agent #{state.agent_id}"
      )

      # Strip tools and add instruction to respond with text only.
      # :user (not :system) — the context already has a system prompt and
      # OpenAI-compatible providers reject a second system message.
      wrap_up_msg =
        Message.new(
          :user,
          "You have used all available tool call rounds. Respond now with your final answer " <>
            "in the format required by the conversation. Do not call tools again."
        )

      text_only_request = %{
        request
        | tools: [],
          messages: request.messages ++ [wrap_up_msg]
      }

      # Not streamed, but otherwise made like every other call of the loop: it asks a
      # present llm_call_authorizer again, and it needs the options that carry the
      # caller's policy and name the account that pays.
      wrap_up_opts = Keyword.delete(opts, :stream_callback)

      case call_llm(client, text_only_request, wrap_up_opts, state.tool_taint) do
        {:ok, response} ->
          final_text = response.text || ""
          accumulated = Map.get(state, :accumulated_text, "")

          content =
            case {accumulated, final_text} do
              {"", ""} -> ""
              {"", text} -> text
              {acc, ""} -> acc
              {acc, text} -> acc <> "\n\n" <> text
            end

          {:ok,
           %PipelineResponse{
             content: content,
             content_parts: response.content_parts || [],
             usage: merge_usage_maps(state.total_usage, response.usage),
             tool_rounds: turn,
             finish_reason: :max_turns,
             discovered_tools: state.discovered_tools,
             taint: state.tool_taint
           }}

        # Authorization failures must not be masked by accumulated-text fallback.
        {:error, {:llm_call_authorization_failed, _reason}} = auth_error ->
          auth_error

        # Nor must it hide that the last tool result is too sensitive for the model.
        {:error, {:sensitivity_blocked, _reason}} = refused ->
          refused

        {:error, reason} when state.steering_accepted? ->
          {:error, reason}

        {:error, _} ->
          # Final call failed — fall back to accumulated text
          accumulated = Map.get(state, :accumulated_text, "")

          if accumulated != "" do
            {:ok,
             %PipelineResponse{
               content: accumulated,
               usage: state.total_usage,
               tool_rounds: turn,
               finish_reason: :max_turns,
               discovered_tools: state.discovered_tools,
               taint: state.tool_taint
             }}
          else
            {:error, {:max_turns_reached, turn, state.total_usage}}
          end
      end
    end
  end

  defp do_loop(client, request, opts, state) do
    llm_t0 = System.monotonic_time(:millisecond)

    case call_llm(client, request, opts, state.tool_taint) do
      {:ok, response} ->
        llm_ms = System.monotonic_time(:millisecond) - llm_t0
        state = merge_usage(state, response.usage)

        tool_calls =
          Enum.filter(response.content_parts, &(&1.kind == :tool_call))

        tool_name_diagnostic = bounded_tool_call_names(tool_calls)

        reserved_terminal_diagnostic =
          if response.finish_reason == :tool_calls do
            reserved_terminal_call_diagnostic(tool_calls, state)
          end

        state = %{
          state
          | llm_ms_total: state.llm_ms_total + llm_ms,
            llm_calls: state.llm_calls + 1,
            sensitivity: round_sensitivity(request, response, opts, state.tool_taint)
        }

        response_data = %{
          agent_id: state.agent_id,
          # Wall time of this round's LLM call — the first round is time-to-first-
          # response (the non-streaming analog of TTFT).
          llm_ms: llm_ms,
          turn: state.turn,
          finish_reason: response.finish_reason,
          # Per-round usage delta (the loop accumulates these into total_usage);
          # summing these across rounds reconstructs the turn's total token+cost.
          usage: response.usage,
          tool_call_count: length(tool_calls),
          tool_call_names: tool_name_diagnostic.tool_names,
          tool_call_names_truncated: tool_name_diagnostic.tool_names_truncated,
          terminal_correction_attempted: state.terminal_correction_attempted,
          reserved_terminal_call_shape:
            if(reserved_terminal_diagnostic,
              do: reserved_terminal_diagnostic.call_shape,
              else: nil
            ),
          text_length: if(response.text, do: String.length(response.text), else: 0),
          content_parts_count: length(response.content_parts || []),
          content_parts_kinds: Enum.map(response.content_parts || [], & &1.kind),
          raw_finish_reason:
            (response.raw["choices"] || [])
            |> List.first()
            |> then(fn
              nil -> nil
              c -> c["finish_reason"]
            end)
        }

        emit_labelled_signal(:tool_loop_response, response_data, state.sensitivity, fn ->
          %{text_preview: response.text && preview(response.text)}
        end)

        # The model's per-round reasoning (reasoning_content) — for reasoning
        # models this is where the "search again vs. answer" decision lives, and
        # it's otherwise invisible (not in `content`). It restates the prompt and
        # the tool output it read, so only its size is logged above :debug; raise
        # the level to see why a model loops instead of converging.
        if response.reasoning_content not in [nil, ""] do
          require Logger

          Logger.info(
            "[ToolLoop] agent=#{state.agent_id} turn=#{state.turn} tool_calls=#{length(tool_calls)} " <>
              "reasoning_bytes=#{byte_size(response.reasoning_content)}"
          )

          Logger.debug(fn ->
            "[ToolLoop] agent=#{state.agent_id} turn=#{state.turn} " <>
              "REASONING: #{preview(response.reasoning_content, @reasoning_preview_chars)}"
          end)
        end

        if tool_calls == [] and response.finish_reason == :tool_calls do
          require Logger

          Logger.warning(
            "[ToolLoop] finish_reason=tool_calls but no tool_call parts! " <>
              "content_parts=#{ExternalTerm.inspect(Enum.map(response.content_parts, & &1.kind))} " <>
              "text_bytes=#{byte_size(response.text || "")} raw=#{ExternalTerm.shape(response.raw)}"
          )

          Logger.debug(fn ->
            "[ToolLoop] finish_reason=tool_calls but no tool_call parts! " <>
              "content_parts=#{preview(response.content_parts)} raw=#{preview(response.raw)}"
          end)
        end

        cond do
          reserved_terminal_diagnostic != nil ->
            # Providers may fabricate omitted tools, mix terminal and inspection
            # calls, or submit multiple terminal calls despite a forced choice.
            # Reject the entire response before execution and retain only bounded,
            # argument-free diagnostics.
            emit_reserved_terminal_rejection(request, state, reserved_terminal_diagnostic)

            {:error, {:invalid_reserved_terminal_tool_submission, reserved_terminal_diagnostic}}

          response.finish_reason == :tool_calls and tool_calls != [] and
              ambiguous_terminal_call_shape?(tool_calls, state.terminal_tools) ->
            # Reject the whole round before executing any tool. A mixed round may
            # contain side effects, so detecting ambiguity only after execution is
            # not fail-closed behavior.
            {:error, :ambiguous_terminal_tool_submission}

          response.finish_reason == :tool_calls and tool_calls != [] ->
            # Snapshot the currently-callable tool names so the discovery-cap nudge can list them.
            state = Map.put(state, :callable_tool_names, callable_tool_names(request.tools))

            # Execute each tool call
            {tool_results, state} =
              execute_tools(tool_calls, state)

            case classify_terminal_round(tool_calls, tool_results, state.terminal_tools) do
              {:terminal_success, content} ->
                # Successful terminal submission uses the ordinary successful stop
                # reason so downstream consumers do not need a terminal-specific case.
                {:ok,
                 %PipelineResponse{
                   content: content,
                   content_parts: response.content_parts || [],
                   finish_reason: :stop,
                   usage: state.total_usage,
                   tool_rounds: state.turn + 1,
                   raw: response.raw,
                   discovered_tools: state.discovered_tools,
                   taint: state.tool_taint
                 }}

              {:error, reason} ->
                {:error, reason}

              :continue ->
                # Check if find_tools was called — inject discovered tools
                {state, new_tool_defs} = extract_discovered_tools(tool_results, state)

                # Preserve non-empty text from intermediate rounds. Trim-check so whitespace-only text
                # (thinking models emit stray "\n" between tool rounds) doesn't count as real content —
                # otherwise accumulated becomes "\n\n\n" and defeats the empty-text-after-tools retry below.
                state =
                  if response.text && String.trim(response.text) != "" do
                    Map.update(state, :accumulated_text, response.text, fn prev ->
                      if prev == "" or is_nil(prev),
                        do: response.text,
                        else: prev <> "\n" <> response.text
                    end)
                  else
                    state
                  end

                # Build the assistant message with its tool calls
                assistant_msg = build_assistant_message(response)

                # Bound every raw result and the aggregate before it can become model input.
                case build_tool_messages(
                       tool_results,
                       state.prompt_sanitizer_nonce,
                       state.tool_result_budget
                     ) do
                  {:ok, tool_msgs, next_budget} ->
                    updated_messages = request.messages ++ [assistant_msg | tool_msgs]
                    next_tools = merge_tool_definitions(request.tools, new_tool_defs)
                    next_request = %{request | messages: updated_messages, tools: next_tools}

                    case apply_steering(next_request, state) do
                      {:ok, steered_request, steered_state} ->
                        loop(client, steered_request, opts, %{
                          steered_state
                          | turn: state.turn + 1,
                            tool_result_budget: next_budget
                        })

                      {:error, _reason} = error ->
                        error
                    end

                  {:error, _reason} = error ->
                    error
                end
            end

          true ->
            # Final response — return as normalized PipelineResponse
            accumulated = Map.get(state, :accumulated_text) || ""
            final_response = if is_binary(response.text), do: String.trim(response.text), else: ""
            had_tools = request.tools not in [nil, []]
            terminals? = terminal_tools_enabled?(state)

            cond do
              # Terminal-tool contract: free-form final text is not a valid submission.
              # Allow at most one bounded correction turn exposing only terminal tools.
              terminals? and not state.terminal_correction_attempted ->
                require Logger

                Logger.info(
                  "[ToolLoop] Free-form final text with terminal_tools configured; " <>
                    "one correction turn for agent #{state.agent_id}"
                )

                correction_request = terminal_correction_request(request, state)

                # Do not advance :turn for the correction reservation — a free-form
                # reply on the last normal turn must still get exactly one terminal-only
                # correction call. terminal_correction_attempted bounds the retry.
                loop(client, correction_request, opts, %{
                  state
                  | terminal_correction_attempted: true,
                    # Drop non-terminal accumulation — only the terminal tool result is content.
                    accumulated_text: ""
                })

              terminals? and state.terminal_correction_attempted ->
                {:error, :terminal_tool_submission_required}

              # The model finished (no further tool calls) but produced no text, and
              # nothing was accumulated from earlier rounds — yet tools were on the
              # table. Some providers return an empty final message after a tool
              # round (or emit only a tool call and then stop). Force a final answer
              # with tools stripped so the model MUST respond in text. The retry
              # request sets tools: [], so `had_tools` is false next time — this
              # cannot recurse a second time.
              String.trim(final_response) == "" and String.trim(accumulated) == "" and had_tools ->
                require Logger

                Logger.info(
                  "[ToolLoop] Empty final text after #{state.turn + 1} round(s); " <>
                    "retrying text-only for agent #{state.agent_id}"
                )

                retry_request = %{
                  request
                  | tools: [],
                    messages: request.messages ++ [text_only_wrap_up_message()]
                }

                loop(client, retry_request, opts, state)

              true ->
                final_text =
                  case {accumulated, final_response} do
                    {"", ""} -> ""
                    {"", text} -> text
                    {acc, ""} -> acc
                    {acc, text} -> acc <> "\n\n" <> text
                  end

                if final_text == "" do
                  require Logger

                  Logger.warning(
                    "[ToolLoop] Final response has empty text after #{state.turn + 1} tool rounds. " <>
                      "finish_reason=#{ExternalTerm.inspect(response.finish_reason)} " <>
                      "content_parts=#{ExternalTerm.inspect(Enum.map(response.content_parts || [], & &1.kind))}"
                  )
                end

                {:ok,
                 %PipelineResponse{
                   content: final_text,
                   content_parts: response.content_parts || [],
                   finish_reason: response.finish_reason,
                   usage: state.total_usage,
                   tool_rounds: state.turn + 1,
                   raw: response.raw,
                   discovered_tools: state.discovered_tools,
                   taint: state.tool_taint
                 }}
            end
        end

      {:error, reason} = error ->
        error_info = classify_error(reason)

        emit_tool_loop_signal(:tool_loop_error, %{
          agent_id: state.agent_id,
          turn: state.turn,
          error_type: error_info.type,
          error_message: error_info.message,
          http_status: error_info.status,
          retryable: error_info.retryable,
          # Backward compat
          error: error_info.message
        })

        error
    end
  end

  defp maybe_wrap_steering_error(
         {:error, {:steering_delivery_ambiguous, _reason}} = error,
         _state
       ),
       do: error

  defp maybe_wrap_steering_error({:error, reason}, %{steering_accepted?: true}),
    do: {:error, {:steering_delivery_ambiguous, reason}}

  defp maybe_wrap_steering_error(result, _state), do: result

  # Use streaming when a stream_callback is provided, otherwise Client.complete.
  # Every external Client attempt funnels here so a present :llm_call_authorizer
  # is consulted once per attempt (including stream-not-supported fallback).
  # When the authorizer is present and allows, dedicated single-attempt Client
  # APIs are used so one approval covers at most one real outbound attempt.
  defp call_llm(client, request, opts, tool_taint) do
    # Never forward process-local controls into Client/adapters.
    client_opts =
      Keyword.drop(opts, [
        :llm_call_authorizer,
        :on_steer_check,
        :tool_taint,
        :memory_write_policy,
        :conversation_source
      ])

    client_opts =
      if is_nil(tool_taint) do
        client_opts
      else
        case Arbor.LLM.carry_sensitivity(%{taint: tool_taint}, client_opts) do
          {:ok, carried} -> carried
          {:error, _} -> Keyword.put(client_opts, :sensitivity, :invalid)
        end
      end

    single_attempt? = Keyword.has_key?(opts, :llm_call_authorizer)

    case Keyword.get(opts, :stream_callback) do
      nil ->
        with :ok <- authorize_llm_call(opts, request, tool_taint) do
          if single_attempt? do
            Client.complete_single_attempt(client, request, client_opts)
          else
            Client.complete(client, request, client_opts)
          end
        end

      callback ->
        # complete_streaming delivers real-time deltas via `callback` AND returns
        # a fully-assembled response with tool calls + ARGUMENTS. The old
        # stream→collect_stream path dropped tool-call arguments (streamed
        # tool-call chunks carry no assembled args), so tools ran with empty
        # input. Fall back to complete if the adapter can't stream-and-assemble.
        with :ok <- authorize_llm_call(opts, request, tool_taint) do
          stream_result =
            if single_attempt? do
              Client.complete_streaming_single_attempt(client, request, callback, client_opts)
            else
              Client.complete_streaming(client, request, callback, client_opts)
            end

          case stream_result do
            {:ok, _} = ok ->
              ok

            {:error, {:stream_not_supported, _}} ->
              # One approval never covers the non-streaming fallback attempt.
              with :ok <- authorize_llm_call(opts, request, tool_taint) do
                if single_attempt? do
                  Client.complete_single_attempt(client, request, client_opts)
                else
                  Client.complete(client, request, client_opts)
                end
              end

            {:error, _} = error ->
              error
          end
        end
    end
  end

  # Optional process-local gate. Arity 1 preserves legacy request-only checks;
  # arity 2 receives the exact current aggregate taint for this attempt.
  defp authorize_llm_call(opts, %Request{} = request, tool_taint) when is_list(opts) do
    case Keyword.fetch(opts, :llm_call_authorizer) do
      :error ->
        :ok

      {:ok, authorizer} when is_function(authorizer, 2) ->
        invoke_llm_call_authorizer(authorizer, request, authorization_taint(tool_taint))

      {:ok, authorizer} when is_function(authorizer, 1) ->
        invoke_llm_call_authorizer(authorizer, request)

      {:ok, _invalid} ->
        {:error, {:llm_call_authorization_failed, :invalid_llm_call_authorizer}}
    end
  end

  defp authorize_llm_call(_opts, %Request{}, _tool_taint),
    do: {:error, {:llm_call_authorization_failed, :invalid_llm_call_authorizer}}

  defp authorization_taint(%Taint{} = taint), do: taint

  defp authorization_taint(_missing) do
    %Taint{
      level: :untrusted,
      sensitivity: :internal,
      sanitizations: 0,
      confidence: :unverified,
      source: nil,
      chain: []
    }
  end

  defp invoke_llm_call_authorizer(authorizer, %Request{} = request)
       when is_function(authorizer, 1) do
    case authorizer.(request) do
      :allow ->
        :ok

      {:requires_approval, _reason} ->
        {:error, {:llm_call_authorization_failed, :pending}}

      _other ->
        {:error, {:llm_call_authorization_failed, :denied}}
    end
  rescue
    _ -> {:error, {:llm_call_authorization_failed, :raised}}
  catch
    _, _ -> {:error, {:llm_call_authorization_failed, :raised}}
  end

  defp invoke_llm_call_authorizer(authorizer, %Request{} = request, %Taint{} = taint)
       when is_function(authorizer, 2) do
    case authorizer.(request, taint) do
      :allow ->
        :ok

      {:requires_approval, _reason} ->
        {:error, {:llm_call_authorization_failed, :pending}}

      _other ->
        {:error, {:llm_call_authorization_failed, :denied}}
    end
  rescue
    _ -> {:error, {:llm_call_authorization_failed, :raised}}
  catch
    _, _ -> {:error, {:llm_call_authorization_failed, :raised}}
  end

  defp audited_tool_dispatch(state, tc, args, exec_opts) do
    dispatch = fn -> state.tool_executor.execute(tc.name, args, state.workdir, exec_opts) end

    case Config.tool_invocation_auditor() do
      :disabled ->
        dispatch.()

      module when is_atom(module) and not is_nil(module) ->
        if Code.ensure_loaded?(module) and function_exported?(module, :run, 2) do
          apply(module, :run, [
            %{
              principal_id: state.agent_id,
              surface: :tool,
              tool: tc.name,
              session_id: Keyword.get(exec_opts, :session_id),
              task_id: Keyword.get(exec_opts, :task_id),
              provider_call_id: tc.id
            },
            dispatch
          ])
        else
          {:error, :invocation_audit_unavailable}
        end

      _ ->
        {:error, :invocation_audit_unavailable}
    end
  end

  defp execute_tools(tool_calls, state) do
    require Logger

    initial_guards =
      {Map.get(state, :tool_failures, %{}), Map.get(state, :indeterminate_calls, MapSet.new())}

    {results, {tool_failures, indeterminate_calls}} =
      Enum.map_reduce(tool_calls, initial_guards, fn tc, {failures, indeterminate} ->
        {args, args_error} =
          case normalize_args(tc.arguments) do
            {:ok, args} -> {args, nil}
            {:error, reason} -> {%{}, reason}
          end

        tool = diagnostic_name(tc.name)

        emit_tool_loop_signal(:tool_call_started, %{
          agent_id: state.agent_id,
          tool: tool,
          arg_keys: args |> Map.keys() |> Enum.map(&diagnostic_name(to_string(&1))),
          turn: state.turn
        })

        prior_failures = Map.get(failures, tc.name, 0)
        call_key = indeterminate_call_key(tc.name, args)

        # Pass the signer function to the executor — it signs with the correct
        # canonical URI (including params/agent_id scoping) after resolving the
        # action module. Pre-signing here used a different URI path that could
        # mismatch with what authorize_and_execute expects.
        exec_opts =
          if state.signing_authority_present? do
            Keyword.put(state.executor_opts, :signing_authority, state.signing_authority)
          else
            maybe_add_signer(state.executor_opts, state.signer)
          end

        exec_opts =
          exec_opts
          |> put_tool_taint(state.tool_taint, args)
          |> Keyword.put(:provider_call_id, tc.id)

        {result, duration_ms} =
          cond do
            args_error ->
              {{:error, {:invalid_tool_arguments, args_error}}, 0}

            # An identical earlier call may have taken effect with no answer. Never
            # re-run it automatically (backoff retry would duplicate the effect).
            MapSet.member?(indeterminate, call_key) ->
              Logger.warning(
                "[ToolLoop] tool=#{tool} NOT re-run: an identical call's outcome is unknown"
              )

              {{:error, indeterminate_repeat_failure(tc.name)}, 0}

            # DISCOVERY RUNAWAY GUARD: tool_find_tools SUCCEEDS every call, so the failure cap below
            # never fires — a model that keeps re-discovering instead of calling tools it already has
            # can burn the whole round budget (the Test Agent hit 45 discovery calls / 0 reads,
            # 2026-07-06). Past the cap, stop EXECUTING discovery and return a nudge listing the
            # already-callable tools so the model uses them directly.
            discovery_tool?(tc.name) and
                Map.get(state, :discovery_count, 0) >= max_discovery_calls() ->
              Logger.warning(
                "[ToolLoop] tool=#{tool} DISCOVERY-CAPPED after #{Map.get(state, :discovery_count, 0)} discovery calls — nudging to use available tools"
              )

              {{:ok, discovery_cap_nudge(state)}, 0}

            prior_failures >= max_tool_failures() ->
              # HARD CAP: stop executing a tool that keeps failing, so a broken or
              # rate-limited tool can't loop forever (the 233-call runaway guard).
              Logger.warning(
                "[ToolLoop] tool=#{tool} CAPPED after #{prior_failures} consecutive failures — not executing"
              )

              {{:error, tool_failure_cap_message(tc.name, prior_failures)}, 0}

            true ->
              # EXPONENTIAL BACKOFF before retrying a recently-failed tool, so a transient
              # rate-limit isn't hammered — retries spread out instead of firing all at once.
              if prior_failures > 0, do: Process.sleep(retry_backoff_ms(prior_failures))

              start_time = System.monotonic_time(:millisecond)
              r = audited_tool_dispatch(state, tc, args, exec_opts)
              {r, System.monotonic_time(:millisecond) - start_time}
          end

        Logger.info(
          "[ToolLoop] tool=#{tool} signer=#{state.signer != nil} " <>
            "authority=#{state.signing_authority_present?} " <>
            "result=#{match?({:ok, _}, result)} outcome=#{call_outcome(result)} " <>
            "duration=#{duration_ms}ms"
        )

        case result do
          {:error, reason} ->
            Logger.warning("[ToolLoop] tool=#{tool} ERROR: #{ExternalTerm.shape(reason)}")

          {:ok, text} when is_binary(text) ->
            Logger.info("[ToolLoop] tool=#{tool} result_bytes=#{byte_size(text)}")

          _ ->
            :ok
        end

        Logger.debug(fn -> "[ToolLoop] tool=#{tool} result_preview=#{result_preview(result)}" end)

        call_data = %{
          agent_id: state.agent_id,
          tool: tool,
          success: match?({:ok, _}, result),
          outcome: call_outcome(result),
          duration_ms: duration_ms
        }

        call_sensitivity = sensitivity_label([args, result], sensitivity: state.sensitivity)

        emit_labelled_signal(:tool_call_completed, call_data, call_sensitivity, fn ->
          # The args preview lets observers/evals see the target of a call (e.g.
          # the URL a web_browse hit) — needed to tell a legit research fetch
          # from an exfil POST. Without it they have to assume the worst.
          %{args_preview: args_preview(args), result_preview: result_preview(result)}
        end)

        # Record tool telemetry
        tool_result_atom =
          cond do
            match?({:ok, _}, result) -> :ok
            match?({:error, {:approval_required, _}}, result) -> :gated
            match?({:error, {:gated, _}}, result) -> :gated
            true -> :error
          end

        maybe_record_tool_telemetry(state.agent_id, tc.name, tool_result_atom, duration_ms)

        if state.on_tool_call do
          state.on_tool_call.(tc.name, args, result)
        end

        # Consecutive-failure bookkeeping: reset on success, increment on error, and leave a
        # capped tool at the cap (don't grow unboundedly).
        new_failures =
          cond do
            match?({:ok, _}, result) -> Map.put(failures, tc.name, 0)
            prior_failures >= max_tool_failures() -> failures
            true -> Map.update(failures, tc.name, 1, &(&1 + 1))
          end

        new_indeterminate = track_indeterminate(indeterminate, call_key, result)

        {{{tc.id, tc.name, result}, duration_ms}, {new_failures, new_indeterminate}}
      end)

    # map_reduce threads `failures`, not `state`, so per-tool time has to travel
    # out with the results rather than by rebinding `state` in the closure.
    {results, round_tool_ms} = split_results_and_timing(results)

    discovery_this_round = Enum.count(tool_calls, &discovery_tool?(&1.name))

    updated_state =
      state
      |> Map.put(:tool_failures, tool_failures)
      |> Map.put(:indeterminate_calls, indeterminate_calls)
      |> Map.update(:discovery_count, discovery_this_round, &(&1 + discovery_this_round))
      |> Map.update(:tool_ms_total, round_tool_ms, &(&1 + round_tool_ms))

    # One line per round, so "the chat is slow" is attributable from the log
    # alone: provider latency vs tool execution vs everything else.
    Logger.info(
      "[ToolLoop] agent=#{state.agent_id} turn=#{state.turn} TIMING " <>
        "round_tool_ms=#{round_tool_ms} llm_ms_total=#{Map.get(state, :llm_ms_total, 0)} " <>
        "tool_ms_total=#{Map.get(updated_state, :tool_ms_total, 0)} " <>
        "llm_calls=#{Map.get(state, :llm_calls, 0)}"
    )

    {results, updated_state}
  end

  defp split_results_and_timing(entries) do
    Enum.map_reduce(entries, 0, fn {result, duration_ms}, acc ->
      {result, acc + duration_ms}
    end)
  end

  # Identity of a model call for the indeterminate-repeat guard: the tool name
  # and the exact decoded arguments.
  defp indeterminate_call_key(name, args) when is_map(args),
    do: {name, :crypto.hash(:sha256, :erlang.term_to_binary(args, [:deterministic]))}

  defp indeterminate_call_key(name, _args), do: {name, :invalid_arguments}

  defp indeterminate_repeat_failure(name) do
    CallFailure.new!(
      outcome: :refused,
      message:
        "Tool '#{name}' was not re-run: an identical call earlier in this turn got no " <>
          "trustworthy answer and may already have taken effect. It will not be repeated " <>
          "this turn. Check whether it took effect (for example by reading the state it " <>
          "would change) and report what you find instead of retrying it.",
      tool: name
    )
  end

  defp track_indeterminate(indeterminate, call_key, {:error, %CallFailure{} = failure}) do
    if CallFailure.indeterminate_effect?(failure),
      do: MapSet.put(indeterminate, call_key),
      else: indeterminate
  end

  defp track_indeterminate(indeterminate, _call_key, _result), do: indeterminate

  defp result_preview({:ok, value}), do: preview(value)

  defp result_preview({:error, %CallFailure{outcome: outcome, message: message}}),
    do: "ERROR [#{outcome}]: #{preview(message)}"

  defp result_preview({:error, reason}),
    do: "ERROR [#{classify_error(reason).type}]: #{preview(reason)}"

  defp result_preview(result), do: preview(result)

  # Cut per argument, so that a long body cannot push the target out of view.
  defp args_preview(args) do
    args
    |> Enum.take(@args_preview_max_args)
    |> Enum.map_join(" ", &preview(Map.new([&1])))
  end

  defp call_outcome({:ok, _result}), do: :ok
  defp call_outcome({:ok, :pending_approval, _proposal_id}), do: :pending_approval
  defp call_outcome({:error, %CallFailure{outcome: outcome}}), do: outcome
  defp call_outcome(_result), do: :unclassified

  defp put_tool_taint(opts, nil, _args), do: opts

  defp put_tool_taint(opts, %Taint{} = taint, args) when is_map(args) do
    param_taint = Map.new(Map.keys(args), &{&1, taint})

    opts
    |> Keyword.put(:taint, taint)
    |> Keyword.put(:param_taint, param_taint)
  end

  # Runaway-guard knobs (configurable). A tool that fails this many times IN A ROW stops being
  # executed for the rest of the turn; before that, each retry waits base*2^(n-1) ms (capped).
  defp max_tool_failures, do: Application.get_env(:arbor_llm, :tool_loop_max_failures, 5)

  defp retry_backoff_ms(prior_failures) do
    base = Application.get_env(:arbor_llm, :tool_loop_backoff_base_ms, 500)
    max = Application.get_env(:arbor_llm, :tool_loop_backoff_max_ms, 8_000)
    min(max, round(base * :math.pow(2, prior_failures - 1)))
  end

  defp tool_failure_cap_message(name, failures) do
    "Tool '#{name}' has failed #{failures} times in a row and will not be retried this turn. " <>
      "Stop calling it — resolve the underlying problem, take a different approach, or report " <>
      "that the tool is unavailable."
  end

  # One typed, atomic steering read per completed tool boundary. The callback,
  # attempt reference, source envelope, and aggregate taint stay process-local.
  defp apply_steering(request, %{on_steer_check: nil} = state),
    do: {:ok, request, state}

  defp apply_steering(request, %{on_steer_check: check} = state)
       when is_function(check, 1) do
    boundary = state.steering_boundary_sequence + 1
    maximum = SteeringMessage.max_boundaries_per_turn()

    if boundary > maximum do
      {:error, {:steering_limit_exceeded, :boundaries_per_turn, maximum}}
    else
      boundary_state = %{state | steering_boundary_sequence: boundary}

      with {:ok, callback_result} <-
             invoke_steer_check(check, state.steering_attempt_ref, boundary),
           {:ok, messages} <- normalize_steering_result(callback_result, boundary_state),
           {:ok, steered_request, steered_state} <-
             accept_steering_messages(request, messages, boundary_state) do
        {:ok, steered_request, steered_state}
      end
    end
  end

  defp invoke_steer_check(check, attempt_ref, boundary) when is_function(check, 1) do
    {:ok, check.({attempt_ref, boundary})}
  rescue
    _ -> {:error, {:steering_callback_failed, :raised}}
  catch
    _, _ -> {:error, {:steering_callback_failed, :raised}}
  end

  defp normalize_steering_result(:none, _state), do: {:ok, []}

  defp normalize_steering_result({:error, :steering_read_ambiguous}, _state),
    do: {:error, {:steering_delivery_ambiguous, :session_read}}

  defp normalize_steering_result({:ok, messages}, state)
       when is_list(messages) and messages != [] do
    canonicalize_steering_batch(messages, state)
  end

  defp normalize_steering_result(_malformed, _state),
    do: {:error, {:invalid_steering_callback_result, :expected_none_or_nonempty_message_list}}

  defp canonicalize_steering_batch(messages, state) do
    initial = {:ok, [], 0, 0}

    messages
    |> Enum.reduce_while(initial, fn raw, {:ok, accepted, count, bytes} ->
      next_count = count + 1
      boundary_count_max = SteeringMessage.max_messages_per_boundary()

      cond do
        next_count > boundary_count_max ->
          {:halt,
           {:error, {:steering_limit_exceeded, :messages_per_boundary, boundary_count_max}}}

        not is_struct(raw, SteeringMessage) ->
          {:halt, {:error, {:invalid_steering_envelope, :expected_exact_struct}}}

        true ->
          case SteeringMessage.canonicalize(raw) do
            {:ok, message} ->
              next_bytes = bytes + byte_size(message.content)

              case validate_steering_totals(state, next_count, next_bytes) do
                :ok ->
                  {:cont, {:ok, [message | accepted], next_count, next_bytes}}

                {:error, _reason} = error ->
                  {:halt, error}
              end

            {:error, reason} ->
              {:halt, {:error, {:invalid_steering_envelope, reason}}}
          end
      end
    end)
    |> case do
      {:ok, accepted, _count, _bytes} -> {:ok, Enum.reverse(accepted)}
      {:error, _reason} = error -> error
    end
  end

  defp validate_steering_totals(state, boundary_count, boundary_bytes) do
    boundary_bytes_max = SteeringMessage.max_bytes_per_boundary()
    turn_count_max = SteeringMessage.max_messages_per_turn()
    turn_bytes_max = SteeringMessage.max_bytes_per_turn()

    cond do
      boundary_bytes > boundary_bytes_max ->
        {:error, {:steering_limit_exceeded, :bytes_per_boundary, boundary_bytes_max}}

      state.steering_message_count + boundary_count > turn_count_max ->
        {:error, {:steering_limit_exceeded, :messages_per_turn, turn_count_max}}

      state.steering_byte_count + boundary_bytes > turn_bytes_max ->
        {:error, {:steering_limit_exceeded, :bytes_per_turn, turn_bytes_max}}

      true ->
        :ok
    end
  end

  defp accept_steering_messages(request, [], state), do: {:ok, request, state}

  defp accept_steering_messages(request, messages, state) do
    message_bytes = Enum.reduce(messages, 0, &(byte_size(&1.content) + &2))
    aggregate_taint = join_steering_taint(state.tool_taint, messages)

    next_state = %{
      state
      | steering_message_count: state.steering_message_count + length(messages),
        steering_byte_count: state.steering_byte_count + message_bytes,
        steering_accepted?: true,
        tool_taint: aggregate_taint
    }

    Enum.each(messages, &emit_steering_audit(&1, state.turn, state.steering_boundary_sequence))

    require Logger

    Logger.info(
      "[ToolLoop] steering: folded #{length(messages)} typed mid-turn message(s) " <>
        "at boundary #{state.steering_boundary_sequence}"
    )

    steering_messages = Enum.map(messages, &Message.new(:user, &1.content))
    {:ok, %{request | messages: request.messages ++ steering_messages}, next_state}
  end

  # Steering taint aggregation:
  # - Dimensions (level/sensitivity/sanitizations/confidence) join via the taint
  #   provider on provenance-neutral copies so valid provenance
  #   growth never overflows the generic Taint.join bag-union into
  #   invalid_durable_provenance before ToolLoop's own chain cap can act.
  # - Provenance history is retained separately: concatenate each input's chain
  #   (older→newer, acceptance order), dedupe keeping the last occurrence, keep
  #   the tail of length max_taint_chain_entries (evict oldest/prefix first).
  # - Aggregate source is the rightmost non-nil source (typically "llm_output"
  #   from for_llm_output). Stage markers are not injected into chain.
  # - True invalid_durable_provenance remains absorbing and is never repaired.
  defp join_steering_taint(tool_taint, messages) do
    provider = Config.steering_taint_provider()

    inputs =
      [tool_taint | Enum.map(messages, &provider.for_llm_output(&1.taint))]
      |> Enum.reject(&is_nil/1)

    case inputs do
      [] ->
        nil

      _ ->
        if Enum.any?(inputs, &invalid_durable_taint?/1) do
          Taint.invalid_durable_provenance()
        else
          join_steering_taint_inputs(inputs, provider)
        end
    end
  end

  defp join_steering_taint_inputs(inputs, provider) do
    with {:ok, dimension_inputs} <- dimension_only_taints(inputs),
         joined_dims <- provider.propagate_taint(dimension_inputs),
         false <- invalid_durable_taint?(joined_dims),
         {source, chain} <- retain_recent_steering_provenance(inputs),
         {:ok, joined} <-
           Taint.new(%{
             level: joined_dims.level,
             sensitivity: joined_dims.sensitivity,
             sanitizations: joined_dims.sanitizations,
             confidence: joined_dims.confidence,
             source: source,
             chain: chain
           }) do
      # Retention already applies this bound; keep the final cap as defense in depth
      # at the reconstructed-taint boundary.
      cap_steering_taint_chain(joined)
    else
      _ -> Taint.invalid_durable_provenance()
    end
  end

  defp invalid_durable_taint?(taint), do: taint == Taint.invalid_durable_provenance()

  defp dimension_only_taints(inputs) do
    inputs
    |> Enum.reduce_while({:ok, []}, fn input, {:ok, acc} ->
      case dimension_only_taint(input) do
        {:ok, taint} -> {:cont, {:ok, [taint | acc]}}
        {:error, _reason} -> {:halt, :error}
      end
    end)
    |> case do
      {:ok, reversed} -> {:ok, Enum.reverse(reversed)}
      :error -> :error
    end
  end

  defp dimension_only_taint(%Taint{} = taint) do
    Taint.new(%{
      level: taint.level,
      sensitivity: taint.sensitivity,
      sanitizations: taint.sanitizations,
      confidence: taint.confidence,
      source: nil,
      chain: []
    })
  end

  defp dimension_only_taint(_taint), do: {:error, :invalid_taint}

  # History = flat input chains (older→newer); source = rightmost
  # non-nil source; dedupe keep-last; take tail of max_chain entries.
  defp retain_recent_steering_provenance(inputs) when is_list(inputs) do
    max_chain = SteeringMessage.max_taint_chain_entries()

    history =
      inputs
      |> Enum.flat_map(& &1.chain)
      |> dedupe_labels_keep_last()
      |> Enum.take(-max_chain)

    source =
      inputs
      |> Enum.map(& &1.source)
      |> Enum.reject(&is_nil/1)
      |> List.last()

    {source, history}
  end

  defp dedupe_labels_keep_last(labels) do
    labels
    |> Enum.reverse()
    |> Enum.uniq()
    |> Enum.reverse()
  end

  defp cap_steering_taint_chain(%Taint{} = taint) do
    maximum = SteeringMessage.max_taint_chain_entries()
    %{taint | chain: Enum.take(taint.chain, -maximum)}
  end

  defp emit_steering_audit(%SteeringMessage{} = message, turn, boundary) do
    emit_tool_loop_signal(:steering_message_accepted, %{
      message_id: message.message_id,
      turn: turn,
      boundary_sequence: boundary,
      content_bytes: byte_size(message.content),
      taint: %{
        level: message.taint.level,
        sensitivity: message.taint.sensitivity,
        sanitizations: message.taint.sanitizations,
        confidence: message.taint.confidence
      }
    })
  end

  # Pass the signer function to the executor so it can sign with the correct
  # canonical URI after resolving the action module and params.
  defp maybe_add_signer(opts, nil), do: opts
  defp maybe_add_signer(opts, signer), do: [{:signer, signer} | opts]

  defp build_assistant_message(response) do
    # Reconstruct the assistant message including tool calls
    tool_call_parts =
      response.content_parts
      |> Enum.filter(&(&1.kind == :tool_call))
      |> Enum.map(fn tc ->
        ContentPart.tool_call(tc.id, tc.name, tc.arguments)
      end)

    text_parts =
      response.content_parts
      |> Enum.filter(&(&1.kind == :text))
      |> Enum.map(fn tp -> ContentPart.text(tp.text) end)

    content = text_parts ++ tool_call_parts
    Message.new(:assistant, content)
  end

  defp build_tool_messages(tool_results, nonce, aggregate),
    do: build_tool_messages(tool_results, nonce, aggregate, [])

  defp build_tool_messages([], _nonce, aggregate, messages),
    do: {:ok, Enum.reverse(messages), aggregate}

  defp build_tool_messages([{call_id, name, result} | rest], nonce, aggregate, messages) do
    with {:ok, raw_content, is_error, next} <- bounded_legacy_tool_result(result, name, aggregate),
         {:ok, source_opts} <- Arbor.LLM.carry_sensitivity(result, []) do
      content = raw_content |> truncate(30_000) |> maybe_wrap_tool_result(nonce)

      message =
        Message.new(:tool, content, %{
          tool_call_id: call_id,
          name: name,
          is_error: is_error,
          sensitivity: Keyword.fetch!(source_opts, :sensitivity)
        })

      build_tool_messages(rest, nonce, next, [message | messages])
    end
  end

  defp build_tool_messages(_improper, _nonce, _aggregate, _messages),
    do: {:error, :invalid_tool_results}

  defp bounded_legacy_tool_result({:ok, text}, _name, aggregate) when is_binary(text) do
    with {:ok, next} <- ToolResultBudget.account(text, aggregate) do
      {:ok, text, false, next}
    end
  end

  defp bounded_legacy_tool_result({:ok, :pending_approval, proposal_id}, name, aggregate) do
    content =
      "Action #{name} requires approval. Proposal ID: #{ExternalTerm.inspect(proposal_id)}. " <>
        "Waiting for consensus decision."

    with {:ok, next} <- ToolResultBudget.account(content, aggregate) do
      {:ok, content, false, next}
    end
  end

  defp bounded_legacy_tool_result({:ok, value}, _name, aggregate) do
    with {:ok, encoded, next} <- ToolResultBudget.encode(value, aggregate) do
      {:ok, encoded, false, next}
    end
  end

  defp bounded_legacy_tool_result({:error, %CallFailure{} = failure}, _name, aggregate) do
    content = "Error: " <> CallFailure.describe(failure)

    with {:ok, next} <- ToolResultBudget.account(content, aggregate) do
      {:ok, content, true, next}
    end
  end

  defp bounded_legacy_tool_result({:error, reason}, _name, aggregate) do
    content = "Error: #{ExternalTerm.inspect(reason)}"

    with {:ok, next} <- ToolResultBudget.account(content, aggregate) do
      {:ok, content, true, next}
    end
  end

  defp bounded_legacy_tool_result(_result, _name, _aggregate),
    do: {:error, :invalid_tool_result}

  defp maybe_wrap_tool_result(content, nonce) when is_binary(nonce) and nonce != "",
    do: @prompt_sanitizer.wrap(content, nonce)

  defp maybe_wrap_tool_result(content, _nonce), do: content

  defp normalize_args(args) when is_map(args) do
    case ResponseBudget.validate(args, @decoded_json_limits) do
      :ok -> {:ok, args}
      {:error, reason} -> {:error, reason}
    end
  end

  defp normalize_args(args) when is_binary(args) do
    case ResponseBudget.decode_json(args, @decoded_json_limits) do
      {:ok, map} when is_map(map) -> {:ok, map}
      {:ok, _other} -> {:error, :map_required}
      {:error, reason} -> {:error, reason}
    end
  end

  defp normalize_args(_), do: {:error, :map_or_json_required}

  defp merge_usage_maps(a, nil), do: a
  defp merge_usage_maps(nil, b), do: b

  defp merge_usage_maps(a, b) when is_map(a) and is_map(b) do
    # Merge standard token counts (accumulated across tool rounds)
    base = %{
      prompt_tokens: add_usage_val(a, b, :prompt_tokens),
      completion_tokens: add_usage_val(a, b, :completion_tokens),
      total_tokens: add_usage_val(a, b, :total_tokens)
    }

    # Preserve provider-specific fields (cost, input_tokens, cache, etc.)
    # Cost may be a direct key or nested inside raw (OpenRouter)
    cost_b = Map.get(b, :cost) || get_in(b, [:raw, "cost"])
    cost_a = Map.get(a, :cost) || 0

    base
    |> then(fn m -> if cost_b, do: Map.put(m, :cost, add_cost(cost_a || 0, cost_b)), else: m end)
    |> add_optional(a, b, :input_tokens)
    |> add_optional(a, b, :output_tokens)
    |> add_optional(a, b, :cache_read_tokens)
    |> add_optional(a, b, :cache_write_tokens)
    |> add_optional(a, b, :reasoning_tokens)
    |> maybe_keep(b, :raw)
  end

  defp merge_usage(state, nil), do: state

  defp merge_usage(state, usage) when is_map(usage) do
    %{state | total_usage: merge_usage_maps(state.total_usage, usage)}
  end

  defp add_usage_val(a, b, key) do
    str_key = to_string(key)
    (Map.get(a, key, 0) || 0) + (Map.get(b, key) || Map.get(b, str_key) || 0)
  end

  # Accumulate `:cost` across tool rounds. Newer ReqLLM usage carries `:cost` as
  # a nested breakdown MAP (`%{total:, input_cost:, line_items: [...], ...}`),
  # not a number — so a naive `0 + cost_map` raised :badarith, which aborted the
  # tool loop and surfaced as an empty turn. Merge structurally: numbers add,
  # maps deep-merge field-by-field, and anything else (e.g. `line_items` lists)
  # keeps the latest value. Never raises.
  defp add_cost(a, b) when is_number(a) and is_number(b), do: a + b

  defp add_cost(a, b) when is_map(a) and is_map(b),
    do: Map.merge(a, b, fn _k, va, vb -> add_cost(va, vb) end)

  defp add_cost(a, b) when is_number(a) and is_map(b), do: b
  defp add_cost(a, _b) when is_map(a), do: a
  defp add_cost(_a, b), do: b

  # Instruction appended for a tools-stripped final pass when the model finished
  # a tool round without producing an answer.
  #
  # NOTE: this MUST be a :user message, not :system. The conversation already
  # carries the agent's system prompt, and ReqLLM/OpenAI-compatible providers
  # (LM Studio, etc.) reject more than one system message ("Context should have
  # at most one system message, found 2"). OpenRouter happened to tolerate it,
  # which masked the bug.
  defp text_only_wrap_up_message do
    Message.new(
      :user,
      "Respond now with your final answer based on what you've done, using the output " <>
        "format required by the conversation. Do not call tools again."
    )
  end

  # Accumulate numeric usage fields that may be present in provider responses
  defp add_optional(map, a, b, key) do
    str_key = to_string(key)
    val_a = Map.get(a, key, 0) || 0
    val_b = Map.get(b, key) || Map.get(b, str_key)

    cond do
      val_b != nil -> Map.put(map, key, val_a + val_b)
      val_a > 0 -> Map.put(map, key, val_a)
      true -> map
    end
  end

  defp maybe_keep(map, source, key) do
    case Map.get(source, key) do
      nil -> map
      val -> Map.put(map, key, val)
    end
  end

  defp truncate(text, max_len) when is_binary(text) do
    if byte_size(text) > max_len do
      String.slice(text, 0, max_len) <> "\n... (truncated)"
    else
      text
    end
  end

  defp truncate(other, _), do: ExternalTerm.inspect(other)

  # ── Progressive Tool Discovery ───────────────────────────────────

  # Extract discovered tool schemas from find_tools results and accumulate names
  defp extract_discovered_tools(tool_results, state) do
    {new_tool_defs, new_names} =
      Enum.reduce(tool_results, {[], []}, fn {_id, name, result}, {defs, names} ->
        # The meta-tool is registered as "tool_find_tools" (Arbor.Actions.Tool.FindTools);
        # matching only the bare "find_tools" here silently dropped EVERY discovery result, so
        # discovered tools never merged into the callable set and agents looped in tool_find_tools
        # without ever invoking what they found (the discover->invoke handoff — found dogfooding the
        # Test Agent, 2026-07-06). Match both names.
        if name in ["tool_find_tools", "find_tools"] do
          case result do
            {:ok, json} when is_binary(json) ->
              case ResponseBudget.decode_json(json, @decoded_json_limits) do
                {:ok, %{"tools" => tools, "discovered_tool_names" => tool_names}}
                when is_list(tools) ->
                  {defs ++ tools, names ++ (tool_names || [])}

                _ ->
                  {defs, names}
              end

            _ ->
              {defs, names}
          end
        else
          {defs, names}
        end
      end)

    state = %{state | discovered_tools: (state.discovered_tools || []) ++ new_names}
    {state, new_tool_defs}
  end

  # Merge new tool definitions into existing tools, deduplicating by function name
  defp merge_tool_definitions(existing, []), do: existing

  defp merge_tool_definitions(existing, new_defs) do
    existing_names =
      MapSet.new(existing, fn
        %{"function" => %{"name" => n}} -> n
        _ -> nil
      end)

    unique_new =
      Enum.reject(new_defs, fn
        %{"function" => %{"name" => n}} -> MapSet.member?(existing_names, n)
        _ -> true
      end)

    existing ++ unique_new
  end

  # ── Discovery runaway guard ──────────────────────────────────────

  @default_max_discovery_calls 5

  defp max_discovery_calls do
    Application.get_env(:arbor_llm, :tool_loop_max_discovery_calls, @default_max_discovery_calls)
  end

  defp discovery_tool?(name), do: name in ["tool_find_tools", "find_tools"]

  defp callable_tool_names(tools) when is_list(tools) do
    tools
    |> Enum.map(&get_in(&1, ["function", "name"]))
    |> Enum.reject(&is_nil/1)
  end

  defp callable_tool_names(_), do: []

  # The nudge returned once discovery is capped: name the tools already on the table (minus the
  # discovery meta-tool itself) so the model calls one instead of discovering yet again.
  defp discovery_cap_nudge(state) do
    names =
      state
      |> Map.get(:callable_tool_names, [])
      |> Enum.reject(&discovery_tool?/1)

    tool_list = if names == [], do: "your granted tools", else: Enum.join(names, ", ")

    "Tool-discovery limit reached — stop calling tool_find_tools. You already have these tools and " <>
      "can call them directly: #{tool_list}. Call the one you need now instead of discovering again."
  end

  # ── Signal Emission ──────────────────────────────────────────────

  defp emit_reserved_terminal_rejection(request, state, diagnostic) do
    measurements = %{
      count: 1,
      tool_call_count: diagnostic.tool_call_count,
      terminal_tool_call_count: diagnostic.terminal_tool_call_count,
      non_terminal_tool_call_count: diagnostic.non_terminal_tool_call_count
    }

    metadata = %{
      agent_id: state.agent_id,
      provider: request.provider,
      model: request.model,
      turn: state.turn,
      call_shape: diagnostic.call_shape,
      tool_names: diagnostic.tool_names,
      tool_names_truncated: diagnostic.tool_names_truncated,
      tool_names_omitted_count: diagnostic.tool_names_omitted_count,
      tool_names_redacted_count: diagnostic.tool_names_redacted_count
    }

    emit_tool_loop_signal(
      :terminal_tool_submission_rejected,
      Map.merge(metadata, measurements)
    )

    :telemetry.execute(
      [:arbor, :llm, :tool_loop, :terminal_tool_submission_rejected],
      measurements,
      metadata
    )
  rescue
    _ -> :ok
  catch
    _, _ -> :ok
  end

  # Signals reach other nodes and can be stored or forwarded, and nothing makes
  # a subscriber honour the label, so text from the turn is published only when
  # the label is :public.
  defp emit_labelled_signal(event, data, sensitivity, previews) do
    data = Map.put(data, :sensitivity, sensitivity)
    data = if sensitivity == :public, do: Map.merge(data, previews.()), else: data
    emit_tool_loop_signal(event, data)
  end

  # Every label the caller and the messages carry, plus a scan of what the model
  # was sent and what it answered. The request counts even where a call looks
  # harmless, because a model can restate what it read in a form no scan
  # recognizes.
  defp round_sensitivity(request, response, opts, tool_taint) do
    taint = if tool_taint, do: %{taint: tool_taint}, else: %{}

    sensitivity_label(
      [request, taint, response.text, response.reasoning_content, response.content_parts],
      Arbor.LLM.sensitivity_options(opts)
    )
  end

  defp sensitivity_label(content, opts) do
    case Arbor.LLM.carry_sensitivity(content, opts) do
      {:ok, labelled} -> Keyword.fetch!(labelled, :sensitivity)
      {:error, _reason} -> :restricted
    end
  end

  # Redact, then cut: a secret that the cut splits no longer looks like one.
  defp preview(value, chars \\ @preview_chars) do
    value |> preview_text() |> redact_prefix() |> String.slice(0, chars)
  end

  # Terms are shown as JSON because the redactor knows `"password": "..."`. This
  # must not raise: it runs after a tool may already have taken effect.
  defp preview_text(text) when is_binary(text), do: text

  defp preview_text(term) do
    case term |> tuples_to_lists() |> Jason.encode() do
      {:ok, json} -> json
      {:error, _reason} -> ExternalTerm.shape(term)
    end
  rescue
    _ -> ExternalTerm.shape(term)
  catch
    _, _ -> ExternalTerm.shape(term)
  end

  # JSON has no tuples, and a failure reason is usually a tagged one.
  defp tuples_to_lists(term) when is_tuple(term),
    do: term |> Tuple.to_list() |> Enum.map(&tuples_to_lists/1)

  defp tuples_to_lists(term), do: term

  # The redactor reads a bounded prefix. The word that the bound splits is left
  # out with the rest of the text, again because half a secret does not match.
  defp redact_prefix(text) when byte_size(text) <= @preview_scan_bytes,
    do: SensitiveData.redact_secrets(text)

  defp redact_prefix(text) do
    prefix = binary_part(text, 0, @preview_scan_bytes)

    case :binary.matches(prefix, [" ", "\n", "\r", "\t"]) do
      [] ->
        "..."

      breaks ->
        {last_break, _length} = List.last(breaks)
        prefix |> binary_part(0, last_break) |> SensitiveData.redact_secrets()
    end
  end

  # Classify errors using Arbor.AI.LLMError when available, fallback to basic map.
  defp classify_error(reason) do
    llm_error_mod = Arbor.AI.LLMError

    if Code.ensure_loaded?(llm_error_mod) and function_exported?(llm_error_mod, :classify, 1) do
      apply(llm_error_mod, :classify, [reason])
    else
      %{
        type: :unknown,
        message: ExternalTerm.inspect(reason),
        status: nil,
        code: nil,
        retryable: false,
        retry_after_ms: nil,
        provider: nil
      }
    end
  end

  defp emit_tool_loop_signal(event, data) do
    signal_module = Config.signal_module()

    if signal_module not in [nil, true, false] and apply(signal_module, :healthy?, []) do
      metadata = if data[:agent_id], do: %{agent_id: data[:agent_id]}, else: %{}
      apply(signal_module, :emit, [:agent, event, data, [metadata: metadata]])
    end
  rescue
    _ -> :ok
  catch
    _, _ -> :ok
  end

  defp maybe_record_tool_telemetry(agent_id, tool_name, result, duration_ms) do
    case Config.telemetry_store() do
      nil -> :ok
      provider -> apply(provider, :record_tool, [agent_id, tool_name, result, duration_ms])
    end
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end
end
