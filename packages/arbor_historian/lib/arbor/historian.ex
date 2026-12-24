defmodule Arbor.Historian do
  @moduledoc """
  Pure query layer over persistent event storage for the Arbor system.

  Provides rich querying, timeline reconstruction, and causality tracing
  over events stored in the EventLog.

  ## Architecture

  ```
  EventLog (ETS)  ◄──  QueryEngine
       │                    │
  StreamRegistry         reads from:
  tracks:                - by stream
  - "global"             - by filter
  - "agent:{id}"         - aggregations
  - "category:{c}"
  - "session:{id}"       Timeline
  - "correlation:{id}"   merges + deduplicates
  ```

  ## Quick Start

      # Query recent activity
      {:ok, entries} = Arbor.Historian.recent()

      # Query by agent
      {:ok, entries} = Arbor.Historian.for_agent("agent_001")

      # Query by category. Security events are sealed, see `read_security_events/1`.
      {:ok, entries} = Arbor.Historian.for_category(:activity)

      # Reconstruct a timeline
      span = Arbor.Historian.span(from: one_hour_ago, to: now)
      {:ok, entries} = Arbor.Historian.reconstruct(span)

      # Get statistics
      stats = Arbor.Historian.stats()
  """

  if Mix.env() == :test do
    use Boundary,
      top_level?: true,
      deps: [
        Arbor.Contracts.API.Historian,
        Arbor.Common.SafeAtom,
        Arbor.Contracts,
        Arbor.Historian.Contracts.AuditCipher,
        Arbor.Persistence.Core,
        Arbor.Persistence.Event,
        Arbor.Persistence.EventLog,
        Jason,
        Logger,
        {Mix, :compile},
        {TypedStruct, :compile}
      ],
      exports: [
        Application,
        Contracts.AuthoritySource,
        Contracts.Authorizer,
        Contracts.Observation,
        Taint
      ]
  else
    use Boundary,
      top_level?: true,
      deps: [
        Arbor.Contracts.API.Historian,
        Arbor.Common.SafeAtom,
        Arbor.Contracts,
        Arbor.Historian.Contracts.AuditCipher,
        Arbor.Persistence.Core,
        Arbor.Persistence.Event,
        Arbor.Persistence.EventLog,
        Jason,
        Logger,
        {Mix, :compile},
        {TypedStruct, :compile}
      ],
      exports: [
        Contracts.AuthoritySource,
        Contracts.Authorizer,
        Contracts.Observation,
        Taint
      ]
  end

  @behaviour Arbor.Contracts.API.Historian

  alias Arbor.Historian.{
    AuthorityAuditPuller,
    Config,
    DurableSignalSink,
    QueryEngine,
    SecurityEvents,
    StreamContent,
    StreamRegistry,
    Timeline
  }

  alias Arbor.Historian.Ports.Authorizer
  alias Arbor.Historian.QueryEngine.Aggregator
  alias Arbor.Historian.Timeline.Span
  alias Arbor.Persistence.EventLog.Client, as: EventLogClient

  @doc "Request one bounded pull of pending Security authority audit records."
  def flush_authority_audit do
    AuthorityAuditPuller.flush()
  catch
    :exit, _ -> {:error, :audit_delivery_unavailable}
  end

  # ── Authorized API (for agent callers) ──

  @doc """
  Query history entries with authorization check.

  Use this for agent-initiated queries where authorization should be enforced.
  The query names one scope. That scope is what is authorized and it is what is
  read, so the entries returned always come from the authorized scope:

  | `query_opts`     | capability checked                       | entries read                         |
  |------------------|------------------------------------------|--------------------------------------|
  | `stream: id`     | `arbor://historian/query/{id}`           | that stream                          |
  | `category: :security` | `arbor://historian/query/security` | the sealed security events, newest first |
  | `category: atom` | `arbor://historian/query/{category}`     | the global stream, that category     |
  | neither          | `arbor://historian/query/general`        | the global stream                    |

  An agent's own stream (`agent_stream_id/1`) is self-scoped: a capability on
  the parent `arbor://historian/query` covers it. Every other stream and every
  category needs its own grant.

  ## Parameters

  - `agent_id` - The agent's ID for capability lookup
  - `query_opts` - A keyword list. `:stream` or `:category` names the scope;
    `:type`, `:source`, `:correlation_id`, `:from`, `:to`, `:limit` and
    `:max_scan` narrow the entries read from it
  - `opts` - Additional options, including optional `:trace_id` for correlation

  ## Returns

  - `{:ok, entries}` on success
  - `{:error, {:unauthorized, reason}}` if agent lacks the required capability
  - `{:ok, :pending_approval, proposal_id}` if escalation needed
  - `{:error, {:invalid_query_options, reason}}` if the scope cannot be
    authorized as written. The authorizer is not consulted and nothing is read:
    - `:invalid_options` - `query_opts` is not a keyword list
    - `:stream_and_category` - both `:stream` and `:category` are present
    - `:invalid_stream` - `:stream` is not a binary, or is empty or has an
      empty `/` segment, so its resource would name a different stream
    - `:invalid_category` - `:category` is `nil` or not an atom, or its name is
      empty or has an empty `/` segment
  - any other `{:error, reason}` that `query/1` returns for the authorized query
  """
  @spec authorize_query(String.t(), keyword(), keyword()) ::
          {:ok, [map()]}
          | {:ok, :pending_approval, String.t()}
          | {:error, {:unauthorized, term()}}
          | {:error, term()}
  def authorize_query(agent_id, query_opts \\ [], opts \\ []) do
    case query_scope(query_opts) do
      {:ok, scope} ->
        with {:ok, :authorized} <- authorize_scope(agent_id, scope, opts),
             do: query_opts |> scoped_read_opts(scope) |> query()

      {:error, reason} ->
        {:error, {:invalid_query_options, reason}}
    end
  end

  @doc """
  Follow a causality chain with authorization check.

  Use this for agent-initiated calls. A chain crosses streams: it is read from the
  global stream, and it needs what `authorize_query/3` needs when no scope is
  named, `arbor://historian/query/general`.

  Entries of the `:security` category need `arbor://historian/query/security` as
  well, as they do in a query for that category. Without it the chain is followed
  as if they did not exist. They are left out, and so is everything that only they
  connect with the rest.

  ## Parameters

  - `agent_id` - The agent's ID for capability lookup
  - `signal_id` - The signal to follow, see `causality_chain/2`
  - `chain_opts` - The options of `causality_chain/2`
  - `opts` - The options of `authorize_query/3`

  ## Returns

  - `{:ok, entries}` on success
  - `{:error, {:unauthorized, reason}}` if agent may not read the global stream
  - `{:ok, :pending_approval, proposal_id}` if escalation needed, for the global
    stream or for the security entries of this chain

  A store that cannot be read raises, as in `causality_chain/2`.
  """
  @spec authorize_causality_chain(String.t(), String.t(), keyword(), keyword()) ::
          {:ok, [map()]}
          | {:ok, :pending_approval, String.t()}
          | {:error, {:unauthorized, term()}}
  def authorize_causality_chain(agent_id, signal_id, chain_opts \\ [], opts \\ []) do
    with {:ok, :authorized} <- authorize_scope(agent_id, :general, opts),
         {:ok, chain} <- causality_chain(signal_id, chain_opts) do
      case authorize_security_entries(agent_id, chain, opts) do
        {:ok, :authorized} ->
          {:ok, chain}

        {:ok, :pending_approval, _proposal_id} = pending ->
          pending

        {:error, {:unauthorized, _reason}} ->
          causality_chain(signal_id, Keyword.put(chain_opts, :except_category, :security))
      end
    end
  end

  # The question can go to a person, so it is asked only about entries that exist.
  defp authorize_security_entries(agent_id, entries, opts) do
    if Enum.any?(entries, &(&1.category == :security)),
      do: authorize_scope(agent_id, {:category, :security}, opts),
      else: {:ok, :authorized}
  end

  defp authorize_scope(agent_id, scope, opts) do
    resource = "arbor://historian/query/" <> scope_name(scope)
    {trace_id, _opts} = Keyword.pop(opts, :trace_id)

    # Forward the call's capability scope: JIT-minted capabilities are bound
    # to a session/task and fail with :scope_mismatch without it.
    auth_opts =
      [trace_id: trace_id, verify_identity: false] ++
        Keyword.take(opts, [:session_id, :task_id, :principal_scope])

    # An agent's OWN stream is self-scoped: a capability on the canonical
    # parent (what trust policy mints) covers it. Any other stream, and every
    # category (`security`, …), still needs the scoped grant.
    decision =
      if scope == {:stream, Arbor.Historian.StreamIds.for_agent(agent_id)} do
        Authorizer.authorize_self_scoped(
          agent_id,
          resource,
          agent_id,
          "arbor://historian/query",
          :query,
          auth_opts
        )
      else
        Authorizer.authorize(agent_id, resource, :query, auth_opts)
      end

    with {:error, reason} <- decision, do: {:error, {:unauthorized, reason}}
  end

  # The single scope a gated query names. The resource that is authorized and
  # the options the read runs with are both built from this one value, so they
  # cannot name different streams.
  defp query_scope(query_opts) do
    if Keyword.keyword?(query_opts) do
      case {Keyword.fetch(query_opts, :stream), Keyword.fetch(query_opts, :category)} do
        {{:ok, _stream}, {:ok, _category}} -> {:error, :stream_and_category}
        {{:ok, stream}, :error} -> stream_scope(stream)
        {:error, {:ok, category}} -> category_scope(category)
        {:error, :error} -> {:ok, :general}
      end
    else
      {:error, :invalid_options}
    end
  end

  defp stream_scope(stream) when is_binary(stream) do
    if resource_name?(stream), do: {:ok, {:stream, stream}}, else: {:error, :invalid_stream}
  end

  defp stream_scope(_stream), do: {:error, :invalid_stream}

  defp category_scope(category) when is_atom(category) and not is_nil(category) do
    if resource_name?(Atom.to_string(category)),
      do: {:ok, {:category, category}},
      else: {:error, :invalid_category}
  end

  defp category_scope(_category), do: {:error, :invalid_category}

  # A scope name must be the whole of its resource path. Capability URI parsing
  # drops an empty trailing segment, so `""` would name the parent resource
  # (which trust policy mints for every agent) and `"a/"` would name `a`.
  defp resource_name?(name), do: "" not in String.split(name, "/")

  defp scope_name({:stream, stream}), do: stream
  defp scope_name({:category, category}), do: Atom.to_string(category)
  defp scope_name(:general), do: "general"

  # The read names the authorized scope exactly once, whatever else the caller
  # passed under the scope keys.
  defp scoped_read_opts(query_opts, scope) do
    read_opts = Keyword.drop(query_opts, [:stream, :category])

    case scope do
      {:stream, stream} -> Keyword.put(read_opts, :stream, stream)
      {:category, category} -> Keyword.put(read_opts, :category, category)
      :general -> read_opts
    end
  end

  # ── Querying ──

  @doc """
  Read the global stream. With default options, returns all entries newest-last.

  Returns an error if the authority is unavailable or rejected, the read fails,
  or the scan limit is exceeded.
  """
  @spec recent() :: Arbor.Contracts.API.Historian.recent_result()
  @spec recent(keyword()) :: Arbor.Contracts.API.Historian.recent_result()
  @impl Arbor.Contracts.API.Historian
  defdelegate recent(opts \\ []), to: QueryEngine, as: :read_global

  @doc "Read entries for a specific agent."
  @spec for_agent(String.t(), keyword()) :: {:ok, [map()]}
  @impl Arbor.Contracts.API.Historian
  defdelegate for_agent(agent_id, opts \\ []), to: QueryEngine, as: :read_agent

  @doc "Read entries for a specific category."
  @spec for_category(atom(), keyword()) :: {:ok, [map()]}
  @impl Arbor.Contracts.API.Historian
  defdelegate for_category(category, opts \\ []), to: QueryEngine, as: :read_category

  @doc "Read entries for a specific session."
  @spec for_session(String.t(), keyword()) :: {:ok, [map()]}
  @impl Arbor.Contracts.API.Historian
  defdelegate for_session(session_id, opts \\ []), to: QueryEngine, as: :read_session

  @doc "Read entries for a specific correlation chain."
  @spec for_correlation(String.t(), keyword()) :: {:ok, [map()]}
  @impl Arbor.Contracts.API.Historian
  defdelegate for_correlation(correlation_id, opts \\ []), to: QueryEngine, as: :read_correlation

  @doc """
  Query one stream with filters (category, type, source, from, to, limit, max_scan).

  Reads the stream named by `:stream`, or the global stream when `:stream` is
  absent. This is a trusted-host read and authorizes nothing; agent callers go
  through `authorize_query/3`.

  `category: :security` without a `:stream` reads the events that
  `persist_security_event/4` stored, newest first, 100 of them without a `:limit`.
  A host without an `Arbor.Historian.Contracts.AuditCipher` has no such events, and
  there the category is a filter like the others.
  """
  @spec query(keyword()) :: {:ok, [map()]} | {:error, term()}
  @impl Arbor.Contracts.API.Historian
  defdelegate query(opts \\ []), to: QueryEngine

  @doc "Find a history entry by its original signal ID."
  @spec find_by_signal_id(String.t(), keyword()) ::
          {:ok, map()} | {:error, :not_found | term()}
  @impl Arbor.Contracts.API.Historian
  defdelegate find_by_signal_id(signal_id, opts \\ []), to: QueryEngine

  # ── Aggregation ──

  @doc "Count entries for a category."
  @spec count_by_category(atom(), keyword()) :: non_neg_integer()
  @impl Arbor.Contracts.API.Historian
  defdelegate count_by_category(category, opts \\ []), to: Aggregator

  @doc "Count error/warning entries."
  @spec error_count(keyword()) :: non_neg_integer()
  @impl Arbor.Contracts.API.Historian
  defdelegate error_count(opts \\ []), to: Aggregator

  @doc "Get category distribution."
  @spec category_distribution(keyword()) :: map()
  @impl Arbor.Contracts.API.Historian
  defdelegate category_distribution(opts \\ []), to: Aggregator

  @doc "Get type distribution."
  @spec type_distribution(keyword()) :: map()
  @impl Arbor.Contracts.API.Historian
  defdelegate type_distribution(opts \\ []), to: Aggregator

  @doc "Get activity summary for an agent."
  @spec agent_activity(String.t(), keyword()) :: map()
  @impl Arbor.Contracts.API.Historian
  defdelegate agent_activity(agent_id, opts \\ []), to: Aggregator

  # ── Span Construction ──

  @doc """
  Create a time span for timeline queries.

  ## Required Options

  - `:from` - Start time (`DateTime`)
  - `:to` - End time (`DateTime`)

  ## Optional

  - `:streams` - Restrict to specific stream IDs
  - `:categories` - Filter by category atoms
  - `:types` - Filter by type atoms
  - `:agent_id` - Filter by agent
  - `:correlation_id` - Filter by correlation chain
  """
  @spec span(keyword()) :: Span.t()
  defdelegate span(opts), to: Span, as: :new

  @doc "Create a span covering the last N minutes from now."
  @spec last_minutes(pos_integer(), keyword()) :: Span.t()
  defdelegate last_minutes(minutes, opts \\ []), to: Span

  @doc "Create a span covering the last N hours from now."
  @spec last_hours(pos_integer(), keyword()) :: Span.t()
  defdelegate last_hours(hours, opts \\ []), to: Span

  # ── Timeline ──

  @doc "Reconstruct a timeline from a Span."
  @spec reconstruct(Span.t(), keyword()) :: {:ok, [map()]}
  @impl Arbor.Contracts.API.Historian
  defdelegate reconstruct(span, opts \\ []), to: Timeline

  @doc "Get a timeline for a specific agent within a time range."
  @spec timeline_for_agent(String.t(), DateTime.t(), DateTime.t(), keyword()) :: {:ok, [map()]}
  @impl Arbor.Contracts.API.Historian
  defdelegate timeline_for_agent(agent_id, from, to, opts \\ []), to: Timeline, as: :for_agent

  @doc "Follow a causality chain from a signal ID."
  @spec causality_chain(String.t(), keyword()) :: {:ok, [map()]}
  @impl Arbor.Contracts.API.Historian
  defdelegate causality_chain(signal_id, opts \\ []), to: Timeline, as: :for_causality_chain

  @doc "Get a summary of a timeline span."
  @spec timeline_summary(Span.t(), keyword()) :: map()
  @impl Arbor.Contracts.API.Historian
  defdelegate timeline_summary(span, opts \\ []), to: Timeline, as: :summary

  # ── Stream Registry ──

  @doc "Build the canonical stream ID for an agent."
  @spec agent_stream_id(String.t()) :: String.t()
  @impl Arbor.Contracts.API.Historian
  def agent_stream_id(agent_id), do: Arbor.Historian.StreamIds.for_agent(agent_id)

  @doc "List all known stream IDs."
  @spec streams() :: [String.t()]
  @impl Arbor.Contracts.API.Historian
  def streams do
    StreamRegistry.list_streams()
  end

  @doc "Get metadata for a specific stream."
  @spec stream_info(String.t()) :: {:ok, map()} | {:error, :not_found}
  @impl Arbor.Contracts.API.Historian
  def stream_info(stream_id) do
    StreamRegistry.get_stream(stream_id)
  end

  @doc "Get all stream metadata."
  @spec all_streams() :: map()
  @impl Arbor.Contracts.API.Historian
  def all_streams do
    StreamRegistry.all_streams()
  end

  # ── Stats ──

  @doc "Get overall historian statistics."
  @spec stats() :: map()
  @impl Arbor.Contracts.API.Historian
  def stats do
    stream_count = length(StreamRegistry.list_streams())
    total_events = StreamRegistry.total_events()

    %{
      stream_count: stream_count,
      total_events: total_events
    }
  end

  # ============================================================================
  # Durable signal sink (Arbor.Signals.Contracts.DurableSink)
  # ============================================================================

  @doc """
  Append one durable signal event through Historian-owned hot and durable targets.

  Exposes the durable sink operation. Product adapters implement their consumer
  behavior and delegate here. Callers pass only
  Signals-shaped primitives. Event construction and Persistence backends
  stay behind this facade.

  This appends in-process and returns `:ok` only after the durable append is
  observed, when the event is already readable on that target. If the append
  does not happen, it logs a bounded gap and returns `{:error, :persist_failed}`:
  the target is missing, invalid or not running, or the write failed, raised or
  timed out. The hot log is a projection of the committed event. A gap there is
  logged and the answer stays `:ok`.

  The log takes one append at a time, so the writers of a node queue for it. The
  call waits up to 250 ms for its turn. The durable write is
  `Arbor.Persistence.EventLog.Client.append/5`. Its deadline is 250 ms unless the
  target's options set `:append_timeout_ms`, and not the EventLog default of 5 s.
  These waits are the back-pressure seam. This path does not spawn a waiter or
  consult `:durable_task_starter`.

  The reserved security audit streams have their own writers. These are
  `security:authority_mutation:`, `security:invocation:`, `security:sealed:` and the
  former `security:events`. An event for one of them is refused with
  `{:error, :reserved_stream}` and logged as a gap before either store is contacted.
  """
  @spec persist_durable_event(String.t(), term(), map(), keyword()) ::
          :ok | {:error, :persist_failed | :reserved_stream}
  def persist_durable_event(stream_id, event_type, data, opts \\ []),
    do: DurableSignalSink.persist(stream_id, event_type, data, opts)

  @doc """
  Store one security event sealed.

  The database gets a stream, a random ID, the time and the sealed content. The type of
  the event, whom it concerns and its data can only be read with
  `read_security_events/1`. `opts` takes `:agent_id`, `:cause_id`, `:correlation_id` and
  `:metadata`, which are sealed too.

  `:ok` means that the event can be read after a restart. Otherwise the log gets a line
  with the time and the type, and a record about the gap is stored as soon as the store
  works again. The call waits up to 250 ms for its turn and as long for the database, or
  5 seconds each with `required: true`. Pass that where the operation is refused without
  its record.
  """
  @spec persist_security_event(atom(), atom(), map(), keyword()) ::
          :ok | {:error, :persist_failed}
  defdelegate persist_security_event(category, type, data, opts \\ []),
    to: SecurityEvents,
    as: :persist

  @doc """
  Read stored security events, newest first, for a trusted host.

  Asks nobody for permission; agents go through `authorize_query/3` with
  `category: :security`. Options: `:type`, `:principal_id`, `:correlation_id`, `:from`
  and `:to` as `DateTime`, `:limit` (100, at most 1,000), `:max_scan` (10,000) and
  `:skip_closed`.

  An answer that might lack something is an error:

  - `{:scan_limit_exceeded, _}` - the search ended at `:max_scan`
  - `{:records_closed, %{count: _, reasons: _, first: _, last: _}}` - the store has records
    that do not open, for example because they were sealed with another master key. What
    is outside `first` and `last` can be read with `:from` and `:to`, and with
    `skip_closed: true` everything that opens.
  - `:audit_key_unavailable` - nothing opens at the moment
  """
  @spec read_security_events(keyword()) ::
          {:ok, [Arbor.Persistence.Event.t()]} | {:error, term()}
  defdelegate read_security_events(opts \\ []), to: SecurityEvents, as: :read

  @doc "Read raw events from the same configured durable target used by durable signals."
  @spec read_durable_event_stream(String.t(), keyword()) ::
          {:ok, [Arbor.Persistence.Event.t()]} | {:error, term()}
  def read_durable_event_stream(stream_id, opts \\ []) when is_binary(stream_id) do
    with {:ok, target} <- Config.durable_event_log_target() do
      EventLogClient.read_stream(
        target.name,
        target.backend,
        stream_id,
        Keyword.merge(opts, target.opts)
      )
    end
  end

  @doc """
  Read raw events from the configured authoritative stream for a trusted host.

  Accepts `:from`, `:limit` and `:direction`. The library chooses the target and
  its static options. Projection targets and unreadable streams return
  `{:error, :event_log_unavailable}`.
  """
  @spec read_authoritative_event_stream(String.t(), keyword()) ::
          {:ok, [map()]} | {:error, :event_log_unavailable}
  defdelegate read_authoritative_event_stream(stream_id, opts), to: QueryEngine

  @doc "Persist a bounded source-owned invocation event; acknowledge only exact durable content."
  def persist_security_invocation(event),
    do: Arbor.Historian.SecurityInvocationSink.persist(event)

  @doc """
  Read durable invocation evidence; a missing terminal outcome is indeterminate.

  Only records that `persist_security_invocation/1` would write for this
  invocation count as evidence. Any other event found in its stream is left out
  of the result and its presence is logged.
  """
  def security_invocation(id), do: Arbor.Historian.SecurityInvocationSink.read(id)

  @doc "Read source-owned invocation audit target identity; volatile backends are refused."
  def security_audit_identity, do: Arbor.Historian.SecurityInvocationSink.identity()

  # ============================================================================
  # Complete history stream content (VP-05D2C3I0C4C)
  # ============================================================================

  @doc """
  Delete one exact complete-history stream's content from durable authority and
  evict its hot projection.

  Callers pass only a stream id and optional `:timeout_ms` (default 5000 ms,
  bound `1..60_000`).
  One outer monotonic deadline is captured; durable purge, durable absence
  verification, and hot eviction each receive only remaining budget (never
  reminted). Returns `:ok` only after durable absence is proven and the hot
  projection acknowledges exact-stream eviction. Partial or uncertain outcomes
  report `{:error, {:delete_incomplete, stream_id, stage, proven_progress}}`.
  The reserved security audit streams are append-only here: deleting one of them
  returns `{:error, :delete_not_supported}` before contacting either store. Read-only
  absence checks remain supported.
  """
  @spec delete_stream_content(String.t(), keyword()) ::
          Arbor.Contracts.API.Historian.stream_content_delete_result()
  @impl Arbor.Contracts.API.Historian
  def delete_stream_content(stream_id, opts \\ []),
    do: StreamContent.delete(stream_id, opts)

  @doc """
  Prove whether one exact complete-history stream's durable content is absent.

  Read-only.
  Uses one outer deadline from optional `:timeout_ms` (default 5000 ms, bound
  `1..60_000`) and one remaining-budget observation of the Config-owned durable
  authority. The replaceable hot projection is never consulted.
  """
  @spec stream_content_absent?(String.t(), keyword()) ::
          Arbor.Contracts.API.Historian.stream_content_absence_result()
  @impl Arbor.Contracts.API.Historian
  def stream_content_absent?(stream_id, opts \\ []),
    do: StreamContent.absent?(stream_id, opts)

  # -- Lifecycle --

  @impl Arbor.Contracts.API.Historian
  def start_link(_opts) do
    children = [
      {Arbor.Persistence.EventLog.ETS, name: Arbor.Historian.EventLog.ETS},
      {Arbor.Historian.StreamRegistry, name: Arbor.Historian.StreamRegistry}
    ]

    Supervisor.start_link(children, strategy: :one_for_one, name: Arbor.Historian.Supervisor)
  end

  @impl Arbor.Contracts.API.Historian
  def healthy? do
    case Process.whereis(Arbor.Historian.Supervisor) do
      pid when is_pid(pid) -> Process.alive?(pid)
      _ -> false
    end
  end
end
