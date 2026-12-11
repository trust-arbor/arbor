defmodule Arbor.Historian.Host.AuthoritySource do
  @moduledoc "Inline journal delegation preserves the registered Historian puller's caller PID."
  @behaviour Arbor.Historian.Contracts.AuthoritySource
  alias Arbor.Security.AuthorityAuditDelivery

  @impl true
  def reconcile_authority_audit, do: AuthorityAuditDelivery.reconcile()
  @impl true
  def authority_audit_delivery_batch, do: AuthorityAuditDelivery.batch()
  @impl true
  def acknowledge_authority_audit(id, digest),
    do: AuthorityAuditDelivery.acknowledge(id, digest)
end
