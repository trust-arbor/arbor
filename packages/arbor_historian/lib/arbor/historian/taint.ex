defmodule Arbor.Historian.Taint do
  @moduledoc """
  Historical taint queries over recorded security events.

  These functions reconstruct past provenance and enforcement outcomes. They
  do not enforce taint policy or authorize an agent-facing query. A host must
  admit access before exposing these trusted queries to an agent.

  Each function accepts the underlying query options unchanged. `:event_log`
  selects a test EventLog target; a host supplies the production EventLog.

  A host that stores its security events sealed gets
  `{:error, :taint_history_unavailable}` from each function. There,
  `Arbor.Historian.query/1` with `category: :security` and `type: :taint_blocked` or
  `:taint_reduced` finds what is stored.
  """

  alias Arbor.Historian.TaintQuery

  @doc """
  Trace a taint chain backward from a signal or event.

  Follows `:taint_propagated` source references and returns the queried signal
  first, followed by its ancestors toward the origin.

  ## Options

  - `:max_depth` — maximum chain depth (default 50)
  - `:event_log` — test injection for EventLog name
  """
  @spec trace(String.t(), keyword()) :: {:ok, [map()]} | {:error, term()}
  defdelegate trace(signal_id, opts \\ []), to: TaintQuery, as: :trace_backward

  @doc """
  Trace downstream taint propagation from a source signal.

  Starting from a source signal ID, finds `:taint_propagated` events to show
  how taint spread through the system.

  ## Options

  - `:max_depth` — maximum chain depth (default 50)
  - `:event_log` — test injection for EventLog name
  """
  @spec flow(String.t(), keyword()) :: {:ok, [map()]} | {:error, term()}
  defdelegate flow(source_signal_id, opts \\ []), to: TaintQuery, as: :trace_forward

  @doc """
  Query taint events filtered by level, agent, event type, and time range.

  ## Options

  - `:taint_level` — taint level (`:trusted`, `:derived`, `:untrusted`, `:hostile`)
  - `:agent_id` — filter by agent
  - `:event_type` — `:taint_blocked`, `:taint_propagated`, `:taint_reduced`, or `:taint_audited`
  - `:from` / `:to` — time range
  - `:limit` — maximum results (default 100)
  - `:event_log` — test injection for EventLog name
  """
  @spec events(keyword()) :: {:ok, [map()]} | {:error, term()}
  defdelegate events(opts \\ []), to: TaintQuery, as: :query_taint_events

  @doc """
  Summarize historical taint activity for an agent.

  ## Options

  - `:from` / `:to` — time range
  - `:event_log` — test injection for EventLog name

  ## Returns

  The summary map contains `blocked_count`, `propagated_count`,
  `audited_count`, `reduced_count`, `total_count`,
  `taint_level_distribution`, `most_common_blocked_actions` (top five),
  and `recent_blocks` (last five).
  """
  @spec summary(String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  defdelegate summary(agent_id, opts \\ []), to: TaintQuery, as: :taint_summary
end
