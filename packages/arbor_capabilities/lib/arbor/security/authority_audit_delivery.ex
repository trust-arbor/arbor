defmodule Arbor.Security.AuthorityAuditDelivery do
  @moduledoc """
  Deliver the capability mutation audit journal to its registered audit consumer.

  These calls run in the consumer's process. Journal and storage denials remain
  source-owned; callers must not proxy the calls through a task or another process.
  This delivery interface is separate from `Arbor.Security.Audit`, which queries
  persisted security event history.
  """

  alias Arbor.Security.AuditJournalOwner
  alias Arbor.Security.CapabilityStore

  @doc "Reobserve pending mutation effects before delivery."
  @spec reconcile() :: :ok | {:error, term()}
  def reconcile, do: CapabilityStore.reconcile_authority_audit()

  @doc "Return the next journal batch to the configured registered consumer."
  @spec batch() :: {:ok, [map()]} | {:error, term()}
  def batch, do: AuditJournalOwner.delivery_batch()

  @doc "Acknowledge an intent after the consumer proves durable content."
  @spec acknowledge(String.t(), String.t()) :: {:ok, term()} | {:error, term()}
  def acknowledge(id, intent_sha256),
    do: AuditJournalOwner.acknowledge_delivery(id, intent_sha256)
end
