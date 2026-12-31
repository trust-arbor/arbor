defmodule Arbor.Actions.Host.Reconciliation do
  @moduledoc "Product Reconciliation operations owned by the Actions host."

  alias Arbor.Actions.Coding.WorkspaceLeaseRegistry
  alias Arbor.Actions.Config
  alias Arbor.Contracts.Coding.AppleContainerUnitIdentity
  alias Arbor.Contracts.Coding.PendingApprovalResourceId
  alias Arbor.Contracts.Coding.ReconciliationDecision
  alias Arbor.Contracts.Security.AuthContext
  alias Arbor.Contracts.Security.SignedRequest

  @max_reconciliation_principal_bytes 256
  @validation_resource_id_re ~r/\Avalidation_[0-9a-f]{32}\z/
  @live_workspace_id_re ~r/\Aws_[0-9a-f]{32}\z/
  @acp_worker_id_re ~r/\Aacp_worker_[0-9a-f]{32}\z/
  @reconciliation_apply_uri_base "arbor://coding/reconciliation/apply/"

  @doc """
  Apply one source-owned coding reconciliation decision.

  Authority is an independently verified `%AuthContext{}` plus an exact
  capability for the resource-typed apply URI:

  * `arbor://coding/reconciliation/apply/validation_resource/<resource_id>`
  * `arbor://coding/reconciliation/apply/live_workspace_lease/<workspace_id>`
  * `arbor://coding/reconciliation/apply/retained_workspace_record/<workspace_id>`
  * `arbor://coding/reconciliation/apply/acp_managed_session/<worker_session_id>`
  * `arbor://coding/reconciliation/apply/pending_approval/<resource_id>`
  * `arbor://coding/reconciliation/apply/apple_container_unit/<resource_id>`

  Reconciliation decision evidence is never bearer authority. This slice
  supports only:

  * `validation_resource` + `settle` + `terminal_active_resource`
  * `live_workspace_lease` + `settle` + `terminal_active_resource`
  * `retained_workspace_record` + `settle` + `retained_expired`
  * `acp_managed_session` + `settle` + `terminal_active_resource`
  * `pending_approval` + `settle` + `terminal_active_resource`
  * `apple_container_unit` + `settle` + `terminal_active_resource`
  """
  @spec apply_coding_reconciliation_decision(AuthContext.t(), map() | keyword() | term()) ::
          {:ok, map()} | {:error, term()}
  def apply_coding_reconciliation_decision(caller_auth, decision)

  def apply_coding_reconciliation_decision(caller_auth, decision) do
    with {:ok, principal_id, signed_request} <- admit_reconciliation_caller_auth(caller_auth),
         {:ok, decision_map} <- normalize_reconciliation_decision(decision),
         :ok <- require_supported_reconciliation_decision(decision_map),
         :ok <- require_consistent_reconciliation_identity(decision_map),
         :ok <- require_canonical_reconciliation_resource_id(decision_map),
         {:ok, uri} <- reconciliation_apply_uri(decision_map),
         :ok <- authorize_reconciliation_apply(principal_id, uri, signed_request) do
      settle_fields = %{
        "resource_id" => decision_map["resource_id"],
        "expected_identity" => decision_map["expected_identity"]
      }

      server_opts = [server: Config.workspace_lease_registry_server()]

      case decision_map["resource_type"] do
        "validation_resource" ->
          WorkspaceLeaseRegistry.compare_and_settle_validation_resource(
            settle_fields,
            server_opts
          )

        "live_workspace_lease" ->
          WorkspaceLeaseRegistry.compare_and_settle_live_workspace_lease(
            settle_fields,
            server_opts
          )

        "retained_workspace_record" ->
          WorkspaceLeaseRegistry.compare_and_settle_retained_workspace_record(
            settle_fields,
            server_opts
          )

        "acp_managed_session" ->
          apply_acp_managed_session_settlement(settle_fields)

        "pending_approval" ->
          apply_pending_approval_settlement(settle_fields)

        "apple_container_unit" ->
          apply_apple_container_unit_settlement(settle_fields)
      end
    end
  rescue
    _ -> {:error, :reconciliation_apply_failed}
  catch
    _, _ -> {:error, :reconciliation_apply_failed}
  end

  defp apply_acp_managed_session_settlement(settle_fields) when is_map(settle_fields) do
    ai = Config.ai_module()

    if is_atom(ai) and Code.ensure_loaded?(ai) and
         function_exported?(ai, :acp_managed_compare_and_settle_session, 1) do
      ai.acp_managed_compare_and_settle_session(settle_fields)
    else
      {:error, :reconciliation_ai_unavailable}
    end
  end

  defp apply_pending_approval_settlement(settle_fields) when is_map(settle_fields) do
    expected = Map.get(settle_fields, "expected_identity")
    source = is_map(expected) && Map.get(expected, "source")

    case source do
      "consensus" ->
        consensus = Config.consensus_module()

        if is_atom(consensus) and Code.ensure_loaded?(consensus) and
             function_exported?(consensus, :compare_and_settle_pending_approval, 1) do
          consensus.compare_and_settle_pending_approval(settle_fields)
        else
          {:error, :reconciliation_consensus_unavailable}
        end

      "interaction" ->
        comms = Config.comms_module()

        if is_atom(comms) and Code.ensure_loaded?(comms) and
             function_exported?(comms, :compare_and_settle_pending_approval, 1) do
          comms.compare_and_settle_pending_approval(settle_fields)
        else
          {:error, :reconciliation_comms_unavailable}
        end

      _ ->
        {:error, :invalid_reconciliation_settle_fields}
    end
  end

  defp apply_apple_container_unit_settlement(settle_fields) when is_map(settle_fields) do
    shell = Config.coding_reconciliation_shell_module()

    if is_atom(shell) and Code.ensure_loaded?(shell) and
         function_exported?(shell, :compare_and_settle_apple_container_unit, 1) do
      shell.compare_and_settle_apple_container_unit(settle_fields)
    else
      {:error, :reconciliation_shell_unavailable}
    end
  end

  defp admit_reconciliation_caller_auth(%AuthContext{
         identity_verified: true,
         principal_id: principal_id,
         signed_request: %SignedRequest{agent_id: principal_id} = signed_request
       })
       when is_binary(principal_id) do
    if valid_reconciliation_principal_id?(principal_id) do
      {:ok, principal_id, signed_request}
    else
      {:error, :invalid_reconciliation_caller_auth}
    end
  end

  defp admit_reconciliation_caller_auth(_caller_auth),
    do: {:error, :invalid_reconciliation_caller_auth}

  defp valid_reconciliation_principal_id?(value)
       when is_binary(value) and byte_size(value) > 0 and
              byte_size(value) <= @max_reconciliation_principal_bytes do
    String.valid?(value) and String.trim(value) != "" and not String.contains?(value, <<0>>)
  end

  defp valid_reconciliation_principal_id?(_value), do: false

  defp normalize_reconciliation_decision(%ReconciliationDecision{} = decision) do
    normalize_reconciliation_decision(ReconciliationDecision.to_map(decision))
  end

  defp normalize_reconciliation_decision(attrs) when is_map(attrs) or is_list(attrs) do
    case ReconciliationDecision.new(attrs) do
      {:ok, decision} -> {:ok, ReconciliationDecision.to_map(decision)}
      {:error, reason} -> {:error, reason}
    end
  end

  defp normalize_reconciliation_decision(_attrs),
    do: {:error, {:invalid_reconciliation_decision, :malformed}}

  defp require_supported_reconciliation_decision(%{
         "resource_type" => "validation_resource",
         "decision" => "settle",
         "reason" => "terminal_active_resource"
       }),
       do: :ok

  defp require_supported_reconciliation_decision(%{
         "resource_type" => "apple_container_unit",
         "decision" => "settle",
         "reason" => "terminal_active_resource"
       }),
       do: :ok

  defp require_supported_reconciliation_decision(%{
         "resource_type" => "live_workspace_lease",
         "decision" => "settle",
         "reason" => "terminal_active_resource"
       }),
       do: :ok

  defp require_supported_reconciliation_decision(%{
         "resource_type" => "retained_workspace_record",
         "decision" => "settle",
         "reason" => "retained_expired"
       }),
       do: :ok

  defp require_supported_reconciliation_decision(%{
         "resource_type" => "acp_managed_session",
         "decision" => "settle",
         "reason" => "terminal_active_resource"
       }),
       do: :ok

  defp require_supported_reconciliation_decision(%{
         "resource_type" => "pending_approval",
         "decision" => "settle",
         "reason" => "terminal_active_resource"
       }),
       do: :ok

  defp require_supported_reconciliation_decision(decision_map) when is_map(decision_map) do
    {:error,
     {:unsupported_reconciliation_apply,
      %{
        "resource_type" => Map.get(decision_map, "resource_type"),
        "decision" => Map.get(decision_map, "decision"),
        "reason" => Map.get(decision_map, "reason")
      }}}
  end

  defp require_consistent_reconciliation_identity(%{
         "resource_type" => resource_type,
         "resource_id" => resource_id,
         "task_id" => task_id,
         "principal_id" => principal_id,
         "expected_identity" => expected
       })
       when is_map(expected) do
    if Map.get(expected, "resource_type") == resource_type and
         Map.get(expected, "resource_id") == resource_id and
         Map.get(expected, "task_id") == task_id and
         Map.get(expected, "principal_id") == principal_id do
      :ok
    else
      {:error, :inconsistent_reconciliation_decision_identity}
    end
  end

  defp require_consistent_reconciliation_identity(_decision),
    do: {:error, :inconsistent_reconciliation_decision_identity}

  defp require_canonical_reconciliation_resource_id(%{
         "resource_type" => "validation_resource",
         "resource_id" => resource_id
       }),
       do: require_canonical_validation_resource_id(resource_id)

  defp require_canonical_reconciliation_resource_id(%{
         "resource_type" => "live_workspace_lease",
         "resource_id" => resource_id
       }),
       do: require_canonical_live_workspace_id(resource_id)

  defp require_canonical_reconciliation_resource_id(%{
         "resource_type" => "retained_workspace_record",
         "resource_id" => resource_id
       }),
       do: require_canonical_live_workspace_id(resource_id)

  defp require_canonical_reconciliation_resource_id(%{
         "resource_type" => "acp_managed_session",
         "resource_id" => resource_id
       }),
       do: require_canonical_acp_worker_id(resource_id)

  defp require_canonical_reconciliation_resource_id(%{
         "resource_type" => "pending_approval",
         "resource_id" => resource_id
       }),
       do: require_canonical_pending_approval_resource_id(resource_id)

  defp require_canonical_reconciliation_resource_id(%{
         "resource_type" => "apple_container_unit",
         "resource_id" => resource_id,
         "expected_identity" => expected_identity
       }) do
    case AppleContainerUnitIdentity.normalize_settle_fields(%{
           "resource_id" => resource_id,
           "expected_identity" => expected_identity
         }) do
      {:ok, ^resource_id, _identity} -> :ok
      _ -> {:error, :invalid_apple_container_unit_resource_id}
    end
  end

  defp require_canonical_reconciliation_resource_id(_decision),
    do: {:error, :invalid_reconciliation_resource_id}

  defp require_canonical_validation_resource_id(resource_id)
       when is_binary(resource_id) do
    if Regex.match?(@validation_resource_id_re, resource_id) and
         not String.contains?(resource_id, "/") do
      :ok
    else
      {:error, :invalid_validation_resource_id}
    end
  end

  defp require_canonical_validation_resource_id(_resource_id),
    do: {:error, :invalid_validation_resource_id}

  defp require_canonical_live_workspace_id(workspace_id) when is_binary(workspace_id) do
    if Regex.match?(@live_workspace_id_re, workspace_id) and
         not String.contains?(workspace_id, "/") do
      :ok
    else
      {:error, :invalid_live_workspace_id}
    end
  end

  defp require_canonical_live_workspace_id(_workspace_id),
    do: {:error, :invalid_live_workspace_id}

  defp require_canonical_acp_worker_id(resource_id) when is_binary(resource_id) do
    if Regex.match?(@acp_worker_id_re, resource_id) and
         not String.contains?(resource_id, "/") do
      :ok
    else
      {:error, :invalid_acp_managed_session_id}
    end
  end

  defp require_canonical_acp_worker_id(_resource_id),
    do: {:error, :invalid_acp_managed_session_id}

  defp require_canonical_pending_approval_resource_id(resource_id)
       when is_binary(resource_id) do
    if PendingApprovalResourceId.valid?(resource_id) and
         not String.contains?(resource_id, "/") do
      :ok
    else
      {:error, :invalid_pending_approval_resource_id}
    end
  end

  defp require_canonical_pending_approval_resource_id(_resource_id),
    do: {:error, :invalid_pending_approval_resource_id}

  defp reconciliation_apply_uri(%{
         "resource_type" => "validation_resource",
         "resource_id" => resource_id
       })
       when is_binary(resource_id) do
    {:ok, @reconciliation_apply_uri_base <> "validation_resource/" <> resource_id}
  end

  defp reconciliation_apply_uri(%{
         "resource_type" => "live_workspace_lease",
         "resource_id" => resource_id
       })
       when is_binary(resource_id) do
    {:ok, @reconciliation_apply_uri_base <> "live_workspace_lease/" <> resource_id}
  end

  defp reconciliation_apply_uri(%{
         "resource_type" => "retained_workspace_record",
         "resource_id" => resource_id
       })
       when is_binary(resource_id) do
    {:ok, @reconciliation_apply_uri_base <> "retained_workspace_record/" <> resource_id}
  end

  defp reconciliation_apply_uri(%{
         "resource_type" => "acp_managed_session",
         "resource_id" => resource_id
       })
       when is_binary(resource_id) do
    {:ok, @reconciliation_apply_uri_base <> "acp_managed_session/" <> resource_id}
  end

  defp reconciliation_apply_uri(%{
         "resource_type" => "pending_approval",
         "resource_id" => resource_id
       })
       when is_binary(resource_id) do
    {:ok, @reconciliation_apply_uri_base <> "pending_approval/" <> resource_id}
  end

  defp reconciliation_apply_uri(%{
         "resource_type" => "apple_container_unit",
         "resource_id" => resource_id
       })
       when is_binary(resource_id) do
    {:ok, @reconciliation_apply_uri_base <> "apple_container_unit/" <> resource_id}
  end

  defp reconciliation_apply_uri(_decision), do: {:error, :unsupported_reconciliation_apply}

  defp authorize_reconciliation_apply(principal_id, uri, signed_request) do
    security = Config.security_module()

    if is_atom(security) and Code.ensure_loaded?(security) and
         function_exported?(security, :authorize, 4) do
      result =
        try do
          security.authorize(principal_id, uri, :execute,
            verify_identity: false,
            signed_request: signed_request
          )
        rescue
          error -> {:unexpected_authz_result, error}
        catch
          kind, reason -> {:unexpected_authz_result, {kind, reason}}
        end

      case result do
        {:ok, :authorized} ->
          :ok

        {:ok, :pending_approval, proposal_id} ->
          {:error, {:unauthorized, {:pending_approval, proposal_id}}}

        {:error, reason} ->
          {:error, {:unauthorized, reason}}

        {:unexpected_authz_result, detail} ->
          {:error, {:unauthorized, {:unexpected_authz_result, detail}}}

        other ->
          {:error, {:unauthorized, {:unexpected_authz_result, other}}}
      end
    else
      {:error, :reconciliation_security_unavailable}
    end
  end
end
