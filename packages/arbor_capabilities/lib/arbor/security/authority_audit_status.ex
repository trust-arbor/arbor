defmodule Arbor.Security.AuthorityAuditStatus do
  @moduledoc """
  Read bounded diagnostics for the capability mutation audit journal.

  This interface reports journal readiness, pending operations, and the last
  serialized mutation status. It does not deliver or acknowledge audit events.
  """

  alias Arbor.Security.AuditJournalOwner
  alias Arbor.Security.CapabilityStore

  @doc """
  Bounded JSON-clean status of the Security authority-mutation audit journal.

  Returns mode, durability, availability, a closed dormant/degraded reason,
  a redacted last-error code, counts, pending age, and capacity. Never returns
  file handles, PIDs, paths, reducer internals, capability payloads, or signing
  material.

  Terminal-identity retirement fields:

  - `"capacity"` adds `"retirable_operation_count"` (delivered identities the
    next retiring publication would retire), `"retired_operation_total"`,
    `"retire_batch"` and `"remaining_increase_admissions"` (increase headroom
    after that retirement; retirement counts as zero while the ledger is
    paused, while the last retiring publication attempt has failed
    (`retirement.last_error` not `"none"`), or where no retiring publication
    exists, i.e. small journals; ephemeral operational journals retire in
    memory and report real headroom), plus
    `"reserved_entries"`/`"reserved_bytes"` (records pending operations have
    reserved; every admission is checked against written plus reserved). The
    existing map-size fields are unchanged, so an empty queue is never read as
    capacity.
  - `"admission_open"`: readiness, not the admission decision. True when the
    journal is serving, the ledger is not paused, and one more increase
    would pass the retained (`remaining_increase_admissions > 0`), entry
    (`remaining_soft_entries - reserved_entries >= 3`) and soft-byte (room for
    a maximum-size record beyond reservations) clauses. It is intentionally
    absent from `Arbor.Security.execution_policy_snapshot/0`, whose digest binds
    security qualification: a delivery backlog must not un-qualify sessions.
  - `"last_refusal"`: the last prepare refusal since the owner started,
    `"none" | "soft_capacity_exhausted" | "capacity_exhausted" |
    "retired_version" | "operation_terminal"`.
  - `"retirement"`: `"floor"` (admission floor, 1 or 3), `"ledger_state"`
    (`"none"` without a retirement ledger, i.e. ephemeral and small
    journals, else `"absent" | "bound" | "bound_orphan" | "mismatch" |
    "ahead"`), `"ledger_frames"` (frames bound by the published snapshot),
    `"prepared_count"`, `"oldest_prepared_age_seconds"` and `"last_error"`
    (`"none"` or the reason the last retirement publication was not published).

  `"ledger_state"` reflects the handle's last open or adopted publication: after
  an unpublished attempt that left an orphan frame, a live owner may report
  `"absent"` while a restart over the same bytes reports `"bound_orphan"`;
  both are retiring postures. `"mismatch"`/`"ahead"` (paused) change only by
  restart after the journal/ledger pair is restored.
  """
  @spec journal_status() :: {:ok, map()} | {:error, :journal_unavailable}
  def journal_status, do: AuditJournalOwner.status()

  @doc """
  Bounded JSON-clean pending operations in the Security audit journal.

  Each item is a bounded JSON-clean string-keyed map whose only keys are
  `"operation_id"`, `"status"`, `"effect_class"`, and `"intent_sha256"`.
  """
  @spec pending_operations() :: {:ok, [map()]} | {:error, :journal_unavailable}
  def pending_operations, do: AuditJournalOwner.pending_operations()

  @doc """
  Last serialized capability mutation audit status; diagnostic, not durable evidence.

  `:effect` and `:audit` as before (a refused grant reports
  `effect: :not_applied, audit: :refused`), plus `:reason` — the closed class
  of the last journal refusal (`:none | :capacity | :identity | :unavailable`)
  — `:degraded_reductions`, the number of reductions the CapabilityStore
  process executed without a journal record since it started, and
  `:refused_grants`, the number of grants the journal refused in that process.
  Public mutation results are unchanged (`{:error, :audit_unavailable}` for a
  refused grant).
  """
  @spec mutation_status() :: {:ok, map()} | {:error, :capability_store_unavailable}
  def mutation_status do
    GenServer.call(CapabilityStore, :mutation_audit_status)
  catch
    :exit, _ -> {:error, :capability_store_unavailable}
  end
end
