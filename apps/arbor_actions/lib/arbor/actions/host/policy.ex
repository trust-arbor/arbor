defmodule Arbor.Actions.Host.Policy do
  @moduledoc false
  @behaviour Arbor.Contracts.ActionRuntime.Policy
  defdelegate effective_mode(agent_id, resource, opts), to: Arbor.Trust.Policy

  def default_taint_policy,
    do: Application.get_env(:arbor_actions, :default_taint_policy, :permissive)

  def gate_on_premises_egress,
    do: Application.get_env(:arbor_capabilities, :gate_on_premises_egress, false)

  def egress_gate_enforcing,
    do: Application.get_env(:arbor_capabilities, :egress_gate_enforcing, false)
end
