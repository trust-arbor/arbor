defmodule Arbor.Contracts.API.Historian do
  @moduledoc """
  Public API contract for the Arbor.Historian library.

  Defines the facade interface for querying the persistent event log.

  ## Quick Start

      # Query recent activity
      {:ok, entries} = Arbor.Historian.recent()

      # Query by agent
      {:ok, entries} = Arbor.Historian.for_agent("agent_001")

      # Reconstruct a timeline
      span = Arbor.Historian.last_hours(1)
      {:ok, entries} = Arbor.Historian.reconstruct(span)

  ## Functional Groups

  | Group | Purpose |
  |-------|---------|
  | Querying | Read history entries by agent, category, session, etc. |
  | Aggregation | Compute counts, distributions, and activity summaries |
  | Timeline | Reconstruct ordered timelines and causality chains |
  | Streams | Inspect stream metadata and statistics |
  """

  use Boundary, top_level?: true, check: [out: false], exports: :all

  # ===========================================================================
  # Types
  # ===========================================================================

  @type history_entry :: map()
  @type agent_id :: String.t()
  @type signal_id :: String.t()
  @type session_id :: String.t()
  @type correlation_id :: String.t()
  @type stream_id :: String.t()
  @type category :: atom()
  @type span :: struct()
  @type query_opts :: keyword()

  @typep backend_failure :: :backend_exception | :backend_exit | :backend_throw | :backend_failure

  @typedoc "Global history entries or an error from the authoritative read."
  @type recent_result ::
          {:ok, [history_entry()]}
          | {:error,
             {:authoritative_target_unavailable,
              :invalid_configuration
              | :invalid_target
              | :malformed_authority_reply
              | backend_failure()}
             | {:authoritative_target_rejected, :projection}
             | {:authoritative_read_failed,
                :malformed_success_reply
                | :backend_error
                | :malformed_reply
                | :malformed_event_page
                | backend_failure()}
             | {:scan_limit_exceeded, %{max_scan: pos_integer()}}}

  @typedoc "Bounded absolute deadline for complete-history stream content ops (ms)."
  @type stream_content_timeout_ms :: 1..60_000

  @typedoc "Caller options for complete-history stream content delete/absence."
  @type stream_content_opts :: [{:timeout_ms, stream_content_timeout_ms()}]

  @typedoc """
  Exact stage of durable stream deletion and hot projection eviction.

  `:hot_verify` is retained in the public vocabulary for compatibility with
  previously persisted result envelopes; current implementations do not use a
  hot projection as absence authority and therefore do not emit that stage.
  """
  @type stream_content_delete_stage ::
          :durable_delete | :durable_verify | :hot_delete | :hot_verify

  @typedoc """
  Proof-based progress for complete-history stream content deletion.

  Current implementations advance only to `:durable_proven_absent`, after the
  configured durable authority proves absence. The legacy
  `:durable_and_hot_proven_absent` value remains decodable for compatibility;
  hot projection eviction is an acknowledgement, not an absence proof.
  """
  @type stream_content_proven_progress ::
          :none_proven_absent
          | :durable_proven_absent
          | :durable_and_hot_proven_absent

  @typedoc "Closed pre-dispatch failures for complete-history stream content delete."
  @type stream_content_delete_error ::
          :invalid_stream_id
          | :invalid_precondition
          | :durable_unavailable
          | :hot_unavailable
          | :delete_not_supported
          | :absence_not_supported
          | :verification_failed

  @typedoc "Result of deleting durable history and evicting its hot projection."
  @type stream_content_delete_result ::
          :ok
          | {:error,
             {:delete_incomplete, stream_id(), stream_content_delete_stage(),
              stream_content_proven_progress()}}
          | {:error, stream_content_delete_error()}

  @typedoc "Closed pre-dispatch failures for complete-history stream content absence."
  @type stream_content_absence_error ::
          :invalid_stream_id
          | :invalid_precondition
          | :durable_unavailable
          | :hot_unavailable
          | :absence_not_supported
          | :verification_failed

  @typedoc "Result of proving absence from the configured durable authority."
  @type stream_content_absence_result ::
          {:ok, true}
          | {:ok, false}
          | {:error, {:absence_indeterminate, stream_id()}}
          | {:error, stream_content_absence_error()}

  # ===========================================================================
  # Querying
  # ===========================================================================

  @doc """
  Read recent history entries from the global stream.

  With the default forward direction, returns all entries ordered newest-last.
  Query options such as `:limit` can cap the number of results. An unavailable
  or rejected authority, a failed read, or a scan limit violation returns an
  error.
  """
  @callback recent(query_opts()) :: recent_result()

  @doc """
  Read history entries for a specific agent.
  """
  @callback for_agent(agent_id(), query_opts()) ::
              {:ok, [history_entry()]}

  @doc """
  Read history entries for a specific signal category.
  """
  @callback for_category(category(), query_opts()) ::
              {:ok, [history_entry()]}

  @doc """
  Read history entries for a specific session.
  """
  @callback for_session(session_id(), query_opts()) ::
              {:ok, [history_entry()]}

  @doc """
  Read history entries for a specific correlation chain.
  """
  @callback for_correlation(correlation_id(), query_opts()) ::
              {:ok, [history_entry()]}

  @doc """
  Query history entries with filters.

  Supports filters such as `:category`, `:type`, `:source`, `:from`,
  `:to`, and `:limit`. Implementations may bound complete-history scans with
  `:max_scan` and return a typed error when completeness cannot be proved.
  """
  @callback query(query_opts()) ::
              {:ok, [history_entry()]} | {:error, term()}

  @doc """
  Find a single history entry by its original signal ID.
  """
  @callback find_by_signal_id(signal_id(), query_opts()) ::
              {:ok, history_entry()} | {:error, :not_found | term()}

  # ===========================================================================
  # Aggregation
  # ===========================================================================

  @doc """
  Count history entries for a given category.
  """
  @callback count_by_category(category(), query_opts()) ::
              non_neg_integer()

  @doc """
  Count error and warning history entries.
  """
  @callback error_count(query_opts()) :: non_neg_integer()

  @doc """
  Get the distribution of history entries across categories.

  Returns a map of `%{category => count}`.
  """
  @callback category_distribution(query_opts()) :: map()

  @doc """
  Get the distribution of history entries across signal types.

  Returns a map of `%{type => count}`.
  """
  @callback type_distribution(query_opts()) :: map()

  @doc """
  Get an activity summary for a specific agent.

  Returns a map containing entry counts, category breakdown, and
  recent activity metadata.
  """
  @callback agent_activity(agent_id(), query_opts()) :: map()

  # ===========================================================================
  # Timeline
  # ===========================================================================

  @doc """
  Reconstruct a timeline of history entries for a given time span.

  Merges and deduplicates entries from multiple streams into a
  chronologically ordered list.
  """
  @callback reconstruct(span(), query_opts()) ::
              {:ok, [history_entry()]}

  @doc """
  Get a timeline for a specific agent within a time range.
  """
  @callback timeline_for_agent(
              agent_id(),
              from :: DateTime.t(),
              to :: DateTime.t(),
              query_opts()
            ) :: {:ok, [history_entry()]}

  @doc """
  Follow a causality chain from a signal ID.

  Traces the cause/effect chain through correlated signals.
  """
  @callback causality_chain(signal_id(), query_opts()) ::
              {:ok, [history_entry()]}

  @doc """
  Get a summary of a timeline span.

  Returns aggregate statistics for the given time window.
  """
  @callback timeline_summary(span(), query_opts()) :: map()

  # ===========================================================================
  # Streams
  # ===========================================================================

  @doc "Build the canonical stream ID used for an agent's history."
  @callback agent_stream_id(agent_id()) :: stream_id()

  @doc """
  List all known stream IDs.
  """
  @callback streams() :: [stream_id()]

  @doc """
  Get metadata for a specific stream by ID.
  """
  @callback stream_info(stream_id()) ::
              {:ok, map()} | {:error, :not_found}

  @doc """
  Get metadata for all streams.

  Returns a map keyed by stream ID.
  """
  @callback all_streams() :: map()

  @doc """
  Get overall historian statistics.

  Returns a map containing event counts, stream counts, and
  collector statistics.
  """
  @callback stats() :: map()

  # ===========================================================================
  # Lifecycle
  # ===========================================================================

  @doc """
  Start the historian system.
  """
  @callback start_link(opts :: keyword()) :: GenServer.on_start()

  @doc """
  Check if the historian system is running and healthy.
  """
  @callback healthy?() :: boolean()

  # ===========================================================================
  # Complete history stream content (optional — VP-05D2C3I0C4C)
  # ===========================================================================

  @doc """
  Permanently delete one exact complete-history stream from the Historian-owned
  durable EventLog, then evict the corresponding hot projection under the same
  absolute deadline.

  Captures a single outer monotonic deadline from `:timeout_ms` (default
  5000 ms, bound `1..60_000`). Durable purge, durable absence verification, and
  hot projection eviction receive only the remaining budget; timeouts are never
  reminted per stage.
  Exhausted budget stops the pipeline with
  `{:error, {:delete_incomplete, stream_id, stage, proven_progress}}` at the
  stage about to run or running.

  Success (`:ok`) requires durable absence proof followed by an acknowledged
  exact-stream cache eviction. Only the durable proof advances proven progress;
  the hot projection is never absence authority. Partial or uncertain outcomes
  after an attempted effect return the same `delete_incomplete` envelope with
  exact stage and proven progress.

  Callers supply only a validated stream id and timeout options.
  Backend/repo/process selection is not public.
  """
  @callback delete_stream_content(stream_id(), stream_content_opts()) ::
              stream_content_delete_result()

  @doc """
  Prove whether one exact complete-history stream is absent from the configured
  durable EventLog under one absolute deadline.

  Captures a single outer monotonic deadline from `:timeout_ms` (default
  5000 ms, bound `1..60_000`) and passes only remaining budget to the durable
  observation. Read-only. The hot projection is never consulted and cannot
  prove or refute durable absence. Durable uncertainty returns
  `{:error, {:absence_indeterminate, stream_id}}` and must never be normalized
  to true. Does not mutate content. Backend/repo/process selection is not public.
  """
  @callback stream_content_absent?(stream_id(), stream_content_opts()) ::
              stream_content_absence_result()

  # ===========================================================================
  # Optional Callbacks
  # ===========================================================================

  @optional_callbacks [
    # Aggregation
    count_by_category: 2,
    error_count: 1,
    category_distribution: 1,
    type_distribution: 1,
    agent_activity: 2,
    # Timeline
    reconstruct: 2,
    timeline_for_agent: 4,
    causality_chain: 2,
    timeline_summary: 2,
    # Streams
    agent_stream_id: 1,
    streams: 0,
    stream_info: 1,
    all_streams: 0,
    stats: 0,
    # Complete history stream content (VP-05D2C3I0C4C)
    delete_stream_content: 2,
    stream_content_absent?: 2
  ]
end
