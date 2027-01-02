defmodule Arbor.Orchestrator.RunHistory do
  @moduledoc """
  Read-only public surface for historical pipeline jobs.

  This is the legacy feed, not the current lifecycle feed exposed by
  `Arbor.Orchestrator.PipelineStatus`. Current Engine runs are not written
  here. Do not combine the feeds or use these reads to decide whether a
  current run can be resumed.

  Start the Orchestrator application with its existing historical store
  configuration before querying records. The functions return the original
  legacy entry maps/structs without projecting or serializing them. Useful
  fields include `:pipeline_id`, `:run_id`, `:graph_id`, `:status`,
  `:current_node`, `:completed_count`, `:total_nodes`, `:started_at`,
  `:finished_at` and `:duration_ms`; timestamps are `DateTime` values or nil.
  Read fields as map keys rather than depending on the internal struct type.

  An unavailable store list returns `[]`, and unavailable individual records
  are omitted, as in the existing legacy store. Malformed records, exceptions
  and exits are not converted into a new result shape. Display callers may
  retain their existing exception/exit fallback.
  """

  alias Arbor.Orchestrator.RunLifecycle.LegacyJobAdapter

  @doc "Returns only historical entries marked `:running`, in store order."
  @spec list_active() :: [map()]
  defdelegate list_active(), to: LegacyJobAdapter

  @doc "Returns up to 20 completed or failed historical entries, newest finished first."
  @spec list_recent() :: [map()]
  defdelegate list_recent(), to: LegacyJobAdapter
end
