defmodule Arbor.Security.InvocationProvenance do
  @moduledoc """
  Process-owned provenance for trusted invocations and their effects.

  Run the invocation and admit its effects in the caller's process. The
  configured audit sink owns durable evidence; callers cannot supply an
  invocation ID. `current_id/0` is for correlation, not authorization.
  """

  alias Arbor.Security.InvocationAudit

  @doc "Run a trusted adapter invocation with durable attempt, decision, and outcome evidence."
  @spec run(map(), (-> term())) :: term()
  def run(attributes, fun), do: InvocationAudit.run(attributes, fun)

  @doc "Return the current process-owned invocation ID, or nil outside an admitted invocation."
  @spec current_id() :: String.t() | nil
  def current_id, do: InvocationAudit.current_id()

  @doc "Durably admit an effect in the current trusted invocation before starting it."
  @spec admit_effect() :: :ok | {:error, :invocation_audit_unavailable}
  def admit_effect, do: InvocationAudit.admit_effect()
end
