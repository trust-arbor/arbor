defmodule Arbor.AI.AcpSession.Handler do
  @moduledoc """
  ACP Client handler for Arbor sessions.

  Implements `ExMCP.ACP.Client.Handler` behaviour, bridging ACP requests
  to Arbor's security infrastructure. Permission requests are checked via
  `Arbor.Security.authorize/4`, file operations go through
  `Arbor.Common.SafePath.resolve_within/2` + `Arbor.Security.FileGuard.authorize/3`.

  When no `workspace_root` is set, file operations are permissive (backward
  compat with sessions that don't specify a working directory). When a
  `workspace_root` is set, all file paths must resolve within it.

  A permission request for a file tool (`Arbor.AI.AcpSession.ToolClass`) is also
  checked for the paths it names. In `workspace_root` the grant for the tool is
  enough, unless a rule in the trust profile blocks the path. Elsewhere an edit is
  refused, and a read needs the agent's own right to the file. Without a
  `workspace_root` both need that right. A request that names no path is decided by
  the tool alone, except for an edit by Codex, which is refused.

  Trust policy integration uses a runtime bridge since `arbor_ai` does not
  depend on `arbor_trust`.
  """

  @behaviour ExMCP.ACP.Client.Handler

  alias Arbor.AI.AcpSession.ToolClass
  alias Arbor.Common.SafePath

  require Logger

  @default_permission_timeout_ms 60_000
  @max_tool_name_bytes 128
  @tool_name_pattern ~r/\A[A-Za-z0-9][A-Za-z0-9._~-]*\z/
  @kiro_tool_call_id_pattern ~r/\Atooluse_[A-Za-z0-9_-]{1,128}\z/
  @codex_adapters [ExMCP.ACP.Adapters.Codex, Arbor.AI.AcpSession.CodexAdapter]

  defstruct [
    :session_pid,
    :agent_id,
    :provider,
    :adapter,
    :workspace_root,
    permission_timeout_ms: @default_permission_timeout_ms,
    roots: []
  ]

  @doc false
  def init(opts) do
    default_timeout =
      Application.get_env(:arbor_ai, :acp_permission_timeout_ms, @default_permission_timeout_ms)

    with {:ok, permission_timeout_ms} <-
           Arbor.AI.Timeout.select(opts, [:permission_timeout_ms], default_timeout) do
      cwd = Keyword.get(opts, :cwd)

      roots =
        case cwd do
          nil -> []
          path -> [%{uri: "file://#{path}", name: "workspace"}]
        end

      state = %__MODULE__{
        session_pid: Keyword.get(opts, :session_pid),
        agent_id: Keyword.get(opts, :agent_id),
        provider: Keyword.get(opts, :provider),
        adapter: Keyword.get(opts, :adapter),
        workspace_root: cwd,
        permission_timeout_ms: permission_timeout_ms,
        roots: roots
      }

      {:ok, state}
    end
  end

  @doc false
  def handle_session_update(_session_id, _update, state) do
    {:ok, state}
  end

  @doc """
  Handle permission requests from the ACP agent.

  Checks `Arbor.Security.authorize/4` with a canonical, tool-specific capability
  URI. Missing identities, unavailable security infrastructure, and unrecognized
  tool identities fail closed.
  """
  def handle_permission_request(_session_id, tool_call, options, state) do
    case canonical_tool_name(tool_call, state.provider) do
      {:ok, tool_name} ->
        resource_uri = "arbor://acp/tool/#{tool_name}"

        decision =
          Arbor.Security.InvocationProvenance.run(
            %{
              principal_id: state.agent_id,
              surface: :acp_permission,
              tool: tool_name,
              provider_call_id: Map.get(tool_call, "toolCallId")
            },
            fn ->
              # The paths come first: nobody is asked about a file that is refused.
              with :authorized <- authorize_file_tool(tool_name, tool_call, state),
                   :authorized <- authorize_action(state.agent_id, resource_uri, :execute, state) do
                authorize_shell_tool(tool_name, tool_call, state)
              end
            end
          )

        case decision do
          :authorized ->
            {:ok, build_outcome(:approved, options), state}

          {:denied, reason} ->
            Logger.info("AcpSession.Handler: denied permission for #{tool_name}: #{reason}")
            {:ok, build_outcome(:rejected, options, reason), state}

          {:error, _} ->
            {:ok, build_outcome(:rejected, options, "durable security audit unavailable"), state}
        end

      {:error, :unrecognized_tool_identity} ->
        {:denied, reason} =
          deny(state.agent_id, "arbor://acp/tool", "unrecognized canonical ACP tool identity")

        Logger.info("AcpSession.Handler: denied permission: #{reason}")
        {:ok, build_outcome(:rejected, options, reason), state}
    end
  end

  # ACP spec
  # (https://agentclientprotocol.com/protocol/tool-calls#permission-response)
  # requires the outcome to reference one of the offered `optionId`s:
  #
  #     {"outcome": {"outcome": "selected", "optionId": "<allowed-id>"}}
  #     {"outcome": {"outcome": "cancelled"}}
  #
  # Returning a non-spec shape (e.g. {"outcome": "approved"}) causes
  # spec-compliant agents like Gemini to ignore the response and re-ask —
  # which surfaced as the "three Signal prompts for one tool use" bug
  # during HITL smoke testing.
  defp build_outcome(decision, options, reason \\ nil)

  defp build_outcome(:approved, options, _reason) do
    case pick_option(options, ["allow_once", "allow_always"]) do
      nil ->
        # No options offered — legacy/abbreviated form. Some callers (older
        # ACP integrations, internal callers, unit tests) don't supply the
        # options list. Return the simple {"outcome": "approved"} form so
        # these paths keep working.
        %{"outcome" => "approved"}

      option_id ->
        %{"outcome" => %{"outcome" => "selected", "optionId" => option_id}}
    end
  end

  defp build_outcome(:rejected, options, reason) do
    case pick_option(options, ["reject_once", "reject_always"]) do
      nil ->
        # No options offered — same fallback as the approval path.
        %{"outcome" => "denied", "reason" => reason}

      option_id ->
        %{
          "outcome" => %{"outcome" => "selected", "optionId" => option_id},
          "reason" => reason
        }
    end
  end

  defp pick_option(options, kinds) when is_list(options) do
    Enum.find_value(kinds, fn kind ->
      Enum.find_value(options, fn
        opt when is_map(opt) ->
          option_kind = Map.get(opt, "kind", "")

          normalized_kind =
            cond do
              is_binary(option_kind) -> option_kind
              is_atom(option_kind) -> Atom.to_string(option_kind)
              true -> nil
            end

          if normalized_kind == kind do
            Map.get(opt, "optionId")
          end

        _invalid ->
          nil
      end)
    end)
  end

  defp pick_option(_options, _kinds), do: nil

  # Capability identity comes from machine-readable ACP fields. `title` is a
  # final compatibility fallback only when it is itself a bounded identifier;
  # native agents may put an entire command description there.
  defp canonical_tool_name(tool_call, provider) when is_map(tool_call) do
    candidates = [
      Map.get(tool_call, "name") || Map.get(tool_call, :name),
      Map.get(tool_call, "toolName") || Map.get(tool_call, :toolName),
      Map.get(tool_call, "tool_name") || Map.get(tool_call, :tool_name),
      Map.get(tool_call, "kind") || Map.get(tool_call, :kind),
      extract_from_tool_call_id(
        Map.get(tool_call, "toolCallId") || Map.get(tool_call, :toolCallId)
      ),
      Map.get(tool_call, "title") || Map.get(tool_call, :title)
    ]

    case Enum.find_value(candidates, &normalize_tool_name/1) do
      nil -> opaque_provider_tool_name(provider, tool_call)
      tool_name -> {:ok, tool_name}
    end
  end

  defp canonical_tool_name(_tool_call, _provider),
    do: {:error, :unrecognized_tool_identity}

  # Kiro CLI 2.x emits spec-valid permission requests with only an opaque
  # `tooluse_*` id and a descriptive title. Bind those calls to one coarse,
  # provider-scoped capability instead of treating the title as authority.
  # Richer Kiro payloads still take the structured-name path above.
  defp opaque_provider_tool_name(:kiro, tool_call) do
    case Map.get(tool_call, "toolCallId") || Map.get(tool_call, :toolCallId) do
      id when is_binary(id) and byte_size(id) <= 136 ->
        if Regex.match?(@kiro_tool_call_id_pattern, id),
          do: {:ok, "kiro"},
          else: {:error, :unrecognized_tool_identity}

      _other ->
        {:error, :unrecognized_tool_identity}
    end
  end

  defp opaque_provider_tool_name(_provider, _tool_call),
    do: {:error, :unrecognized_tool_identity}

  defp normalize_tool_name(name) when is_atom(name) and name not in [nil, true, false],
    do: normalize_tool_name(Atom.to_string(name))

  defp normalize_tool_name(name) when is_binary(name) do
    if name != "" and byte_size(name) <= @max_tool_name_bytes and String.valid?(name) and
         Regex.match?(@tool_name_pattern, name) do
      name
    end
  end

  defp normalize_tool_name(_), do: nil

  # Gemini's toolCallId pattern: "<tool_name>__<tool_name>_<timestamp>_<idx>"
  # e.g. "run_shell_command__run_shell_command_1780853379688_0"
  defp extract_from_tool_call_id(id) when is_binary(id) do
    case String.split(id, "__", parts: 2) do
      [name, _rest] when name != "" -> name
      _ -> nil
    end
  end

  defp extract_from_tool_call_id(_), do: nil

  @doc """
  Handle file read requests from the ACP agent.

  Validates the path stays within `workspace_root` via SafePath, then checks
  FileGuard authorization before reading.
  """
  def handle_file_read(session_id, path, _opts, state) do
    audited_file_callback(state, session_id, path, "read", fn -> do_file_read(path, state) end)
  end

  defp do_file_read(path, state) do
    with {:ok, resolved} <- admit_file(path, :read, state),
         :ok <- Arbor.Security.InvocationProvenance.admit_effect() do
      case File.read(resolved) do
        {:ok, content} -> {:ok, content, state}
        {:error, reason} -> {:error, to_string(reason), state}
      end
    else
      {:error, reason} -> {:error, format_denial(reason), state}
    end
  end

  @doc """
  Handle file write requests from the ACP agent.

  Same path validation and authorization as reads, with `:write` operation.
  """
  def handle_file_write(session_id, path, content, _opts, state) do
    audited_file_callback(state, session_id, path, "write", fn ->
      do_file_write(path, content, state)
    end)
  end

  defp do_file_write(path, content, state) do
    with {:ok, resolved} <- admit_file(path, :write, state),
         :ok <- Arbor.Security.InvocationProvenance.admit_effect() do
      case File.write(resolved, content) do
        :ok -> {:ok, state}
        {:error, reason} -> {:error, to_string(reason), state}
      end
    else
      {:error, reason} -> {:error, format_denial(reason), state}
    end
  end

  @doc false
  def terminate(_reason, _state), do: :ok

  defp audited_file_callback(state, session_id, path, operation, fun) do
    result =
      Arbor.Security.InvocationProvenance.run(
        %{
          principal_id: state.agent_id,
          surface: :acp_file,
          tool: operation,
          session_id: session_id,
          destination: path
        },
        fun
      )

    case result do
      {:error, :invocation_audit_unavailable} ->
        {:error, "durable security audit unavailable", state}

      other ->
        other
    end
  end

  # -- Private --

  # `Arbor.Security` records its own decisions. Nobody else would record these.
  defp deny(agent_id, resource_uri, reason) do
    record_decision(agent_id, resource_uri, {:denied, reason})
    {:denied, reason}
  end

  defp record_decision(agent_id, resource_uri, decision),
    do: Arbor.Security.record_authorization(agent_id || "anonymous", resource_uri, decision)

  # The address of a file as the request names it, or of all files if it names none.
  defp file_uri(path, operation, %{workspace_root: root}) when is_binary(path) do
    path = if root, do: Path.absname(path, root), else: path
    Arbor.Security.FileGuard.resource_uri(operation, path)
  end

  defp file_uri(_path, operation, _state), do: "arbor://fs/#{operation}"

  # ACP authority is necessary but never substitutes for the Shell facade's
  # command validation and configured Trust-aware authorizer. In particular,
  # checking only Trust.Policy.confirmation_mode would miss ApprovalGuard's
  # always-locked floor when a configured policy resolves shell to :auto.
  defp authorize_shell_tool(tool_name, tool_call, state) do
    resource_uri = "arbor://acp/tool/#{tool_name}"

    if ToolClass.shell?(tool_name, tool_call) do
      with {:ok, command, opts} <- ToolClass.shell_input(tool_call, state.workspace_root) do
        case Arbor.Shell.authorize(state.agent_id, command, opts) do
          {:ok, :authorized} ->
            :authorized

          {:ok, :pending_approval, request_id} ->
            await_human_approval(state.agent_id, request_id, "arbor://shell/exec", state)

          # Trust or the security kernel refused the command, and has recorded that.
          {:error, :unauthorized} ->
            {:denied, "shell authorization denied: unauthorized"}

          {:error, reason} ->
            deny_shell(state, resource_uri, "denied: #{bounded_reason(reason)}")

          _ ->
            deny_shell(state, resource_uri, "returned an invalid result")
        end
      else
        {:error, reason} ->
          deny_shell(state, resource_uri, "denied: #{bounded_reason(reason)}")
      end
    else
      :authorized
    end
  rescue
    _ -> deny_shell(state, "arbor://acp/tool/#{tool_name}", "unavailable")
  catch
    _, _ -> deny_shell(state, "arbor://acp/tool/#{tool_name}", "unavailable")
  end

  # By now the grant for the tool stands in the log as used.
  defp deny_shell(state, resource_uri, why),
    do: deny(state.agent_id, resource_uri, "shell authorization #{why}")

  # The grant for a file tool says which tool may be used, not on which file.
  defp authorize_file_tool(tool_name, tool_call, state) do
    case ToolClass.file_operation(tool_name, tool_call) do
      nil -> :authorized
      operation -> authorize_named_files(tool_call, operation, state)
    end
  rescue
    _ -> deny(state.agent_id, "arbor://acp/tool/#{tool_name}", "file authorization unavailable")
  catch
    _, _ ->
      deny(state.agent_id, "arbor://acp/tool/#{tool_name}", "file authorization unavailable")
  end

  defp authorize_named_files(tool_call, operation, state) do
    with {:ok, paths} <- ToolClass.file_paths(tool_call),
         :ok <- check_unnamed_file(paths, operation, state.adapter) do
      Enum.find_value(paths, :authorized, fn path ->
        case authorize_named_path(path, operation, state) do
          :ok -> nil
          {:error, reason} -> deny_file(path, operation, reason, state)
        end
      end)
    else
      {:error, reason} -> deny_file(nil, operation, reason, state)
    end
  end

  defp deny_file(path, operation, reason, state) do
    uri = file_uri(path, operation, state)
    deny(state.agent_id, uri, "file access denied: #{bounded_reason(reason)}")
  end

  # Codex edits files in the session's directory without a question. It asks about an
  # edit that its sandbox does not allow, and does not say which file that is.
  defp check_unnamed_file([], :write, adapter) when adapter in @codex_adapters,
    do: {:error, :unverifiable_acp_file_path}

  defp check_unnamed_file(_paths, _operation, _adapter), do: :ok

  defp authorize_named_path(path, operation, %{workspace_root: nil} = state),
    do: authorize_elsewhere(path, operation, state)

  defp authorize_named_path(path, operation, %{workspace_root: root} = state) do
    case SafePath.resolve_within(path, root) do
      {:ok, resolved} -> check_path_rules(state.agent_id, resolved, operation)
      {:error, _outside} = error when operation == :write -> error
      {:error, _outside} -> authorize_elsewhere(Path.absname(path, root), operation, state)
    end
  end

  # Without a directory nobody can say which file a relative path means.
  defp authorize_elsewhere(path, operation, state) do
    with true <- SafePath.absolute?(path),
         {:ok, resolved} <- SafePath.resolve_real_allow_missing(path) do
      authorize_file(state.agent_id, resolved, operation)
    else
      _ -> {:error, :unverifiable_acp_file_path}
    end
  end

  # `FileGuard` records nothing.
  defp admit_file(path, operation, state) do
    result =
      with {:ok, resolved} <- validate_path(path, state.workspace_root),
           :ok <- authorize_file(state.agent_id, resolved, operation),
           do: {:ok, resolved}

    decision =
      case result do
        {:ok, _resolved} -> :granted
        {:error, reason} -> {:denied, bounded_reason(reason)}
      end

    record_decision(state.agent_id, file_uri(path, operation, state), decision)
    result
  end

  # Path validation: when workspace_root is set, enforce SafePath bounds.
  # When no workspace_root, allow any path (backward compat).
  defp validate_path(path, nil), do: {:ok, path}

  defp validate_path(path, workspace_root) do
    case SafePath.resolve_within(path, workspace_root) do
      {:ok, resolved} -> {:ok, resolved}
      {:error, _} = error -> error
    end
  end

  # File authorization via FileGuard.
  # FileGuard does its own SafePath check internally, but we pre-check in validate_path
  # to give better error messages for workspace_root violations.
  # @doc false — public for testability (the fail-closed regression test injects
  # a raising file_guard_module). Production callers reach it via the read/write
  # path; the head clauses must stay together so both are `def`.
  #
  # SECURITY (codex authz.acp-session-anonymous-file-access, HIGH): a nil
  # agent_id means the session was created WITHOUT a caller identity (the
  # entrypoint bug fixed in Arbor.Actions.Acp). The only caller of this function
  # is the ACP handler itself, and every real ACP session represents an owning
  # Arbor agent — there are no legitimate "system" file callbacks here. Pre-fix
  # this clause returned :ok, auto-authorizing the external coding agent's file
  # reads/writes as anonymous (bounded only by workspace_root, and UNBOUNDED
  # when no workspace_root was set). Fail closed.
  @doc false
  def authorize_file(nil, _path, _operation), do: {:error, :no_agent_identity}

  def authorize_file(agent_id, path, operation) do
    with :ok <- check_path_rules(agent_id, path, operation) do
      case file_guard_module().authorize(agent_id, path, operation) do
        {:ok, _resolved} -> :ok
        {:error, reason} -> {:error, reason}
      end
    end
  rescue
    # FAIL CLOSED: a crash while checking file access must DENY, never grant.
    # (2026-06-09 Sentinel finding — the previous `:ok` auto-authorized a file
    # operation on any exception/exit from FileGuard.)
    e -> {:error, {:authorization_check_failed, Arbor.LLM.external_exception_message(e)}}
  catch
    # A missing CapabilityStore exits :noproc from the read client. That is
    # security being down, not a malformed path, so callers get the stable
    # denial instead of a sanitized crash tuple.
    :exit, {:noproc, _reason} ->
      {:error, :security_unavailable}

    kind, reason ->
      {:error, {:authorization_check_failed, kind, Arbor.LLM.sanitize_external_reason(reason)}}
  end

  # FileGuard knows the grants of the agent, not the rules in its trust profile.
  # Only a rule that blocks is enforced here. A file request cannot wait for a
  # person, so under a rule that asks, the grant has to allow it by itself. While the
  # trust of the agent is frozen, no grant does.
  defp check_path_rules(agent_id, path, operation) do
    uri = Arbor.Security.FileGuard.resource_uri(operation, path)

    case trust_policy_module() do
      {:ok, policy_module} ->
        cond do
          policy_module.confirmation_mode(agent_id, uri) not in [:auto, :gated] ->
            {:error, :policy_denied}

          function_exported?(policy_module, :frozen?, 2) and
              policy_module.frozen?(agent_id, uri) ->
            {:error, :trust_frozen}

          true ->
            :ok
        end

      _unavailable ->
        {:error, :trust_policy_unavailable}
    end
  end

  # Generic action authorization via Security.authorize/4.
  # SECURITY (codex authz.acp-session-anonymous-file-access, HIGH): a nil
  # agent_id means caller identity was dropped at session creation. Pre-fix this
  # returned :authorized, auto-approving the coding agent's tool/permission
  # requests anonymously. Fail closed (deny) — the same reasoning as
  # authorize_file/3 above.
  defp authorize_action(nil, resource_uri, _action, _state),
    do: deny(nil, resource_uri, "no agent identity (anonymous ACP session denied)")

  defp authorize_action(agent_id, resource_uri, action, state) do
    # Check trust confirmation mode first (if available), then security authorization.
    with :authorized <- check_confirmation_mode(agent_id, resource_uri, state),
         :authorized <- check_security_authorize(agent_id, resource_uri, action, state) do
      :authorized
    end
  end

  # Trust policy integration via runtime bridge (arbor_ai does not depend on arbor_trust).
  # An unavailable trust owner is a denial; a restart must never erase an
  # earned-autonomy confirmation ceiling.
  #
  # `:gated` means the trust policy says "this resource requires human
  # approval at this agent's tier" — it's the trust system's way of
  # saying "ask the human". Escalate via HITL rather than flat-denying
  # so the operator gets the same Signal/dashboard prompt as a
  # `:pending_approval` from the capability layer. Without this
  # escalation, an `:ask`-tier resource (e.g. `arbor://shell/exec/*`)
  # is unconditionally denied even when the operator is available to
  # approve it.
  defp check_confirmation_mode(agent_id, resource_uri, state) do
    case trust_policy_module() do
      {:ok, policy_module} ->
        case apply(policy_module, :confirmation_mode, [agent_id, resource_uri]) do
          :auto ->
            :authorized

          :gated ->
            # Escalate to a human only when the agent actually holds a
            # capability for this tool. An agent with no `arbor://acp/tool/*`
            # grant (the quickstart `conversationalist`) used to sit here for
            # the full `permission_timeout_ms` on every tool the CLI tried —
            # 3 × 60 s inside one chat turn on 2026-08-27 — waiting for an
            # operator who was never shown the request. "Not granted" is a
            # deny, not a question.
            if holds_capability?(agent_id, resource_uri) do
              escalate_for_trust_approval(agent_id, resource_uri, state)
            else
              deny(agent_id, resource_uri, "tool not granted to this agent")
            end

          :deny ->
            deny(agent_id, resource_uri, "denied by trust policy")

          _invalid ->
            deny(agent_id, resource_uri, "invalid trust policy decision")
        end

      :unavailable ->
        deny(agent_id, resource_uri, "trust policy unavailable")

      {:error, _reason} ->
        deny(agent_id, resource_uri, "trust policy unavailable")
    end
  rescue
    _exception -> deny(agent_id, resource_uri, "trust policy check failed")
  catch
    _kind, _reason -> deny(agent_id, resource_uri, "trust policy check failed")
  end

  defp trust_policy_module do
    case Application.fetch_env(:arbor_ai, :trust_policy_module) do
      {:ok, module} ->
        validate_trust_policy_module(module)

      :error ->
        if Process.whereis(Arbor.Trust.Manager) do
          validate_trust_policy_module(Arbor.Trust.Policy)
        else
          :unavailable
        end
    end
  end

  defp validate_trust_policy_module(module) when is_atom(module) do
    if Code.ensure_loaded?(module) and function_exported?(module, :confirmation_mode, 2),
      do: {:ok, module},
      else: {:error, :invalid_trust_policy_module}
  end

  defp validate_trust_policy_module(_module), do: {:error, :invalid_trust_policy_module}

  # Trust gate escalation. The capability layer's pending_approval path
  # already calls InteractionRouter.request inside Security.Escalation;
  # the trust gate doesn't go through Security, so we submit the
  # interaction directly here. After submission, the wait path is
  # shared with the capability-layer escalation via await_human_approval.
  defp escalate_for_trust_approval(agent_id, resource_uri, state) do
    cond do
      not interaction_router_available?() ->
        Logger.warning(
          "[AcpSession.Handler] trust-gated #{resource_uri} but InteractionRouter unavailable — failing closed"
        )

        deny(agent_id, resource_uri, "trust-gated and HITL routing unavailable")

      not operator_reachable?(agent_id) ->
        # Nobody is attached to answer (no dashboard/Signal/HITL presence for
        # this agent's operator): waiting `permission_timeout_ms` would only
        # stall the turn. Deny now; the agent learns the reason immediately.
        deny(
          agent_id,
          resource_uri,
          "requires operator approval but no approval channel is attached"
        )

      true ->
        submit_trust_escalation(agent_id, resource_uri, state)
    end
  end

  # Is any approval channel present for this agent's operator? Answered by the
  # comms presence tracker (dashboard sessions, Signal presence, HITL
  # consumers). Injectable via `:presence_module` (`active_channels/1`); when
  # no presence source is available we keep the historical behaviour (wait).
  @doc false
  def operator_reachable?(agent_id) do
    module = Application.get_env(:arbor_ai, :presence_module, Arbor.Comms.PresenceTracker)

    if Code.ensure_loaded?(module) and function_exported?(module, :active_channels, 1) do
      case module.active_channels(operator_user_id_for(agent_id)) do
        channels when is_list(channels) -> channels != []
        _other -> true
      end
    else
      true
    end
  rescue
    _ -> true
  catch
    _, _ -> true
  end

  defp submit_trust_escalation(agent_id, resource_uri, state) do
    attrs = %{
      kind: :approval,
      agent_id: agent_id,
      user_id: operator_user_id_for(agent_id),
      description: "Trust gate: #{resource_uri} requires human approval",
      resource_uri: resource_uri,
      metadata: %{source: :trust_policy_gated}
    }

    case apply(Arbor.Comms.InteractionRouter, :request, [attrs, []]) do
      {:ok, request_id} ->
        Arbor.Security.record_approval_requested(agent_id, request_id, resource_uri)
        await_human_approval(agent_id, request_id, resource_uri, state)

      {:error, reason} ->
        Logger.warning(
          "[AcpSession.Handler] trust-gate escalation failed for #{resource_uri}: #{bounded_reason(reason)} — failing closed"
        )

        deny(agent_id, resource_uri, "trust gate escalation failed: #{bounded_reason(reason)}")
    end
  rescue
    e ->
      Logger.warning(
        "[AcpSession.Handler] trust-gate escalation crashed for #{resource_uri}: #{Arbor.LLM.external_exception_message(e)}"
      )

      deny(agent_id, resource_uri, "trust gate escalation crashed")
  catch
    kind, reason ->
      Logger.warning(
        "[AcpSession.Handler] trust-gate escalation #{kind} for #{resource_uri}: #{bounded_reason(reason)}"
      )

      deny(agent_id, resource_uri, "trust gate escalation failed")
  end

  defp interaction_router_available? do
    Code.ensure_loaded?(Arbor.Comms.InteractionRouter) and
      function_exported?(Arbor.Comms.InteractionRouter, :request, 2)
  end

  # Resolve the operator user_id for routing. Uses Arbor.Comms.operator_for_agent/1
  # when available (which reads the configured operator from
  # :arbor_comms, :signal, :interaction_user_id) and falls back to the
  # agent_id itself for symmetry with the legacy behavior.
  defp operator_user_id_for(agent_id) do
    if Code.ensure_loaded?(Arbor.Comms) and
         function_exported?(Arbor.Comms, :operator_for_agent, 1) do
      apply(Arbor.Comms, :operator_for_agent, [agent_id])
    else
      agent_id
    end
  end

  # @doc false — public for testability (the fail-closed regression test injects
  # a raising security_module). Production callers reach it via authorize_action.
  @doc false
  def check_security_authorize(agent_id, resource_uri, action, state) do
    # `verify_identity: false` — the ACP handler is an internal caller.
    # The `agent_id` was set at `Handler.init/1` time from session opts
    # (which are locked down via signed caps for pipelines), so the
    # identity is already established by construction. The signed-
    # request gate is for external authn — ExMCP's
    # `session/request_permission` JSON-RPC doesn't carry one and
    # shouldn't need to, since the agent identity is intrinsic to the
    # session itself.
    case security_module().authorize(agent_id, resource_uri, action, verify_identity: false) do
      {:ok, :authorized} ->
        :authorized

      {:ok, :pending_approval, request_id} ->
        # Escalation already fired inside Security.authorize → Escalation
        # → InteractionRouter. Operator sees the prompt on their active
        # channel (dashboard, Signal, etc.). Block here until the operator
        # responds — that's the contract the agent expects from a
        # synchronous permission_request.
        await_human_approval(agent_id, request_id, resource_uri, state)

      {:error, reason} ->
        {:denied, bounded_reason(reason)}

      _unexpected ->
        {:denied, "authorization check returned an invalid result"}
    end
  rescue
    # FAIL CLOSED: a crash while consulting security must DENY, never grant.
    # (2026-06-09 Sentinel finding — the previous `:authorized` auto-granted an
    # ACP action on any exception/exit from Security.authorize.)
    e -> {:denied, "authorization check failed: #{Arbor.LLM.external_exception_message(e)}"}
  catch
    kind, reason -> {:denied, "authorization check #{kind}: #{bounded_reason(reason)}"}
  end

  # Security and trust modules are code-owned injection seams. They are never
  # selected from handler opts or caller-controlled ACP request data.
  defp security_module, do: Application.get_env(:arbor_ai, :security_module, Arbor.Security)

  # Side-effect-free "does this agent hold a capability that could authorize
  # `resource_uri`?" — no usage counters, no signals. Used to decide whether a
  # trust-gated tool is worth asking a human about at all. A security module
  # that cannot enumerate capabilities (test doubles, minimal deployments)
  # keeps the historical behaviour of escalating.
  @doc false
  def holds_capability?(agent_id, resource_uri) when is_binary(agent_id) do
    module = security_module()

    if function_exported?(module, :list_capabilities, 2) and
         function_exported?(module, :capability_authorizes?, 3) do
      case module.list_capabilities(agent_id, []) do
        {:ok, capabilities} when is_list(capabilities) ->
          Enum.any?(capabilities, &module.capability_authorizes?(&1, resource_uri, []))

        _other ->
          false
      end
    else
      true
    end
  rescue
    _exception -> false
  catch
    _kind, _reason -> false
  end

  def holds_capability?(_agent_id, _resource_uri), do: false

  defp file_guard_module,
    do: Application.get_env(:arbor_ai, :file_guard_module, Arbor.Security.FileGuard)

  @doc false
  # Public for testability — production callers go through
  # check_security_authorize. Waits for the operator's answer, which can be there
  # already, and maps it to a handler authorization decision. Uses a Task so
  # subscription + receive happen in a child process — non-matching messages die
  # with the Task instead of polluting the HandlerRunner GenServer's mailbox
  # (it has no catchall handle_info).
  def await_human_approval(agent_id, request_id, resource_uri, state) do
    pubsub_name = Arbor.Comms.PubSub
    timeout_ms = state.permission_timeout_ms

    # Push-notify subscribers (Signal bridge, dashboards, MCP task watchers)
    # that the ACP session has gone idle waiting for an operator decision.
    # Distinct from acp_session_completed (finished work) and inactivity timeout
    # (stuck silence → abort).
    emit_awaiting_approval(agent_id, request_id, resource_uri, state)

    if pubsub_available?(pubsub_name) do
      # The question is closed when the time is up, so a later answer is refused and
      # nobody believes that it had an effect.
      task =
        Task.async(fn ->
          Arbor.Comms.await_interaction_response(request_id, agent_id, timeout: timeout_ms)
        end)

      # Outer yield gets a small slack window beyond the inner timeout
      # so the Task can return it before we kill it.
      case Task.yield(task, timeout_ms + 1_000) || Task.shutdown(task, :brutal_kill) do
        {:ok, {:ok, :approved, _metadata}} ->
          confirm_approval(agent_id, request_id, resource_uri)

        {:ok, {:ok, :rejected, _metadata}} ->
          Logger.info("[AcpSession.Handler] human rejected #{resource_uri}")
          record_refusal(agent_id, request_id)
          {:denied, "denied by human operator"}

        {:ok, {:ok, other, _metadata}} ->
          Logger.warning(
            "[AcpSession.Handler] unexpected operator response for #{resource_uri}: #{bounded_reason(other)}"
          )

          {:denied, "unexpected operator response: #{bounded_reason(other)}"}

        {:ok, {:error, :timeout}} ->
          Logger.info("[AcpSession.Handler] approval timed out for #{resource_uri}")
          {:denied, "operator did not respond in time"}

        {:ok, {:error, reason}} ->
          Logger.warning(
            "[AcpSession.Handler] no answer for #{resource_uri}: #{bounded_reason(reason)}"
          )

          {:denied, "the question was not answered: #{bounded_reason(reason)}"}

        nil ->
          # Outer yield timed out; Task.shutdown returned nil because we
          # already shut it down.
          Logger.warning(
            "[AcpSession.Handler] approval task did not respond within outer slack window for #{resource_uri}"
          )

          {:denied, "operator did not respond in time"}

        {:exit, reason} ->
          Logger.warning(
            "[AcpSession.Handler] approval task crashed for #{resource_uri}: #{bounded_reason(reason)}"
          )

          {:denied, "approval task crashed"}
      end
    else
      # PubSub isn't running (Arbor.Comms not started in this BEAM, or test
      # scenario). Fail closed — the operator can't be reached.
      Logger.warning(
        "[AcpSession.Handler] HITL PubSub unavailable; failing closed for #{resource_uri}"
      )

      {:denied, "HITL routing unavailable"}
    end
  end

  # The yes takes effect here, because the provider then runs the tool by itself. Like
  # every other approval it has to be stored before that.
  defp confirm_approval(agent_id, request_id, resource_uri) do
    with {:ok, answer} <- committed_answer(agent_id, request_id),
         :ok <- trust_module().confirm_approval(:interaction, request_id, answer) do
      Logger.info("[AcpSession.Handler] human approved #{resource_uri}")
      :authorized
    else
      {:error, reason} -> unconfirmed(resource_uri, reason)
    end
  rescue
    exception -> unconfirmed(resource_uri, exception.__struct__)
  catch
    kind, _reason -> unconfirmed(resource_uri, kind)
  end

  defp unconfirmed(resource_uri, reason) do
    Logger.warning(
      "[AcpSession.Handler] approval of #{resource_uri} not confirmed: #{bounded_reason(reason)}"
    )

    {:denied, "the approval could not be confirmed"}
  end

  # A refusal stands without its record.
  defp record_refusal(agent_id, request_id) do
    with {:ok, answer} <- committed_answer(agent_id, request_id),
         do: trust_module().record_approval_answer(:interaction, request_id, answer)

    :ok
  rescue
    _ -> :ok
  catch
    _, _ -> :ok
  end

  # The message that ends the wait is only a wake-up call. What was asked and answered is
  # what the owner of the question has stored.
  defp committed_answer(agent_id, request_id) do
    case Arbor.Comms.get_answered_approval(request_id) do
      {:ok, %{agent_id: ^agent_id} = answer} ->
        {:ok, Map.take(answer, [:agent_id, :principal_id, :resource_uri, :decision])}

      _ ->
        {:error, :approval_evidence_unavailable}
    end
  end

  # A runtime bridge like `trust_policy_module/0`: arbor_ai does not depend on arbor_trust.
  defp trust_module, do: Application.get_env(:arbor_ai, :trust_module, Arbor.Trust)

  defp pubsub_available?(name) do
    Code.ensure_loaded?(Phoenix.PubSub) and Process.whereis(name) != nil
  end

  defp emit_awaiting_approval(agent_id, request_id, resource_uri, state) do
    if Code.ensure_loaded?(Arbor.Signals) and function_exported?(Arbor.Signals, :emit, 3) do
      Arbor.Signals.emit(:agent, :acp_session_awaiting_approval, %{
        agent_id: agent_id,
        proposal_id: request_id,
        resource_uri: resource_uri,
        session_id: Map.get(state, :session_id) || Map.get(state, "session_id"),
        provider: Map.get(state, :provider) || Map.get(state, "provider"),
        source: :acp_permission
      })
    end

    :ok
  rescue
    _ -> :ok
  catch
    _kind, _reason -> :ok
  end

  defp format_denial(:path_traversal), do: "access denied: path traversal attempt"
  defp format_denial(:invalid_path), do: "access denied: invalid path"
  defp format_denial(:no_capability), do: "access denied: missing file capability"
  defp format_denial(:pattern_mismatch), do: "access denied: path not in allowed patterns"
  defp format_denial(:expired), do: "access denied: capability expired"

  defp format_denial(reason) when is_binary(reason),
    do: "access denied: #{bounded_reason(reason)}"

  defp format_denial(reason), do: "access denied: #{bounded_reason(reason)}"

  defp bounded_reason(reason), do: Arbor.LLM.inspect_external_reason(reason)
end
