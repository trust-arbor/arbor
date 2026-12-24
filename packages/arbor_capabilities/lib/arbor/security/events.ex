defmodule Arbor.Security.Events do
  @moduledoc """
  Permanent event logging for security operations.

  Persists through a host-injected `Arbor.Security.Contracts.EventLogAdapter`
  AND emits telemetry. The `arbor_signals` application may bridge selected
  telemetry events onto the signal bus for real-time notification.

  Adapter failures are best-effort: `record_*` still returns `:ok` and
  telemetry still emits when the log is unavailable.

  ## Event Types

  | Event Type | Purpose |
  |------------|---------|
  | `:authorization_granted` | Agent was authorized for a resource |
  | `:authorization_denied` | Agent was denied access to a resource |
  | `:authorization_pending` | Authorization escalated to consensus |
  | `:approval_answered` | Human/operator answered an approval request |
  | `:orchestration_task_dispatched` | Human/operator dispatched an async agent task |
  | `:capability_granted` | Capability token granted to agent |
  | `:capability_revoked` | Capability token revoked |
  | `:local_genesis_completed` | First-run local genesis granted the install's first admin |
  | `:identity_registered` | Agent identity registered in registry |
  | `:identity_verification_succeeded` | Agent identity verification passed |
  | `:identity_verification_failed` | Agent identity verification failed |

  ## Examples

      # Query security event history
      {:ok, events} = Arbor.Security.Audit.get_history(limit: 50)

      # Get denied authorization events
      {:ok, denied} = Arbor.Security.Audit.get_by_type(:authorization_denied)
  """

  @stream_id "security:events"
  @max_note_bytes 2_048
  @max_task_preview_bytes 4_096
  @max_metadata_bytes 16_384

  # ============================================================================
  # Authorization Events
  # ============================================================================

  @doc "Record a successful authorization."
  @spec record_authorization_granted(String.t(), String.t(), keyword()) :: :ok | {:error, term()}
  def record_authorization_granted(principal_id, resource_uri, opts \\ []) do
    dual_emit(:authorization_granted, %{
      principal_id: principal_id,
      resource_uri: resource_uri,
      trace_id: Keyword.get(opts, :trace_id)
    })
  end

  @doc "Record authorization escalated to consensus."
  @spec record_authorization_pending(String.t(), String.t(), String.t(), keyword()) ::
          :ok | {:error, term()}
  def record_authorization_pending(principal_id, resource_uri, proposal_id, opts \\ []) do
    dual_emit(:authorization_pending, %{
      principal_id: principal_id,
      resource_uri: resource_uri,
      proposal_id: proposal_id,
      trace_id: Keyword.get(opts, :trace_id)
    })
  end

  @doc "Record a denied authorization."
  @spec record_authorization_denied(String.t(), String.t(), term(), keyword()) ::
          :ok | {:error, term()}
  def record_authorization_denied(principal_id, resource_uri, reason, opts \\ []) do
    dual_emit(:authorization_denied, %{
      principal_id: principal_id,
      resource_uri: resource_uri,
      reason: if(is_binary(reason), do: reason, else: inspect(reason)),
      trace_id: Keyword.get(opts, :trace_id)
    })
  end

  @doc "Record a human/operator answer to a pending approval request."
  @spec record_approval_answered(String.t(), String.t(), atom(), atom(), keyword()) ::
          :ok | {:error, term()}
  def record_approval_answered(actor_id, approval_id, source, decision, opts \\ []) do
    dual_emit(:approval_answered, %{
      actor_id: actor_id,
      approval_id: approval_id,
      source: source,
      decision: decision,
      resource_uri: Keyword.get(opts, :resource_uri),
      agent_id: Keyword.get(opts, :agent_id),
      principal_id: Keyword.get(opts, :principal_id),
      note: bounded_text(Keyword.get(opts, :note), @max_note_bytes),
      trace_id: Keyword.get(opts, :trace_id)
    })
  end

  @doc "Record an async orchestration task dispatch."
  @spec record_orchestration_task_dispatched(String.t(), String.t(), String.t(), keyword()) ::
          :ok | {:error, term()}
  def record_orchestration_task_dispatched(actor_id, task_id, agent_id, opts \\ []) do
    dual_emit(:orchestration_task_dispatched, %{
      actor_id: actor_id,
      task_id: task_id,
      agent_id: agent_id,
      task_preview: bounded_text(Keyword.get(opts, :task_preview), @max_task_preview_bytes),
      metadata: bounded_metadata(Keyword.get(opts, :metadata)),
      trace_id: Keyword.get(opts, :trace_id)
    })
  end

  # ============================================================================
  # Capability Events
  # ============================================================================

  @doc "Record a capability being granted."
  @spec record_capability_granted(map()) :: :ok | {:error, term()}
  def record_capability_granted(cap) do
    dual_emit(:capability_granted, %{
      capability_id: cap.id,
      principal_id: cap.principal_id,
      resource_uri: cap.resource_uri
    })
  end

  @doc "Record the first-run local genesis grant (the install's first admin)."
  @spec record_local_genesis_completed(map()) :: :ok | {:error, term()}
  def record_local_genesis_completed(cap) do
    dual_emit(:local_genesis_completed, %{
      capability_id: cap.id,
      principal_id: cap.principal_id,
      resource_uri: cap.resource_uri,
      genesis: true
    })
  end

  @doc "Record a capability being revoked."
  @spec record_capability_revoked(String.t()) :: :ok | {:error, term()}
  def record_capability_revoked(capability_id) do
    dual_emit(:capability_revoked, %{
      capability_id: capability_id
    })
  end

  # ============================================================================
  # Invocation Receipt Events
  # ============================================================================

  @doc "Record a signed invocation receipt."
  @spec record_invocation_receipt(map()) :: :ok | {:error, term()}
  def record_invocation_receipt(receipt) do
    dual_emit(:invocation_receipt, %{
      receipt_id: receipt.id,
      capability_id: receipt.capability_id,
      principal_id: receipt.principal_id,
      resource_uri: receipt.resource_uri,
      result: receipt.result,
      delegation_chain_length: length(receipt.delegation_chain),
      session_id: receipt.session_id,
      task_id: receipt.task_id
    })
  end

  # ============================================================================
  # Identity Events
  # ============================================================================

  @doc "Record an agent identity being registered."
  @spec record_identity_registered(String.t()) :: :ok | {:error, term()}
  def record_identity_registered(agent_id) do
    dual_emit(:identity_registered, %{
      agent_id: agent_id
    })
  end

  @doc "Record a successful identity verification."
  @spec record_identity_verification_succeeded(String.t(), keyword()) :: :ok | {:error, term()}
  def record_identity_verification_succeeded(agent_id, opts \\ []) do
    dual_emit(:identity_verification_succeeded, %{
      agent_id: agent_id,
      trace_id: Keyword.get(opts, :trace_id),
      signature_hash: sensitive_hash(Keyword.get(opts, :signature)),
      payload_hash: Keyword.get(opts, :payload_hash),
      nonce_hash: sensitive_hash(Keyword.get(opts, :nonce)),
      signed_at: Keyword.get(opts, :signed_at)
    })
  end

  @doc "Record a failed identity verification."
  @spec record_identity_verification_failed(String.t(), term(), keyword()) ::
          :ok | {:error, term()}
  def record_identity_verification_failed(agent_id, reason, opts \\ []) do
    dual_emit(:identity_verification_failed, %{
      agent_id: agent_id,
      reason: inspect(reason),
      trace_id: Keyword.get(opts, :trace_id),
      nonce_hash: sensitive_hash(Keyword.get(opts, :nonce)),
      signed_at: Keyword.get(opts, :signed_at)
    })
  end

  # ============================================================================
  # Identity Lifecycle Events
  # ============================================================================

  @doc "Record an identity suspension."
  @spec record_identity_suspended(String.t(), String.t() | nil) :: :ok | {:error, term()}
  def record_identity_suspended(agent_id, reason) do
    dual_emit(:identity_suspended, %{
      agent_id: agent_id,
      reason: reason
    })
  end

  @doc "Record an identity resumption."
  @spec record_identity_resumed(String.t()) :: :ok | {:error, term()}
  def record_identity_resumed(agent_id) do
    dual_emit(:identity_resumed, %{
      agent_id: agent_id
    })
  end

  @doc "Record an identity revocation."
  @spec record_identity_revoked(String.t(), String.t() | nil, non_neg_integer()) ::
          :ok | {:error, term()}
  def record_identity_revoked(agent_id, reason, cascade_count) do
    dual_emit(:identity_revoked, %{
      agent_id: agent_id,
      reason: reason,
      cascade_count: cascade_count
    })
  end

  # ============================================================================
  # Reflex Events
  # ============================================================================

  @doc "Record a reflex being triggered (blocked or warned)."
  @spec record_reflex_triggered(String.t(), map(), String.t(), atom(), atom()) ::
          :ok | {:error, term()}
  def record_reflex_triggered(agent_id, reflex, resource, action, response) do
    dual_emit(:reflex_triggered, %{
      agent_id: agent_id,
      reflex_id: reflex.id,
      reflex_name: reflex.name,
      resource: resource,
      action: action,
      response: response
    })
  end

  @doc "Record a reflex warning (action allowed but logged)."
  @spec record_reflex_warning(String.t(), String.t(), String.t()) :: :ok | {:error, term()}
  def record_reflex_warning(agent_id, reflex_id, message) do
    dual_emit(:reflex_warning, %{
      agent_id: agent_id,
      reflex_id: reflex_id,
      message: message
    })
  end

  # ============================================================================
  # Delegation Events
  # ============================================================================

  @doc "Record a capability delegation."
  @spec record_delegation_created(String.t(), String.t(), String.t()) :: :ok | {:error, term()}
  def record_delegation_created(delegator_id, recipient_id, capability_id) do
    dual_emit(:delegation_created, %{
      delegator_id: delegator_id,
      recipient_id: recipient_id,
      capability_id: capability_id
    })
  end

  @doc "Record a cascade revocation of capabilities."
  @spec record_cascade_revocation(String.t(), non_neg_integer()) :: :ok | {:error, term()}
  def record_cascade_revocation(root_capability_id, count_revoked) do
    dual_emit(:cascade_revocation, %{
      root_capability_id: root_capability_id,
      count_revoked: count_revoked
    })
  end

  # ============================================================================
  # Query Helpers
  # ============================================================================

  @doc """
  Get security event history.

  ## Options

  - `:limit` - How many of the newest events to return, 100 unless given
  - `:type` and `:principal_id` - Only events of this type, or about this agent or person
  - `:from` and `:to` - Only events between these two `DateTime`s
  - `:direction` - `:forward` (oldest first) or `:backward` (newest first)
  """
  @spec get_history(keyword()) :: {:ok, list()} | {:error, term()}
  def get_history(opts \\ []) do
    case event_log_adapter() do
      {:ok, adapter} -> adapter.read_security_events(opts)
      :error -> {:error, :event_log_unavailable}
    end
  end

  @doc """
  Get events of a specific type.

  ## Examples

      {:ok, denied} = Arbor.Security.Audit.get_by_type(:authorization_denied)
  """
  @spec get_by_type(atom(), keyword()) :: {:ok, list()} | {:error, term()}
  def get_by_type(event_type, opts \\ []) do
    type_string = to_string(event_type)

    case get_history(Keyword.put(opts, :type, event_type)) do
      {:ok, events} ->
        filtered =
          Enum.filter(events, fn event ->
            to_string(Map.get(event, :type)) == type_string
          end)

        {:ok, filtered}

      error ->
        error
    end
  end

  @doc """
  Get events for a specific principal (agent).
  """
  @spec get_for_principal(String.t(), keyword()) :: {:ok, list()} | {:error, term()}
  def get_for_principal(principal_id, opts \\ []) do
    case get_history(Keyword.put(opts, :principal_id, principal_id)) do
      {:ok, events} ->
        filtered =
          Enum.filter(events, fn event ->
            data = Map.get(event, :data, %{})

            event_data_value(data, "principal_id") == principal_id or
              event_data_value(data, "agent_id") == principal_id
          end)

        {:ok, filtered}

      error ->
        error
    end
  end

  @doc """
  Get the most recent security events.
  """
  @spec get_recent(non_neg_integer()) :: {:ok, list()} | {:error, term()}
  def get_recent(limit \\ 20) do
    case get_history(direction: :backward, limit: limit) do
      {:ok, events} -> {:ok, Enum.reverse(events)}
      error -> error
    end
  end

  # ============================================================================
  # Private Helpers
  # ============================================================================

  # Security operations must not fail because the audit log is unavailable.
  defp dual_emit(event_type, data) do
    persist_event(event_type, data)

    Arbor.Security.Telemetry.emit(event_type, data,
      signal_data: Map.put(data, :permanent, true),
      stream_id: @stream_id
    )

    :ok
  end

  defp persist_event(event_type, data) do
    case event_log_adapter() do
      {:ok, adapter} -> adapter.persist_security_event(event_type, data)
      :error -> :ok
    end
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  defp event_log_adapter do
    adapter = Arbor.Security.Config.event_log_adapter()

    if is_atom(adapter) and not is_nil(adapter) and Code.ensure_loaded?(adapter) and
         function_exported?(adapter, :persist_security_event, 2) and
         function_exported?(adapter, :read_security_events, 1) do
      {:ok, adapter}
    else
      :error
    end
  end

  defp bounded_text(nil, _maximum), do: nil

  defp bounded_text(value, maximum) when is_binary(value) do
    cond do
      not String.valid?(value) -> nil
      byte_size(value) <= maximum -> value
      true -> valid_binary_prefix(value, maximum)
    end
  end

  defp bounded_text(_value, _maximum), do: nil

  defp valid_binary_prefix(value, maximum) do
    prefix = binary_part(value, 0, maximum)

    if String.valid?(prefix),
      do: prefix,
      else: valid_binary_prefix(value, maximum - 1)
  end

  defp bounded_metadata(nil), do: nil

  defp bounded_metadata(metadata) when is_map(metadata) or is_list(metadata) do
    case Jason.encode(metadata) do
      {:ok, encoded} when byte_size(encoded) <= @max_metadata_bytes ->
        metadata

      {:ok, encoded} ->
        %{truncated: true, sha256: digest(encoded)}

      {:error, _reason} ->
        %{truncated: true, invalid: true}
    end
  end

  defp bounded_metadata(_metadata), do: %{truncated: true, invalid: true}

  defp sensitive_hash(nil), do: nil
  defp sensitive_hash(value) when is_binary(value), do: digest(value)
  defp sensitive_hash(_value), do: nil

  defp digest(value) do
    :crypto.hash(:sha256, value)
    |> Base.encode16(case: :lower)
  end

  # EventLog data is canonical JSON and therefore uses string keys. Keep the
  # atom fallback for callers that inject legacy in-memory event fixtures.
  defp event_data_value(data, "principal_id"),
    do: Map.get(data, "principal_id") || Map.get(data, :principal_id)

  defp event_data_value(data, "agent_id"),
    do: Map.get(data, "agent_id") || Map.get(data, :agent_id)
end
