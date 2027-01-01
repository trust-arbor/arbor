defmodule Arbor.Actions.Agent.SpawnWorker do
  alias Arbor.Actions.Observations, as: ActionObservations

  @moduledoc """
  Spawn an ephemeral worker subagent with narrowly scoped capabilities.

  The parent agent describes what the worker needs to do and what capabilities
  it requires. The worker gets a trust profile that is the intersection of the
  parent's permissions and the requested capabilities — it can never have more
  access than its parent.

  ## Parameters

  | Name | Type | Required | Description |
  |------|------|----------|-------------|
  | `task` | string | yes | What the worker should do |
  | `capabilities` | list(string) | yes | Capability intents (e.g., "file read", "web search") |
  | `system_prompt` | string | no | Custom system prompt for the worker |
  | `max_tokens` | integer | no | Token budget for the worker (default: 8000) |
  | `timeout` | integer | no | Timeout in ms (default: 60000) |
  | `max_turns` | integer | no | Max tool-call turns (default: 10) |
  | `context` | string | no | Additional context to pass to the worker |

  ## Authorization

  Requires `arbor://agent/spawn_worker` capability.

  ## Example

      spawn_worker(
        task: "Search the codebase for all uses of FileGuard.authorize",
        capabilities: ["file read", "file search"],
        max_tokens: 4000
      )
  """

  use Jido.Action,
    name: "agent_spawn_worker",
    description:
      "Spawn a temporary worker agent to perform a specific task. " <>
        "The worker gets ONLY the capabilities you request (e.g., 'file read', 'web search'). " <>
        "Use this to delegate research, analysis, or other focused tasks. " <>
        "The worker runs, returns its findings, and is automatically cleaned up.",
    category: "agent",
    tags: ["agent", "spawn", "worker", "delegation", "subagent"],
    schema: [
      task: [type: :string, required: true, doc: "What the worker should do"],
      capabilities: [
        type: {:list, :string},
        required: true,
        doc: "Capability intents: 'file read', 'web search', 'shell execute', etc."
      ],
      system_prompt: [type: :string, doc: "Custom system prompt for the worker"],
      max_tokens: [
        type: :integer,
        default: 32_000,
        doc:
          "Token budget for the worker. Generous by default — reasoning workers spend part of " <>
            "the budget on hidden reasoning + tool calls, so a low cap yields EMPTY content."
      ],
      timeout: [type: :integer, default: 60_000, doc: "Timeout in milliseconds"],
      max_turns: [type: :integer, default: 10, doc: "Max tool-call turns"],
      context: [type: :string, doc: "Additional context to pass to the worker"],
      # Let the coordinator route the worker to a specific model/provider — e.g. a fast
      # cloud model for a bounded sub-task, or a local/private model for sensitive data.
      # Both default to the system default when omitted.
      model: [type: :string, doc: "Worker LLM model (default: system default)"],
      provider: [
        type: :string,
        doc:
          "Worker LLM provider, e.g. 'lm_studio'/'ollama'/'openrouter' (default: system default)"
      ]
    ]

  require Logger

  alias Arbor.Actions.Agent.WorkerSignals

  @lifecycle_mod Arbor.Agent.Lifecycle
  @api_agent_mod Arbor.Agent.APIAgent
  @resolver_mod Arbor.Common.CapabilityResolver
  @trust_mod Arbor.Trust
  @executor_registry Arbor.Agent.ExecutorRegistry

  @max_spawn_depth 1

  def taint_roles do
    %{
      task: :control,
      capabilities: :control,
      system_prompt: :control,
      context: :data,
      max_tokens: :data,
      timeout: :data,
      max_turns: :data
    }
  end

  @impl true
  def run(params, context) do
    agent_id = context[:agent_id]
    task = params[:task]
    capability_intents = params[:capabilities] || []
    timeout = params[:timeout] || 60_000
    _max_tokens = params[:max_tokens] || 8000

    ActionObservations.emit_started(__MODULE__, %{task: String.slice(task, 0..100)})

    with :ok <- check_depth(context),
         :ok <- check_resolver_available(),
         {:ok, scoped_rules} <- resolve_and_intersect(agent_id, capability_intents),
         {:ok, worker_id, _worker_sup, _tools} <- create_worker(scoped_rules, params, context),
         :ok <- WorkerSignals.started(agent_id, worker_id, task),
         {:ok, report} <- query_worker(worker_id, task, params, timeout, agent_id) do
      WorkerSignals.completed(agent_id, worker_id, report)

      # Async cleanup — don't block the parent on teardown
      cleanup_worker(worker_id, agent_id)

      ActionObservations.emit_completed(__MODULE__, %{
        worker_id: worker_id,
        duration_ms: report.duration_ms,
        tool_calls: length(report.tool_calls)
      })

      {:ok, format_report(report)}
    else
      {:error, reason} ->
        WorkerSignals.failed(agent_id, nil, reason)
        ActionObservations.emit_failed(__MODULE__, %{reason: inspect(reason)})
        {:error, format_error(reason)}
    end
  end

  # ── Depth limiting ───────────────────────────────────────────────

  defp check_depth(context) do
    depth = Map.get(context, :spawn_depth, 0)

    if depth < @max_spawn_depth do
      :ok
    else
      {:error, {:max_spawn_depth, depth, @max_spawn_depth}}
    end
  end

  defp check_resolver_available do
    if Code.ensure_loaded?(@resolver_mod) do
      :ok
    else
      {:error, :resolver_unavailable}
    end
  end

  # ── Intent resolution + trust intersection ───────────────────────

  # Deps are overridable via config so the security-critical intersection can be tested
  # without a live trust system / resolver (default to the real modules).
  defp trust_mod, do: Application.get_env(:arbor_actions, :spawn_worker_trust_mod, @trust_mod)

  defp resolver_mod,
    do: Application.get_env(:arbor_actions, :spawn_worker_resolver_mod, @resolver_mod)

  # Public for testing — this is the security invariant: a worker's capabilities are the
  # intersection of the parent's permissions and what's requested ("never more than the
  # parent"). Returns {:ok, rules} (uri => mode) or {:error, reason}.
  @doc false
  def resolve_and_intersect(agent_id, intents) do
    # Step 1: Resolve intents to capability URIs via CapabilityResolver
    resolved_uris =
      intents
      |> Enum.flat_map(fn intent ->
        resolver_mod().search(intent, limit: 1, kind: :action)
        |> Enum.map(fn match -> match.descriptor.metadata[:capability_uri] end)
      end)
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()

    if resolved_uris == [] do
      {:error, {:no_capabilities_resolved, intents}}
    else
      # Step 2: Intersect with parent's trust profile
      intersect_with_parent(agent_id, resolved_uris)
    end
  end

  defp intersect_with_parent(agent_id, requested_uris) do
    tm = trust_mod()

    if Code.ensure_loaded?(tm) and
         function_exported?(tm, :get_trust_profile, 1) do
      case apply(tm, :get_trust_profile, [agent_id]) do
        {:ok, _parent_profile} ->
          # Profile present: bound each URI through the public Trust effective_mode
          # boundary (segment-aware). Per-URI failures fail closed to :block and must
          # never reach unbounded_fallback / fail-open bulk :auto grants.
          rules =
            requested_uris
            |> Map.new(fn uri ->
              {uri, resolve_parent_mode(tm, agent_id, uri)}
            end)
            |> Enum.reject(fn {_uri, mode} -> mode == :block end)
            |> Map.new()

          if map_size(rules) == 0 do
            {:error, {:no_capabilities_allowed, requested_uris}}
          else
            {:ok, rules}
          end

        {:error, reason} ->
          # No parent trust profile → cannot bound the worker by the parent's permissions.
          unbounded_fallback(requested_uris, {:no_parent_trust_profile, reason})
      end
    else
      unbounded_fallback(requested_uris, :trust_unavailable)
    end
  rescue
    e -> unbounded_fallback(requested_uris, {:intersection_error, Exception.message(e)})
  end

  # When the parent's permissions can't be established (no profile / trust system
  # unavailable / error), the intersection can't be enforced. FAIL CLOSED by default — a
  # worker must never have more capabilities than the parent (the module's invariant).
  # Operators who accept the risk (e.g. dev) can opt into the old fail-OPEN behavior with
  # `config :arbor_actions, spawn_worker_fail_open: true`.
  defp unbounded_fallback(requested_uris, reason) do
    if Application.get_env(:arbor_actions, :spawn_worker_fail_open, false) do
      require Logger

      Logger.warning(
        "[SpawnWorker] FAIL-OPEN: granting unbounded worker caps (#{inspect(reason)}) " <>
          "because spawn_worker_fail_open=true — a worker may exceed the parent's permissions"
      )

      {:ok, Map.new(requested_uris, fn uri -> {uri, :auto} end)}
    else
      {:error, reason}
    end
  end

  # The built-in provider reads profiles from Root and modes from Policy. Custom
  # combined providers retain both callbacks. Every policy lookup failure stays
  # local to this URI, including when the explicit bulk fail-open option is set.
  defp resolve_parent_mode(tm, agent_id, uri) do
    policy = if tm == Arbor.Trust, do: Arbor.Trust.Policy, else: tm

    try do
      if Code.ensure_loaded?(policy) and function_exported?(policy, :effective_mode, 2) do
        normalize_effective_mode(apply(policy, :effective_mode, [agent_id, uri]))
      else
        :block
      end
    rescue
      _ -> :block
    catch
      _, _ -> :block
    end
  end

  defp normalize_effective_mode(mode) when mode in [:block, :ask, :allow, :auto], do: mode
  defp normalize_effective_mode(_malformed), do: :block

  # ── Worker lifecycle ─────────────────────────────────────────────

  defp create_worker(scoped_rules, params, context) do
    parent_id = context[:agent_id]
    spawn_depth = Map.get(context, :spawn_depth, 0)

    # Create ephemeral identity
    worker_name = "worker-#{:erlang.unique_integer([:positive])}"

    create_opts = [
      template: "council_evaluator",
      delegator_id: parent_id
    ]

    case apply(@lifecycle_mod, :create, [worker_name, create_opts]) do
      {:ok, profile} ->
        worker_id = profile.agent_id

        # Apply the scoped trust profile
        apply_scoped_trust(worker_id, scoped_rules)

        # Build system prompt
        system_prompt = params[:system_prompt] || default_worker_prompt(params)

        # Resolve the scoped URIs to explicit tool names so the worker
        # gets exactly the right tools without needing tool discovery
        explicit_tools = resolve_tools_for_uris(Map.keys(scoped_rules))

        # Start with session (for tool loop) but no heartbeat. The coordinator may pin the
        # worker's model/provider (route to a fast cloud model or a local/private one);
        # otherwise fall back to the system default.
        {default_provider, default_model} = resolve_defaults()
        worker_provider = normalize_provider(params[:provider]) || default_provider
        worker_model = params[:model] || default_model

        start_opts = [
          provider: worker_provider,
          model: worker_model,
          # Set the worker's turn budget at creation — query_worker's max_tokens is dropped by
          # the session query path, so this (via session_config's max_tokens) is what actually
          # applies. Generous by default so a reasoning worker doesn't spend its budget on
          # hidden reasoning + a tool call and emit EMPTY content before any findings.
          # NB: apply the default explicitly — Jido doesn't fold schema defaults into `params`,
          # so params[:max_tokens] is nil when the caller omits it (same reason query_worker
          # uses `|| 8000`).
          max_tokens: params[:max_tokens] || 32_000,
          start_heartbeat: false,
          system_prompt: system_prompt,
          tools: explicit_tools,
          session_timeout: 30_000,
          spawn_depth: spawn_depth + 1
        ]

        case apply(@lifecycle_mod, :start, [worker_id, start_opts]) do
          {:ok, sup_pid} ->
            WorkerSignals.spawned(parent_id, worker_id, Map.keys(scoped_rules), explicit_tools)
            {:ok, worker_id, sup_pid, explicit_tools}

          {:error, reason} ->
            # Cleanup failed start
            try do
              apply(@lifecycle_mod, :destroy, [worker_id])
            rescue
              _ -> :ok
            end

            {:error, {:worker_start_failed, reason}}
        end

      {:error, reason} ->
        {:error, {:worker_create_failed, reason}}
    end
  end

  defp apply_scoped_trust(worker_id, scoped_rules) do
    trust = Arbor.Trust

    if Code.ensure_loaded?(trust) and function_exported?(trust, :update_existing_policy, 3) do
      rules =
        scoped_rules
        # Workers need orchestrator access for the session pipeline
        |> Map.put("arbor://orchestrator", :auto)
        # Block spawn_worker (no recursive spawning)
        |> Map.put("arbor://agent/spawn_worker", :block)

      trust.update_existing_policy(worker_id, :block, {:replace, rules})
    end
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  defp default_worker_prompt(params) do
    context_section =
      case params[:context] do
        nil -> ""
        ctx -> "\n\n## Context\n#{ctx}"
      end

    cwd = File.cwd!()

    """
    You are a focused research worker. Complete the assigned task thoroughly
    and return your findings. Use your available tools to gather evidence.
    Be specific — cite file paths, line numbers, and exact code when relevant.

    ## Environment
    - Working directory: #{cwd}
    - Use relative paths (e.g., "apps/arbor_agent/lib/..."), not absolute paths
    - The project is an Elixir umbrella with apps in the apps/ directory
    #{context_section}
    """
  end

  # ── Query ────────────────────────────────────────────────────────

  defp query_worker(worker_id, task, params, timeout, _parent_id) do
    max_tokens = params[:max_tokens] || 8000

    # Find the APIAgent host via ExecutorRegistry
    case Registry.lookup(@executor_registry, {:host, worker_id}) do
      [{pid, _}] ->
        start_time = System.monotonic_time(:millisecond)

        # Query with timeout
        task_ref =
          Task.async(fn ->
            apply(@api_agent_mod, :query, [pid, task, [max_tokens: max_tokens]])
          end)

        case Task.yield(task_ref, timeout) || Task.shutdown(task_ref, :brutal_kill) do
          {:ok, {:ok, response}} ->
            duration_ms = System.monotonic_time(:millisecond) - start_time
            text = response[:text] || Map.get(response, :text, "")
            usage = response[:usage] || Map.get(response, :usage, %{})
            tool_calls = response[:tool_calls] || Map.get(response, :tool_calls, [])

            if blank?(text) do
              # The worker turn returned EMPTY content — e.g. a rate-limited/stream-errored
              # LLM call (429 swallowed into an empty response) or a reasoning model that spent
              # its budget without emitting content. Don't pass an empty report off as success:
              # the coordinator can't tell "nothing to say" from "the worker's LLM died".
              # Salvage partial tool-round output if there is any; otherwise fail LOUDLY so the
              # coordinator sees a real error and can retry/handle it.
              case extract_partial_results(worker_id) do
                partial when is_binary(partial) and partial != "" ->
                  {:ok,
                   %{
                     result: partial,
                     tool_calls: normalize_tool_calls(tool_calls),
                     usage: usage,
                     duration_ms: duration_ms,
                     worker_id: worker_id,
                     partial: true
                   }}

                _ ->
                  {:error, {:worker_produced_no_output, worker_id}}
              end
            else
              {:ok,
               %{
                 result: text,
                 tool_calls: normalize_tool_calls(tool_calls),
                 usage: usage,
                 duration_ms: duration_ms,
                 worker_id: worker_id
               }}
            end

          {:ok, {:error, reason}} ->
            {:error, {:worker_query_failed, reason}}

          nil ->
            # Timeout — try to salvage partial results from the session
            duration_ms = System.monotonic_time(:millisecond) - start_time
            partial = extract_partial_results(worker_id)

            if partial != "" do
              Logger.info(
                "[SpawnWorker] Worker timed out after #{timeout}ms, returning partial results"
              )

              {:ok,
               %{
                 result:
                   partial <>
                     "\n\n[Worker timed out after #{div(timeout, 1000)}s — returning partial results]",
                 tool_calls: [],
                 usage: %{},
                 duration_ms: duration_ms,
                 worker_id: worker_id,
                 partial: true
               }}
            else
              {:error, {:worker_timeout, timeout}}
            end
        end

      [] ->
        {:error, :worker_host_not_found}
    end
  end

  defp blank?(text), do: is_nil(text) or String.trim(to_string(text)) == ""

  # Try to extract partial results from a timed-out worker's session.
  # The session stores assistant messages from completed tool rounds.
  @branch_sup Arbor.Agent.BranchSupervisor

  defp extract_partial_results(worker_id) do
    if Code.ensure_loaded?(@branch_sup) do
      case apply(@branch_sup, :child_pids, [worker_id]) do
        %{session: session_pid} when is_pid(session_pid) and node(session_pid) == node() ->
          try do
            state = GenServer.call(session_pid, :get_state, 5_000)
            messages = Map.get(state, :messages, [])

            # Extract assistant messages (the worker's intermediate responses)
            messages
            |> Enum.filter(fn msg ->
              Map.get(msg, :role) == :assistant or Map.get(msg, "role") == "assistant"
            end)
            |> Enum.map(fn msg ->
              Map.get(msg, :content) || Map.get(msg, "content") || ""
            end)
            |> Enum.reject(&(&1 == ""))
            |> Enum.join("\n\n")
          catch
            :exit, _ -> ""
          end

        _ ->
          ""
      end
    else
      ""
    end
  rescue
    _ -> ""
  end

  defp normalize_tool_calls(calls) when is_list(calls) do
    Enum.map(calls, fn
      %{name: name} = call ->
        %{tool: name, args: Map.get(call, :args, %{})}

      call when is_map(call) ->
        %{tool: Map.get(call, "name", "unknown"), args: Map.get(call, "args", %{})}

      _ ->
        %{tool: "unknown", args: %{}}
    end)
  end

  defp normalize_tool_calls(_), do: []

  # ── Cleanup ──────────────────────────────────────────────────────

  defp cleanup_worker(worker_id, parent_id) do
    # Async cleanup — destroy the ephemeral agent without blocking the parent
    Task.start(fn ->
      try do
        apply(@lifecycle_mod, :destroy, [worker_id])
        WorkerSignals.destroyed(parent_id, worker_id)
        Logger.debug("[SpawnWorker] Cleaned up worker #{worker_id}")
      rescue
        e ->
          Logger.warning("[SpawnWorker] Cleanup failed for #{worker_id}: #{Exception.message(e)}")
      catch
        :exit, _ -> :ok
      end
    end)
  end

  # ── Result formatting ────────────────────────────────────────────

  defp format_report(report) do
    tool_summary =
      if report.tool_calls != [] do
        tools = Enum.map_join(report.tool_calls, ", ", & &1.tool)
        "\n\nTools used: #{tools}"
      else
        ""
      end

    cost = get_in(report, [:usage, :cost])
    cost_str = if cost, do: " ($#{Float.round(cost, 4)})", else: ""

    """
    #{report.result}

    ---
    Worker completed in #{report.duration_ms}ms#{cost_str}.#{tool_summary}
    """
  end

  defp format_error({:max_spawn_depth, depth, max}) do
    "Cannot spawn worker: spawn depth #{depth} exceeds maximum #{max}. Workers cannot spawn their own workers."
  end

  defp format_error({:no_capabilities_resolved, intents}) do
    "Could not resolve any capabilities from: #{Enum.join(intents, ", ")}. " <>
      "Try more specific terms like 'file read', 'web search', 'shell execute'."
  end

  defp format_error({:no_capabilities_allowed, uris}) do
    "Parent agent does not have permission for any of: #{Enum.join(uris, ", ")}. " <>
      "You can only delegate capabilities you already have."
  end

  defp format_error({:worker_timeout, timeout}) do
    "Worker timed out after #{div(timeout, 1000)} seconds."
  end

  defp format_error({:worker_produced_no_output, _worker_id}) do
    "Worker produced no output — its LLM returned empty content (possibly rate-limited, or the " <>
      "response was truncated before any findings were emitted). Retry, or give the worker a " <>
      "narrower task."
  end

  defp format_error(other), do: inspect(other)

  # Map capability URIs to the tool names that fall under them.
  # Uses the ActionRegistry (name → module) + canonical URI map (module → URI).
  defp resolve_tools_for_uris(uris) do
    actions_mod = Arbor.Actions.Catalog
    registry_mod = Module.concat([:Arbor, :Common, :ActionRegistry])

    if Code.ensure_loaded?(actions_mod) and Code.ensure_loaded?(registry_mod) and
         function_exported?(registry_mod, :list_all, 0) and
         function_exported?(actions_mod, :tool_name_to_canonical_uri, 1) do
      apply(registry_mod, :list_all, [])
      |> Enum.filter(fn {name, _mod, _meta} ->
        # Skip underscore aliases (Jido format) — use dot format only
        String.contains?(name, ".")
      end)
      |> Enum.filter(fn {name, _mod, _meta} ->
        case apply(actions_mod, :tool_name_to_canonical_uri, [name]) do
          {:ok, tool_uri} ->
            Enum.any?(uris, fn uri -> tool_uri_covered_by_scoped?(tool_uri, uri) end)

          _ ->
            false
        end
      end)
      |> Enum.map(fn {name, _mod, _meta} -> name end)
    else
      []
    end
  rescue
    _ -> []
  end

  # Segment-aware coverage: a scoped capability URI covers a tool URI only when the
  # scoped URI is an exact match or a true path-prefix (whole segments). Raw
  # String.starts_with?/2 would admit sibling tools such as wait_for_navigation under wait.
  # Public for security-regression tests only.
  @doc false
  def tool_uri_covered_by_scoped?(tool_uri, scoped_uri)
      when is_binary(tool_uri) and is_binary(scoped_uri) do
    Arbor.Contracts.Security.CapabilityUri.prefix_match?(scoped_uri, tool_uri)
  end

  def tool_uri_covered_by_scoped?(_tool_uri, _scoped_uri), do: false

  # Runtime bridge for LLMDefaults (Level 2 module)
  # Worker provider comes from the coordinator (an LLM) — untrusted input. Validate against
  # the authoritative Arbor.LLM.ProviderRoutes facade (which reconciles llm_db's cloud providers
  # with the local ones) rather than a hardcoded list that would drift. Unknown/nil → nil,
  # so the caller falls back to the system-default provider. String.to_existing_atom is safe
  # once registry_member?/1 confirms it's a real provider whose atom already exists.
  @provider_registry Arbor.LLM.ProviderRoutes
  defp normalize_provider(nil), do: nil
  defp normalize_provider(p) when is_atom(p), do: p

  defp normalize_provider(p) when is_binary(p) do
    reg = @provider_registry

    if Code.ensure_loaded?(reg) and reg.registry_member?(p) do
      String.to_existing_atom(reg.normalize(p))
    end
  rescue
    _ -> nil
  end

  defp normalize_provider(_), do: nil

  defp resolve_defaults do
    # A spawn_worker-specific default takes precedence over the global agent default: workers
    # run bounded sub-tasks and must not sit on a rate-limited free tier (the default
    # gpt-oss-120b:free 429s, which returns an empty worker report). Configure a reliable
    # worker model with:
    #   config :arbor_actions, worker_default_provider: :ollama,
    #                          worker_default_model: "kimi-k2.7-code:cloud"
    # Falls back to the system LLM default when unset.
    worker_default_override() || resolve_system_defaults()
  end

  defp worker_default_override do
    provider = Application.get_env(:arbor_actions, :worker_default_provider)
    model = Application.get_env(:arbor_actions, :worker_default_model)

    if is_binary(model) and not is_nil(provider) do
      {normalize_provider(provider) || provider, model}
    end
  end

  defp resolve_system_defaults do
    defaults_mod = Arbor.Agent.LLMDefaults

    if Code.ensure_loaded?(defaults_mod) do
      provider = apply(defaults_mod, :default_provider, [])
      model = apply(defaults_mod, :default_model, [])
      {provider, model}
    else
      {:openrouter, "google/gemini-3-flash-preview"}
    end
  rescue
    _ -> {:openrouter, "google/gemini-3-flash-preview"}
  end
end
