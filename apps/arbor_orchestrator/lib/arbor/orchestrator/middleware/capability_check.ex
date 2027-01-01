defmodule Arbor.Orchestrator.Middleware.CapabilityCheck do
  alias Arbor.Actions.Catalog, as: ActionCatalog

  @moduledoc """
  Mandatory middleware that checks capability authorization before node execution.

  Bridges to `Arbor.Security.authorize/4` when available. Halts execution if the
  agent lacks the required capability for the node's operation.

  When a compiled node has `capabilities_required` populated by the IR Compiler,
  ALL listed capabilities are checked. Falls back to a single type-based URI
  for uncompiled graphs.

  When the security subsystem is unavailable, behavior follows
  `Arbor.Orchestrator.Config.security_required?()` (fail-closed by default).

  ## Token Assigns

    - `:agent_id` — the execution principal bound by `RunAuthorization`
    - `:skip_capability_check` — set to true to bypass this middleware
  """

  use Arbor.Orchestrator.Middleware

  alias Arbor.Common.SafePath
  alias Arbor.Contracts.Security.{Capability, SigningAuthority}
  alias Arbor.Orchestrator.Engine.{Outcome, RunAuthorization}
  alias Arbor.Orchestrator.Handlers.Registry
  alias Arbor.Orchestrator.Stdlib.Aliases

  @impl true
  def before_node(token) do
    cond do
      Map.get(token.assigns, :skip_capability_check, false) ->
        token

      Map.get(token.assigns, :authorization) == false ->
        token

      not match?(%RunAuthorization{}, Map.get(token.assigns, :run_authorization)) ->
        halt(token, "Missing immutable run authorization")

      # SigningAuthority key presence (including nil/malformed) bypasses Config
      # availability precheck and uses the fixed Arbor.Security path in
      # check_capabilities/1. Invalid values fail closed there — never legacy.
      Map.has_key?(token.assigns, :signing_authority) ->
        check_capabilities(token)

      not Arbor.Orchestrator.Config.security_available?() ->
        halt(token, "Security subsystem unavailable (fail-closed)")

      true ->
        check_capabilities(token)
    end
  end

  @orchestrator_uri_prefix "arbor://orchestrator/execute/"
  @pipeline_run_uri "arbor://action/pipeline/run"

  @doc """
  Returns the list of capability URIs required for a node.

  Uses `node.capabilities_required` if populated by IR Compiler,
  otherwise falls back to a single URI derived from the node type.

  Bare capability names (e.g. `"llm_query"`) are normalized to full
  URIs (`"arbor://orchestrator/execute/llm_query"`) so they can be
  matched against wildcard grants like `"arbor://orchestrator/execute/**"`.
  """
  @spec capability_resources(Arbor.Orchestrator.Graph.Node.t()) :: [String.t()]
  def capability_resources(node) do
    # Read defensively: a fully-built %Graph.Node{} always carries
    # `capabilities_required` (defaults to []), but uncompiled / partially
    # constructed nodes may omit the key entirely. Absence means "no caps
    # populated by the IR Compiler" — fall back to the type-based URI rather
    # than crashing with a KeyError.
    declared =
      case Map.get(node, :capabilities_required, []) do
        caps when is_list(caps) -> Enum.flat_map(caps, &normalize_capability_uri(&1, node))
        _ -> []
      end

    resources = Enum.uniq(declared ++ derived_effect_resources(node))

    if resources == [] do
      [@orchestrator_uri_prefix <> Map.get(node.attrs, "type", "unknown")]
    else
      resources
    end
  end

  defp normalize_capability_uri(cap, node)
       when cap in ["file_read", "arbor://orchestrator/execute/file_read"],
       do: [file_read_resource(node)]

  defp normalize_capability_uri(cap, node)
       when cap in ["file_write", "arbor://orchestrator/execute/file_write"],
       do: [file_write_resource(node)]

  defp normalize_capability_uri(cap, node)
       when cap in ["shell_exec", "arbor://orchestrator/execute/shell_exec"],
       do: [shell_or_exec_resource(node)]

  defp normalize_capability_uri("arbor://pipeline/run", _node),
    do: [@pipeline_run_uri]

  defp normalize_capability_uri(cap, _node) when is_binary(cap) do
    if String.starts_with?(cap, "arbor://") do
      [cap]
    else
      [@orchestrator_uri_prefix <> cap]
    end
  end

  defp check_capabilities(token) do
    case Map.get(token.assigns, :agent_id) do
      agent_id when is_binary(agent_id) and agent_id != "" ->
        check_all_resources(token, agent_id, capability_resources(token.node))

      _ ->
        halt(token, "Missing execution principal (fail-closed)")
    end
  end

  defp check_all_resources(token, _agent_id, []), do: token

  defp check_all_resources(token, agent_id, [resource | rest]) do
    with {:ok, resource, mode} <- resolve_authorization_resource(token, resource),
         {:ok, auth_opts} <- build_auth_opts(token, resource),
         :ok <- authorize_caller(token, resource, auth_opts),
         :ok <- check_path_rules(token, agent_id, resource, auth_opts),
         :ok <- check_freeze(token, agent_id, resource, mode) do
      case authorize_resource(token, agent_id, resource, auth_opts, mode) do
        {:ok, :authorized} ->
          check_all_resources(token, agent_id, rest)

        # Explicit-path (FileGuard) authorizations can return a 3-tuple carrying
        # the resolved path; a granted authorization still proceeds.
        {:ok, :authorized, _resolved_path} ->
          check_all_resources(token, agent_id, rest)

        {:ok, :pending_approval, proposal_id} ->
          halt(
            token,
            "Capability check pending approval: #{resource} " <>
              "(proposal #{inspect(proposal_id)})"
          )

        {:error, reason} ->
          halt(token, "Capability check failed: #{resource} (#{inspect(reason)})")

        other ->
          halt(token, "Capability check returned unexpected result: #{inspect(other)}")
      end
    else
      {:error, reason} -> halt(token, format_authorization_error(resource, reason))
    end
  rescue
    error ->
      Token.halt(
        token,
        "capability check error for #{resource}",
        %Outcome{
          status: :fail,
          failure_reason: "Capability check error (#{inspect(error)}) — failing closed"
        }
      )
  catch
    :exit, reason ->
      Token.halt(
        token,
        "capability check exit for #{resource}",
        %Outcome{
          status: :fail,
          failure_reason: "Capability check exit (#{inspect(reason)}) — failing closed"
        }
      )
  end

  # SigningAuthority path: fixed Arbor.Security facade only — never consults
  # Config.security_module (test doubles must not affect this path).
  # Present invalid :signing_authority (including nil) fails closed — never legacy.
  defp resolve_authorization_resource(token, resource) do
    case source_bound_native_action(token, resource) do
      mode when mode in [:fixed_conversation, :fixed_facade] ->
        with {:ok, %{resource: effective, admission_owner: owner}} <-
               Arbor.Orchestrator.Handlers.ExecHandler.authorization_resource(
                 token.node,
                 token.context,
                 token.assigns.run_authorization
               ),
             true <- mode != :fixed_facade or owner == :actions_facade do
          # Keep the original fixed-boundary classification. A parameterized
          # resource cannot downgrade this into an ordinary spending gate.
          {:ok, effective, mode}
        else
          _ -> {:error, :invalid_action_authorization_resource}
        end

      :unsupported ->
        {:error, :source_bound_native_boundary_required}

      :ordinary ->
        {:ok, resource, :ordinary}

      {:error, _} ->
        {:error, :invalid_action_admission_owner}
    end
  end

  defp authorize_resource(token, agent_id, resource, auth_opts, mode)
       when mode in [:fixed_conversation, :fixed_facade] do
    # Mandatory Actions facade owns effect admission and exact approval. This
    # membership preflight never consumes allowance or creates an unattached
    # approval, including autonomous workers without a human command source.
    preflight_native_action(token, agent_id, resource, auth_opts, mode)
  end

  defp authorize_resource(token, agent_id, resource, auth_opts, :ordinary) do
    if actions_facade_asks?(token, agent_id, resource, auth_opts),
      do: {:ok, :authorized},
      else: authorize_ordinary_resource(token, agent_id, resource, auth_opts)
  end

  # The Actions facade authorizes an action node again, for its exact arguments,
  # and it is the one that asks a person and waits for the answer. Presenting a
  # grant that needs approval here as well would open a second request that
  # nothing waits for, and halt the run. Only for the fixed handler and executor:
  # any other code is not known to ask, so its node halts until it is approved.
  defp actions_facade_asks?(token, agent_id, resource, auth_opts) do
    with true <- action_node_resource?(token, resource),
         true <- fixed_action_path?(token),
         Arbor.Security <- security_module(token),
         {:ok, normalized} <-
           Arbor.Security.normalize_authorization_resource_uri(resource, auth_opts),
         {:ok, capabilities} <-
           Arbor.Security.list_capabilities(
             agent_id,
             RunAuthorization.scope_opts(token.assigns.run_authorization)
           ) do
      Enum.any?(
        capabilities,
        &(Capability.requires_approval?(&1) and
            Arbor.Security.capability_authorizes?(&1, normalized, auth_opts))
      )
    else
      _ -> false
    end
  end

  defp source_bound_native_action(token, resource) do
    mode =
      cond do
        not action_node_resource?(token, resource) ->
          :ordinary

        Map.has_key?(token.assigns, :conversation_source) ->
          :fixed_conversation

        true ->
          case Arbor.Actions.authorization_admission_owner(Map.get(token.node.attrs, "action")) do
            {:ok, :ordinary} -> :ordinary
            {:ok, :actions_facade} -> :fixed_facade
            _ -> {:error, :invalid_action_admission_owner}
          end
      end

    if mode in [:fixed_conversation, :fixed_facade] and not fixed_action_path?(token),
      do: :unsupported,
      else: mode
  end

  defp action_node_resource?(token, resource) do
    Registry.node_type(token.node) == "exec" and
      Map.get(token.node.attrs, "target") == "action" and
      resource != @orchestrator_uri_prefix <> "exec" and
      resource == action_resource(Map.get(token.node.attrs, "action"))
  end

  defp fixed_action_path?(token) do
    Map.get(token.assigns, :execution_handler) == Arbor.Orchestrator.Handlers.ExecHandler and
      Map.get(token.assigns, :actions_executor) == Arbor.Orchestrator.ActionsExecutor and
      RunAuthorization.verify_handler(
        token.assigns.run_authorization,
        token.node,
        Arbor.Orchestrator.Handlers.ExecHandler
      ) == :ok
  end

  # A signing authority, valid or not, always means the fixed Security facade.
  defp security_module(token) do
    if Map.has_key?(token.assigns, :signing_authority),
      do: Arbor.Security,
      else: Arbor.Orchestrator.Config.security_module()
  end

  defp preflight_native_action(token, agent_id, resource, auth_opts, mode) do
    with :ok <- validate_native_preflight_source(token, mode),
         {:ok, normalized} <-
           Arbor.Security.normalize_authorization_resource_uri(resource, auth_opts),
         {:ok, capabilities} <-
           Arbor.Security.list_capabilities(
             agent_id,
             RunAuthorization.scope_opts(token.assigns.run_authorization)
           ),
         true <-
           Enum.any?(
             capabilities,
             &Arbor.Security.capability_authorizes?(&1, normalized, auth_opts)
           ) do
      {:ok, :authorized}
    else
      _ -> refuse(agent_id, resource, :native_action_preflight_refused)
    end
  end

  # The kernel records what it decides. It is not asked about what is refused here.
  defp refuse(principal_id, resource, reason) do
    Arbor.Security.record_authorization(principal_id, resource, {:denied, reason})
    {:error, reason}
  end

  defp validate_native_preflight_source(_token, :fixed_facade), do: :ok

  defp validate_native_preflight_source(token, :fixed_conversation) do
    with %{session_pid: session_pid, generation: generation, handle: {authority_pid, source_ref}} =
           source <- token.assigns.conversation_source,
         true <- map_size(source) == 3,
         true <- is_pid(session_pid) and is_pid(authority_pid),
         true <- is_reference(generation) and is_reference(source_ref),
         do: :ok,
         else: (_ -> {:error, :native_action_preflight_refused})
  end

  defp authorize_ordinary_resource(token, agent_id, resource, auth_opts) do
    case Map.fetch(token.assigns, :signing_authority) do
      {:ok, %SigningAuthority{} = authority} ->
        case SigningAuthority.canonicalize(authority) do
          {:ok, _authority} ->
            Arbor.Security.authorize(agent_id, resource, :execute, auth_opts)

          {:error, reason} ->
            {:error, {:invalid_signing_authority, reason}}
        end

      {:ok, _invalid} ->
        {:error, :invalid_signing_authority}

      :error ->
        Arbor.Orchestrator.Config.security_module().authorize(
          agent_id,
          resource,
          :execute,
          auth_opts
        )
    end
  end

  defp build_auth_opts(token, resource) do
    # Fail closed with a shaped error if the before_node RunAuthorization guard
    # is ever bypassed — never raise KeyError into the middleware chain.
    case Map.fetch(token.assigns, :run_authorization) do
      {:ok, %RunAuthorization{} = authority} ->
        base =
          RunAuthorization.scope_opts(authority)
          |> Keyword.put(:workdir, authority.workdir)

        with {:ok, path_opts} <- path_auth_opts(token.node, resource, authority.workdir),
             {:ok, signer_opts} <- signer_auth_opts(token.assigns, resource) do
          source_opts = Map.to_list(Map.take(token.assigns, [:conversation_source]))
          {:ok, base ++ path_opts ++ signer_opts ++ source_opts}
        end

      {:ok, _invalid} ->
        {:error, :invalid_run_authorization}

      :error ->
        {:error, :missing_run_authorization}
    end
  end

  # Prefer SigningAuthority over legacy signer. Authority signing failures
  # fail closed — never fall back to unsigned or signer credentials.
  # Present invalid authority (including nil) never falls through to legacy.
  defp signer_auth_opts(assigns, resource) do
    case Map.fetch(assigns, :signing_authority) do
      {:ok, %SigningAuthority{} = signing_authority} ->
        case SigningAuthority.canonicalize(signing_authority) do
          {:ok, signing_authority} ->
            case Arbor.Security.sign_with_authority(signing_authority, resource) do
              {:ok, signed_request} -> {:ok, [signed_request: signed_request]}
              {:error, reason} -> {:error, {:authority_signing_failed, reason}}
            end

          {:error, reason} ->
            {:error, {:invalid_signing_authority, reason}}
        end

      {:ok, _invalid} ->
        {:error, :invalid_signing_authority}

      :error ->
        legacy_signer_auth_opts(assigns, resource)
    end
  end

  defp legacy_signer_auth_opts(assigns, resource) do
    case Map.get(assigns, :signer) do
      signer when is_function(signer, 1) ->
        case signer.(resource) do
          {:ok, signed_request} -> {:ok, [signed_request: signed_request]}
          {:error, reason} -> {:error, {:signing_failed, reason}}
          other -> {:error, {:invalid_signer_result, other}}
        end

      _ ->
        {:ok, []}
    end
  end

  defp authorize_caller(token, resource, auth_opts) do
    case Map.fetch(token.assigns, :run_authorization) do
      {:ok, %RunAuthorization{} = authority} ->
        if authority.caller_id == authority.execution_principal do
          :ok
        else
          case Map.fetch(token.assigns, :signing_authority) do
            {:ok, %SigningAuthority{} = signing_authority} ->
              case SigningAuthority.canonicalize(signing_authority) do
                {:ok, _authority} ->
                  authorize_caller_with_security(Arbor.Security, authority, resource, auth_opts)

                {:error, reason} ->
                  {:error, {:invalid_signing_authority, reason}}
              end

            {:ok, _invalid} ->
              {:error, :invalid_signing_authority}

            :error ->
              security = Arbor.Orchestrator.Config.security_module()
              authorize_caller_with_security(security, authority, resource, auth_opts)
          end
        end

      {:ok, _invalid} ->
        {:error, :invalid_run_authorization}

      :error ->
        {:error, :missing_run_authorization}
    end
  end

  # Nobody is asked about the caller, so a capability that needs approval does not
  # count.
  defp authorize_caller_with_security(security, authority, resource, auth_opts) do
    with true <- function_exported?(security, :list_capabilities, 2),
         true <- function_exported?(security, :capability_authorizes?, 3),
         {:ok, effective_resource} <- effective_resource(security, resource, auth_opts),
         {:ok, capabilities} <-
           security.list_capabilities(
             authority.caller_id,
             RunAuthorization.scope_opts(authority)
           ),
         true <-
           Enum.any?(capabilities, fn capability ->
             security.capability_authorizes?(
               capability,
               effective_resource,
               [unattended: true] ++ RunAuthorization.scope_opts(authority)
             )
           end) do
      :ok
    else
      _ -> {:error, {:caller_authority_missing, authority.caller_id}}
    end
  end

  defp effective_resource(security, resource, auth_opts) do
    cond do
      function_exported?(security, :normalize_authorization_resource_uri, 2) ->
        security.normalize_authorization_resource_uri(resource, auth_opts)

      function_exported?(security, :authorization_resource_uri, 2) ->
        {:ok, security.authorization_resource_uri(resource, auth_opts)}

      true ->
        {:ok, resource}
    end
  end

  # The security kernel knows the capabilities of an agent, not the rules in its
  # trust profile. A rule that blocks a path holds for a node as it does for an
  # action, and also for the caller on whose authority the node runs.
  defp check_path_rules(token, agent_id, resource, auth_opts) do
    with true <- Keyword.has_key?(auth_opts, :file_path),
         {:ok, uri} <- Arbor.Security.normalize_authorization_resource_uri(resource, auth_opts) do
      scope = RunAuthorization.scope_opts(token.assigns.run_authorization)
      principals = [agent_id, token.assigns.run_authorization.caller_id]

      case Enum.filter(principals, &Arbor.Trust.denied?(&1, uri, scope)) do
        [] -> :ok
        [principal | _] -> refuse(principal, uri, :policy_denied)
      end
    else
      false -> :ok
      {:error, _reason} = error -> error
    end
  end

  # A frozen agent has to ask, and nobody is asked before a node runs. Only the
  # Actions facade asks, for the principal of an action node. The caller is not
  # asked about anywhere.
  defp check_freeze(token, agent_id, resource, mode) do
    caller_id = token.assigns.run_authorization.caller_id

    principals =
      if mode != :ordinary or
           (action_node_resource?(token, resource) and fixed_action_path?(token)),
         do: [caller_id] -- [agent_id],
         else: Enum.uniq([agent_id, caller_id])

    case Enum.filter(principals, &Arbor.Trust.frozen?(&1, resource)) do
      [] -> :ok
      [principal | _] -> refuse(principal, resource, :trust_frozen)
    end
  end

  defp path_auth_opts(_node, resource, _workdir)
       when resource not in ["arbor://fs/read", "arbor://fs/write"],
       do: {:ok, []}

  defp path_auth_opts(node, "arbor://fs/read", workdir) do
    case file_path(node) do
      nil ->
        {:ok, []}

      path when is_binary(path) ->
        case resolve_read_path(path, workdir) do
          {:ok, resolved} -> {:ok, [file_path: resolved]}
          {:error, reason} -> {:error, {:invalid_file_path, path, reason}}
        end

      path ->
        {:error, {:invalid_file_path, path}}
    end
  end

  # Reads must authorize the same target that the OS will open. A lexical
  # in-workdir path can otherwise pass authorization while a symlink redirects
  # the subsequent File.read outside the authorized workdir.
  defp path_auth_opts(node, "arbor://fs/write", workdir) do
    case file_path(node) do
      nil ->
        {:ok, []}

      path when is_binary(path) ->
        case SafePath.resolve_within(path, workdir) do
          {:ok, resolved} -> {:ok, [file_path: resolved]}
          {:error, reason} -> {:error, {:invalid_file_path, path, reason}}
        end

      path ->
        {:error, {:invalid_file_path, path}}
    end
  end

  defp resolve_read_path(path, workdir) do
    with {:ok, lexical_path} <- SafePath.resolve_within(path, workdir),
         # RunAuthorization binds a canonical workdir. If it now resolves to a
         # different location, it has been replaced and must not become a new
         # authorization root.
         {:ok, ^workdir} <- SafePath.resolve_real(workdir),
         {:ok, real_path} <- SafePath.resolve_real(lexical_path),
         {:ok, ^real_path} <- SafePath.resolve_within(real_path, workdir) do
      {:ok, real_path}
    end
  end

  defp file_path(node) do
    attrs = node.attrs
    type = Registry.node_type(node)

    cond do
      type in ["file.write", "write"] ->
        Map.get(attrs, "output") || Map.get(attrs, "path")

      type == "read" ->
        Map.get(attrs, "path") || Map.get(attrs, "source_key")

      type == "eval.dataset" ->
        Map.get(attrs, "dataset")

      composition_node?(node) ->
        case composition_file_binding(node) do
          {:bound, path} -> path
          {:invalid, value} -> {:invalid_composition_file_binding, value}
          :none -> nil
        end

      type == "exec" and Map.get(attrs, "target") == "action" ->
        Map.get(attrs, "param.path") || Map.get(attrs, "arg.path") ||
          Map.get(attrs, "param.file_path") || Map.get(attrs, "arg.file_path") ||
          Map.get(attrs, "param.base_path") || Map.get(attrs, "arg.base_path")

      true ->
        nil
    end
  end

  defp derived_effect_resources(node) do
    type = Registry.node_type(node)
    attrs = node.attrs

    cond do
      type == "read" and Map.get(attrs, "source", "file") != "context" ->
        ["arbor://fs/read"]

      type in ["file.write", "write"] and Map.get(attrs, "target", "file") != "accumulator" ->
        ["arbor://fs/write"]

      type in ["tool", "shell"] ->
        ["arbor://shell/exec"]

      type == "exec" ->
        [shell_or_exec_resource(node)]

      composition_node?(node) ->
        case composition_file_binding(node) do
          :none -> [@pipeline_run_uri]
          {_binding, _value} -> [@pipeline_run_uri, "arbor://fs/read"]
        end

      true ->
        []
    end
  end

  defp file_read_resource(node) do
    if Registry.node_type(node) == "read" and Map.get(node.attrs, "source") == "context" do
      @orchestrator_uri_prefix <> "read"
    else
      "arbor://fs/read"
    end
  end

  defp file_write_resource(node) do
    if Registry.node_type(node) == "write" and
         Map.get(node.attrs, "target") == "accumulator" do
      @orchestrator_uri_prefix <> "write"
    else
      "arbor://fs/write"
    end
  end

  defp shell_or_exec_resource(node) do
    if Registry.node_type(node) == "exec" and Map.get(node.attrs, "target") == "action" do
      action_resource(Map.get(node.attrs, "action"))
    else
      "arbor://shell/exec"
    end
  end

  defp action_resource(action) when is_binary(action) and action != "" do
    case ActionCatalog.tool_name_to_canonical_uri(action) do
      {:ok, resource} -> resource
      :error -> @orchestrator_uri_prefix <> "exec"
    end
  end

  defp action_resource(_action), do: @orchestrator_uri_prefix <> "exec"

  defp composition_node?(node) do
    case Registry.node_type(node) do
      type when is_binary(type) -> Registry.canonical_type(type) == "compose"
      _ -> false
    end
  end

  defp composition_file_binding(node) do
    attrs = composition_attrs(node)

    node
    |> composition_file_keys()
    |> Enum.find_value(:none, fn key ->
      if Map.has_key?(attrs, key) do
        case Map.get(attrs, key) do
          value when is_binary(value) ->
            if String.valid?(value) and String.trim(value) != "" do
              {:bound, value}
            else
              {:invalid, value}
            end

          value ->
            {:invalid, value}
        end
      else
        false
      end
    end)
  end

  defp composition_file_keys(node) do
    type = Registry.node_type(node)
    attrs = composition_attrs(node)

    mode =
      case type do
        "pipeline.run" -> "pipeline"
        "graph.compose" -> "compose"
        "graph.invoke" -> "invoke"
        _ -> Map.get(attrs, "mode", "invoke")
      end

    case mode do
      "pipeline" -> ["source_file", "file", "graph_file"]
      _ -> ["graph_file", "file", "source_file"]
    end
  end

  defp composition_attrs(node) do
    case Aliases.resolve(Registry.node_type(node)) do
      {_canonical, injected_attrs} -> Map.merge(injected_attrs, node.attrs)
      :passthrough -> node.attrs
    end
  end

  defp format_authorization_error(resource, {:caller_authority_missing, caller_id}) do
    "Caller authority check failed: #{resource} for #{caller_id}"
  end

  defp format_authorization_error(resource, reason) do
    "Capability check failed: #{resource} (#{inspect(reason)})"
  end

  defp halt(token, message) do
    Token.halt(token, message, %Outcome{status: :fail, failure_reason: message})
  end
end
