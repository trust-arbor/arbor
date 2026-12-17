defmodule Arbor.Security.TestIdentityMutation do
  @moduledoc """
  Test-only identity status mutations with their audit events.

  This module compiles only in the Capabilities package's test build.
  """

  alias Arbor.Security.Events
  alias Arbor.Security.Identity.Registry

  @doc "Suspend a test identity and record its status event."
  def suspend(agent_id, reason \\ nil) do
    case Registry.suspend_fixture(agent_id, normalize_fixture_reason(reason)) do
      :ok ->
        Events.record_identity_suspended(agent_id, normalize_fixture_reason(reason))
        :ok

      other ->
        other
    end
  end

  @doc "Resume a test identity and record its status event."
  def resume(agent_id) do
    case Registry.resume_fixture(agent_id) do
      :ok ->
        Events.record_identity_resumed(agent_id)
        :ok

      other ->
        other
    end
  end

  @doc "Revoke a test identity and record its status event."
  def revoke(agent_id, reason \\ nil) do
    normalized = normalize_fixture_reason(reason)

    case Registry.revoke_identity_fixture(agent_id, normalized) do
      {:ok, cascade_count} ->
        Events.record_identity_revoked(agent_id, normalized, cascade_count)
        :ok

      other ->
        other
    end
  end

  defp normalize_fixture_reason(nil), do: nil
  defp normalize_fixture_reason(reason) when is_binary(reason), do: reason
  defp normalize_fixture_reason(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp normalize_fixture_reason(reason), do: inspect(reason)
end
