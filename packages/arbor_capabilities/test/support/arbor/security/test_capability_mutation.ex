defmodule Arbor.Security.TestCapabilityMutation do
  @moduledoc """
  Test-only helper for capability lookup, writes, revocation, signed delegation, and role assignment.

  This module compiles only in the Capabilities package's test build.
  """

  alias Arbor.Contracts.Security.Capability
  alias Arbor.Security
  alias Arbor.Security.Capability.Signer
  alias Arbor.Security.CapabilityStore
  alias Arbor.Security.Events
  alias Arbor.Security.Role
  alias Arbor.Security.SystemAuthority

  @doc "Read a capability directly from the test store."
  @spec get_capability(String.t()) :: {:ok, Capability.t()} | {:error, term()}
  def get_capability(capability_id), do: CapabilityStore.get(capability_id)

  @doc "Write a capability directly to the test store."
  @spec put_capability(Capability.t()) :: {:ok, :stored} | {:error, term()}
  def put_capability(%Capability{} = capability), do: CapabilityStore.put_fixture(capability)

  @doc "Revoke every capability bound to a test session."
  def revoke_by_session(session_id), do: CapabilityStore.revoke_by_session_fixture(session_id)

  @doc "Revoke every capability bound to a test task."
  def revoke_by_task(task_id), do: CapabilityStore.revoke_by_task_fixture(task_id)

  @doc "Revoke every test capability owned by a principal."
  def revoke_all(principal_id), do: CapabilityStore.revoke_all_fixture(principal_id)

  @doc "Revoke a test capability through the acknowledged store path."
  def acknowledged_revoke(capability_id) do
    result = CapabilityStore.acknowledged_revoke_fixture(capability_id)
    emit_acknowledged_revoke_audit(result)
    result
  end

  def acknowledged_revoke(capability_id, fence) do
    result = CapabilityStore.acknowledged_revoke_fixture(capability_id, fence)
    emit_acknowledged_revoke_audit(result)
    result
  end

  @doc "Assign a configured role through test-only capability grants."
  def assign_role(principal_id, role_name, opts \\ []) do
    with {:ok, resources} <- Role.get(role_name) do
      resources
      |> Enum.reduce_while({:ok, []}, fn resource, {:ok, caps} ->
        case Security.grant_fixture(
               principal: principal_id,
               resource: resource,
               delegation_depth: Keyword.get(opts, :delegation_depth, 3)
             ) do
          {:ok, cap} -> {:cont, {:ok, [cap | caps]}}
          {:error, reason} -> {:halt, {:error, reason}}
        end
      end)
      |> case do
        {:ok, caps} -> {:ok, Enum.reverse(caps)}
        error -> error
      end
    end
  end

  def delegate(capability_id, new_principal_id, opts \\ []) do
    with {:ok, parent_cap} <- CapabilityStore.get(capability_id),
         private_key when is_binary(private_key) <- Keyword.get(opts, :delegator_private_key),
         {:ok, child} <-
           Capability.delegate(parent_cap, new_principal_id,
             constraints: Keyword.get(opts, :constraints, %{}),
             expires_at: Keyword.get(opts, :expires_at),
             delegation_depth:
               Keyword.get(opts, :delegation_depth, max(parent_cap.delegation_depth - 1, 0)),
             max_uses: Keyword.get(opts, :max_uses),
             session_id: Keyword.get(opts, :session_id),
             task_id: Keyword.get(opts, :task_id),
             principal_scope: Keyword.get(opts, :principal_scope),
             metadata: Keyword.get(opts, :metadata, %{})
           ),
         record <- Signer.sign_delegation(parent_cap, child, private_key),
         child = %{child | delegation_chain: parent_cap.delegation_chain ++ [record]},
         {:ok, signed_cap} <- SystemAuthority.sign_capability_for_test(child),
         {:ok, :stored} <- CapabilityStore.put_fixture(signed_cap) do
      {:ok, signed_cap}
    else
      _ -> {:error, :capability_mutation_unauthorized}
    end
  end

  defp emit_acknowledged_revoke_audit({:ok, :applied, capability_id}) do
    Events.record_capability_revoked(capability_id)
    :ok
  rescue
    _ -> :ok
  catch
    _, _ -> :ok
  end

  defp emit_acknowledged_revoke_audit(_result), do: :ok
end
