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

      # Query by category
      {:ok, entries} = Arbor.Historian.for_category(:security)

      # Reconstruct a timeline
      span = Arbor.Historian.span(from: one_hour_ago, to: now)
      {:ok, entries} = Arbor.Historian.reconstruct(span)

      # Get statistics
      stats = Arbor.Historian.stats()
  """

  use Boundary,
    top_level?: true,
    deps: [
      Arbor.Contracts.API.Historian,
      Arbor.Common.SafeAtom,
      Arbor.Contracts,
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
      AuthorityAuditPuller,
      Config,
      Contracts.AuthoritySource,
      Contracts.Authorizer,
      Contracts.Observation,
      StreamIds
    ]

  @behaviour Arbor.Contracts.API.Historian

  alias Arbor.Historian.{
    AuthorityAuditPuller,
    Config,
    DurableSignalSink,
    QueryEngine,
    StreamContent,
    StreamRegistry,
    TaintQuery,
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

  Verifies the agent has the `arbor://historian/query/{stream}` capability
  before querying. Use this for agent-initiated queries where authorization
  should be enforced.

  ## Parameters

  - `agent_id` - The agent's ID for capability lookup
  - `query_opts` - Query options including `:category`, `:type`, `:source`, etc.
    The `:category` option determines the stream for authorization (default: "general")
  - `opts` - Additional options, including optional `:trace_id` for correlation

  ## Returns

  - `{:ok, entries}` on success
  - `{:error, {:unauthorized, reason}}` if agent lacks the required capability
  - `{:ok, :pending_approval, proposal_id}` if escalation needed
  """
  @spec authorize_query(String.t(), keyword(), keyword()) ::
          {:ok, [map()]}
          | {:ok, :pending_approval, String.t()}
          | {:error, {:unauthorized, term()}}
  def authorize_query(agent_id, query_opts \\ [], opts \\ []) do
    stream = extract_stream_from_query(query_opts)
    resource = "arbor://historian/query/#{stream}"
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
      if stream == Arbor.Historian.StreamIds.for_agent(agent_id) do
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

    case decision do
      {:ok, :authorized} ->
        query(query_opts)

      {:ok, :pending_approval, proposal_id} ->
        {:ok, :pending_approval, proposal_id}

      {:error, reason} ->
        {:error, {:unauthorized, reason}}
    end
  end

  @doc """
  Query entries for a specific category with authorization check.

  Verifies the agent has the `arbor://historian/query/{category}` capability.
  Sensitive categories like `:security` and `:identity` require explicit capabilities.

  ## Parameters

  - `agent_id` - The agent's ID for capability lookup
  - `category` - The category to query (e.g., `:security`, `:agent`, `:shell`)
  - `query_opts` - Additional query options
  - `opts` - Additional options, including optional `:trace_id` for correlation

  ## Returns

  - `{:ok, entries}` on success
  - `{:error, {:unauthorized, reason}}` if agent lacks the required capability
  - `{:ok, :pending_approval, proposal_id}` if escalation needed
  """
  @spec authorize_for_category(String.t(), atom(), keyword(), keyword()) ::
          {:ok, [map()]}
          | {:ok, :pending_approval, String.t()}
          | {:error, {:unauthorized, term()}}
  def authorize_for_category(agent_id, category, query_opts \\ [], opts \\ []) do
    resource = "arbor://historian/query/#{category}"
    {trace_id, _opts} = Keyword.pop(opts, :trace_id)

    case Authorizer.authorize(agent_id, resource, :query,
           trace_id: trace_id,
           verify_identity: false
         ) do
      {:ok, :authorized} ->
        for_category(category, query_opts)

      {:ok, :pending_approval, proposal_id} ->
        {:ok, :pending_approval, proposal_id}

      {:error, reason} ->
        {:error, {:unauthorized, reason}}
    end
  end

  @doc """
  Query entries for a specific agent with authorization check.

  Verifies the agent has the `arbor://historian/query/agent` capability
  before querying. Agents may be allowed to query their own history with
  a more limited capability.

  ## Parameters

  - `caller_id` - The calling agent's ID for capability lookup
  - `target_agent_id` - The agent ID to query history for
  - `query_opts` - Additional query options
  - `opts` - Additional options, including optional `:trace_id` for correlation

  ## Returns

  - `{:ok, entries}` on success
  - `{:error, {:unauthorized, reason}}` if agent lacks the required capability
  - `{:ok, :pending_approval, proposal_id}` if escalation needed
  """
  @spec authorize_for_agent(String.t(), String.t(), keyword(), keyword()) ::
          {:ok, [map()]}
          | {:ok, :pending_approval, String.t()}
          | {:error, {:unauthorized, term()}}
  def authorize_for_agent(caller_id, target_agent_id, query_opts \\ [], opts \\ []) do
    resource = "arbor://historian/query/agent"
    {trace_id, _opts} = Keyword.pop(opts, :trace_id)

    case Authorizer.authorize(caller_id, resource, :query,
           trace_id: trace_id,
           verify_identity: false
         ) do
      {:ok, :authorized} ->
        for_agent(target_agent_id, query_opts)

      {:ok, :pending_approval, proposal_id} ->
        {:ok, :pending_approval, proposal_id}

      {:error, reason} ->
        {:error, {:unauthorized, reason}}
    end
  end

  @doc """
  Query recent entries with authorization check.

  Verifies the agent has the `arbor://historian/query/global` capability
  before reading the global stream.

  ## Parameters

  - `agent_id` - The agent's ID for capability lookup
  - `query_opts` - Query options for pagination, etc.
  - `opts` - Additional options, including optional `:trace_id` for correlation

  ## Returns

  - `{:ok, entries}` on success
  - `{:error, {:unauthorized, reason}}` if agent lacks the required capability
  - `{:ok, :pending_approval, proposal_id}` if escalation needed
  """
  @spec authorize_recent(String.t(), keyword(), keyword()) ::
          {:ok, [map()]}
          | {:ok, :pending_approval, String.t()}
          | {:error, {:unauthorized, term()}}
  def authorize_recent(agent_id, query_opts \\ [], opts \\ []) do
    resource = "arbor://historian/query/global"
    {trace_id, _opts} = Keyword.pop(opts, :trace_id)

    case Authorizer.authorize(agent_id, resource, :query,
           trace_id: trace_id,
           verify_identity: false
         ) do
      {:ok, :authorized} ->
        recent(query_opts)

      {:ok, :pending_approval, proposal_id} ->
        {:ok, :pending_approval, proposal_id}

      {:error, reason} ->
        {:error, {:unauthorized, reason}}
    end
  end

  # Extract stream name from query options for authorization
  defp extract_stream_from_query(query_opts) do
    cond do
      Keyword.has_key?(query_opts, :category) ->
        query_opts[:category] |> to_string()

      Keyword.has_key?(query_opts, :stream) ->
        query_opts[:stream] |> to_string()

      true ->
        "general"
    end
  end

  # ── Querying ──

  @doc "Read the global stream (all entries, newest last)."
  @spec recent(keyword()) :: {:ok, [QueryEngine.query_opts()]}
  defdelegate recent(opts \\ []), to: QueryEngine, as: :read_global

  @doc "Read entries for a specific agent."
  @spec for_agent(String.t(), keyword()) :: {:ok, [map()]}
  defdelegate for_agent(agent_id, opts \\ []), to: QueryEngine, as: :read_agent

  @doc "Read entries for a specific category."
  @spec for_category(atom(), keyword()) :: {:ok, [map()]}
  defdelegate for_category(category, opts \\ []), to: QueryEngine, as: :read_category

  @doc "Read entries for a specific session."
  @spec for_session(String.t(), keyword()) :: {:ok, [map()]}
  defdelegate for_session(session_id, opts \\ []), to: QueryEngine, as: :read_session

  @doc "Read entries for a specific correlation chain."
  @spec for_correlation(String.t(), keyword()) :: {:ok, [map()]}
  defdelegate for_correlation(correlation_id, opts \\ []), to: QueryEngine, as: :read_correlation

  @doc "Query with filters (category, type, source, from, to, limit, max_scan)."
  @spec query(keyword()) :: {:ok, [map()]} | {:error, term()}
  defdelegate query(opts \\ []), to: QueryEngine

  @doc "Find a history entry by its original signal ID."
  @spec find_by_signal_id(String.t(), keyword()) ::
          {:ok, map()} | {:error, :not_found | term()}
  defdelegate find_by_signal_id(signal_id, opts \\ []), to: QueryEngine

  # ── Aggregation ──

  @doc "Count entries for a category."
  @spec count_by_category(atom(), keyword()) :: non_neg_integer()
  defdelegate count_by_category(category, opts \\ []), to: Aggregator

  @doc "Count error/warning entries."
  @spec error_count(keyword()) :: non_neg_integer()
  defdelegate error_count(opts \\ []), to: Aggregator

  @doc "Get category distribution."
  @spec category_distribution(keyword()) :: map()
  defdelegate category_distribution(opts \\ []), to: Aggregator

  @doc "Get type distribution."
  @spec type_distribution(keyword()) :: map()
  defdelegate type_distribution(opts \\ []), to: Aggregator

  @doc "Get activity summary for an agent."
  @spec agent_activity(String.t(), keyword()) :: map()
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
  defdelegate reconstruct(span, opts \\ []), to: Timeline

  @doc "Get a timeline for a specific agent within a time range."
  @spec timeline_for_agent(String.t(), DateTime.t(), DateTime.t(), keyword()) :: {:ok, [map()]}
  defdelegate timeline_for_agent(agent_id, from, to, opts \\ []), to: Timeline, as: :for_agent

  @doc "Follow a causality chain from a signal ID."
  @spec causality_chain(String.t(), keyword()) :: {:ok, [map()]}
  defdelegate causality_chain(signal_id, opts \\ []), to: Timeline, as: :for_causality_chain

  @doc "Get a summary of a timeline span."
  @spec timeline_summary(Span.t(), keyword()) :: map()
  defdelegate timeline_summary(span, opts \\ []), to: Timeline, as: :summary

  # ── Taint Provenance ──

  @doc """
  Trace a taint chain backward from a signal/event.

  Starting from a signal_id or event, follows taint_propagated events
  backward via their source references to reconstruct the full provenance chain.

  Returns events ordered from oldest (origin) to newest (the queried event).

  ## Options

  - `:max_depth` — maximum chain depth (default 50)
  - `:event_log` — test injection for EventLog name

  ## Examples

      {:ok, chain} = Arbor.Historian.trace_taint("sig_abc123")
  """
  @spec trace_taint(String.t(), keyword()) :: {:ok, [map()]} | {:error, term()}
  defdelegate trace_taint(signal_id, opts \\ []), to: TaintQuery, as: :trace_backward

  @doc """
  Trace taint flow forward from a source signal.

  Starting from a source signal_id, finds all downstream taint_propagated
  events to show how taint spread through the system.

  ## Options

  - `:max_depth` — maximum chain depth (default 50)
  - `:event_log` — test injection for EventLog name

  ## Examples

      {:ok, downstream} = Arbor.Historian.taint_flow("sig_abc123")
  """
  @spec taint_flow(String.t(), keyword()) :: {:ok, [map()]} | {:error, term()}
  defdelegate taint_flow(source_signal_id, opts \\ []), to: TaintQuery, as: :trace_forward

  @doc """
  Query taint events filtered by level, agent, time range, etc.

  ## Options

  - `:taint_level` — filter by taint level (atom: :trusted, :derived, :untrusted, :hostile)
  - `:agent_id` — filter by agent
  - `:event_type` — filter by taint event type (:taint_blocked, :taint_propagated, :taint_reduced, :taint_audited)
  - `:from` / `:to` — time range
  - `:limit` — max results (default 100)
  - `:event_log` — test injection for EventLog name

  ## Examples

      {:ok, events} = Arbor.Historian.taint_events(agent_id: "agent_001", limit: 50)
  """
  @spec taint_events(keyword()) :: {:ok, [map()]} | {:error, term()}
  defdelegate taint_events(opts \\ []), to: TaintQuery, as: :query_taint_events

  @doc """
  Get a summary of taint activity for an agent.

  Returns counts by event type, most common taint levels, recent blocks, etc.

  ## Options

  - `:from` / `:to` — time range
  - `:event_log` — test injection for EventLog name

  ## Returns

  A map with:
  - `blocked_count` - Number of taint blocks
  - `propagated_count` - Number of taint propagations
  - `audited_count` - Number of audit-only events
  - `reduced_count` - Number of taint reductions
  - `total_count` - Total taint events
  - `taint_level_distribution` - Frequency map by taint level
  - `most_common_blocked_actions` - Top 5 blocked actions
  - `recent_blocks` - Last 5 blocked attempts

  ## Examples

      {:ok, summary} = Arbor.Historian.taint_summary("agent_001")
  """
  @spec taint_summary(String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  defdelegate taint_summary(agent_id, opts \\ []), to: TaintQuery

  # ── Stream Registry ──

  @doc "List all known stream IDs."
  @spec streams() :: [String.t()]
  def streams do
    StreamRegistry.list_streams()
  end

  @doc "Get metadata for a specific stream."
  @spec stream_info(String.t()) :: {:ok, map()} | {:error, :not_found}
  def stream_info(stream_id) do
    StreamRegistry.get_stream(stream_id)
  end

  @doc "Get all stream metadata."
  @spec all_streams() :: map()
  def all_streams do
    StreamRegistry.all_streams()
  end

  # ── Stats ──

  # ── Channel Queries ──

  @channel_event_types [
    :channel_created,
    :channel_member_invited,
    :channel_member_joined,
    :channel_member_left,
    :channel_member_revoked,
    :channel_key_rotated,
    :channel_destroyed
  ]

  @doc """
  Query all events for a specific channel.

  Returns events from the :security category that reference the given
  channel_id, ordered by timestamp.

  ## Options

  - `:from` — start time filter
  - `:to` — end time filter
  - `:limit` — maximum number of events
  - `:types` — filter to specific event types (e.g., [:channel_member_joined])
  """
  @spec channel_history(String.t(), keyword()) :: {:ok, [map()]}
  def channel_history(channel_id, opts \\ []) when is_binary(channel_id) do
    types = Keyword.get(opts, :types, @channel_event_types)

    query_opts =
      opts
      |> Keyword.put(:category, :security)
      |> Keyword.put(:types, types)

    case QueryEngine.query(query_opts) do
      {:ok, entries} ->
        filtered =
          entries
          |> Enum.filter(fn entry ->
            get_in(entry, [:data, :channel_id]) == channel_id ||
              get_in(entry, ["data", "channel_id"]) == channel_id
          end)
          |> Enum.sort_by(fn entry ->
            entry[:timestamp] || entry["timestamp"]
          end)

        {:ok, filtered}

      error ->
        error
    end
  end

  @doc """
  Reconstruct current channel membership from event history.

  Replays channel events to compute the current set of members.
  Returns a map with channel metadata and member list.

  ## Returns

  ```
  %{
    channel_id: "chan_abc123",
    members: ["agent_001", "agent_002"],
    creator_id: "agent_001",
    created_at: ~U[2026-01-15 10:00:00Z],
    key_version: 3,
    destroyed: false
  }
  ```
  """
  @spec channel_membership(String.t(), keyword()) :: {:ok, map()} | {:error, :not_found}
  def channel_membership(channel_id, opts \\ []) when is_binary(channel_id) do
    case channel_history(channel_id, opts) do
      {:ok, []} ->
        {:error, :not_found}

      {:ok, events} ->
        membership = reconstruct_membership(channel_id, events)
        {:ok, membership}

      error ->
        error
    end
  end

  @doc """
  Query all channels an agent has been part of.

  Returns a list of channel IDs with the agent's membership status.

  ## Returns

  ```
  [
    %{channel_id: "chan_abc", status: :member, joined_at: ~U[...], left_at: nil},
    %{channel_id: "chan_def", status: :left, joined_at: ~U[...], left_at: ~U[...]}
  ]
  ```
  """
  @spec agent_channels(String.t(), keyword()) :: {:ok, [map()]}
  def agent_channels(agent_id, opts \\ []) when is_binary(agent_id) do
    # Query all channel events in :security category
    query_opts =
      opts
      |> Keyword.put(:category, :security)
      |> Keyword.put(:types, @channel_event_types)

    case QueryEngine.query(query_opts) do
      {:ok, entries} ->
        channels =
          entries
          |> Enum.filter(&event_involves_agent?(&1, agent_id))
          |> Enum.group_by(fn entry ->
            data = entry[:data] || entry["data"] || %{}
            data[:channel_id] || data["channel_id"]
          end)
          |> Enum.map(fn {channel_id, channel_events} ->
            compute_agent_channel_status(agent_id, channel_id, channel_events)
          end)
          |> Enum.reject(&is_nil/1)

        {:ok, channels}

      error ->
        error
    end
  end

  defp event_involves_agent?(entry, agent_id) do
    data = entry[:data] || entry["data"] || %{}

    data_agent_id = data[:agent_id] || data["agent_id"]
    inviter_id = data[:inviter_id] || data["inviter_id"]
    revoked_by = data[:revoked_by] || data["revoked_by"]

    data_agent_id == agent_id ||
      inviter_id == agent_id ||
      revoked_by == agent_id
  end

  defp reconstruct_membership(channel_id, events) do
    initial = %{
      channel_id: channel_id,
      members: MapSet.new(),
      creator_id: nil,
      created_at: nil,
      key_version: 1,
      destroyed: false
    }

    Enum.reduce(events, initial, fn event, acc ->
      type = get_event_type(event)
      apply_membership_event(type, event, acc)
    end)
    |> Map.update!(:members, &MapSet.to_list/1)
  end

  defp apply_membership_event(:channel_created, event, acc) do
    {_data, agent_id} = extract_event_data(event)
    timestamp = event[:timestamp] || event["timestamp"]

    %{
      acc
      | members: MapSet.put(acc.members, agent_id),
        creator_id: agent_id,
        created_at: timestamp
    }
  end

  defp apply_membership_event(:channel_member_joined, event, acc) do
    {_data, agent_id} = extract_event_data(event)
    %{acc | members: MapSet.put(acc.members, agent_id)}
  end

  defp apply_membership_event(:channel_member_left, event, acc) do
    {_data, agent_id} = extract_event_data(event)
    %{acc | members: MapSet.delete(acc.members, agent_id)}
  end

  defp apply_membership_event(:channel_member_revoked, event, acc) do
    {_data, agent_id} = extract_event_data(event)
    %{acc | members: MapSet.delete(acc.members, agent_id)}
  end

  defp apply_membership_event(:channel_key_rotated, event, acc) do
    {data, _agent_id} = extract_event_data(event)
    new_version = data[:new_version] || data["new_version"] || acc.key_version + 1
    %{acc | key_version: new_version}
  end

  defp apply_membership_event(:channel_destroyed, _event, acc) do
    %{acc | destroyed: true, members: MapSet.new()}
  end

  defp apply_membership_event(_type, _event, acc), do: acc

  defp extract_event_data(event) do
    data = event[:data] || event["data"] || %{}
    agent_id = data[:agent_id] || data["agent_id"]
    {data, agent_id}
  end

  defp get_event_type(event) do
    type = event[:type] || event["type"]

    cond do
      is_atom(type) -> type
      is_binary(type) -> String.to_existing_atom(type)
      true -> nil
    end
  rescue
    ArgumentError -> nil
  end

  defp compute_agent_channel_status(agent_id, channel_id, events) do
    sorted = Enum.sort_by(events, fn e -> e[:timestamp] || e["timestamp"] end)

    initial = %{
      channel_id: channel_id,
      status: nil,
      joined_at: nil,
      left_at: nil
    }

    Enum.reduce(sorted, initial, fn event, acc ->
      type = get_event_type(event)
      data = event[:data] || event["data"] || %{}
      event_agent_id = data[:agent_id] || data["agent_id"]
      timestamp = event[:timestamp] || event["timestamp"]

      apply_channel_status_event(type, event_agent_id, agent_id, timestamp, acc)
    end)
    |> case do
      %{status: nil} -> nil
      result -> result
    end
  end

  defp apply_channel_status_event(:channel_created, agent_id, agent_id, timestamp, acc) do
    %{acc | status: :member, joined_at: timestamp}
  end

  defp apply_channel_status_event(:channel_member_joined, agent_id, agent_id, timestamp, acc) do
    %{acc | status: :member, joined_at: timestamp}
  end

  defp apply_channel_status_event(:channel_member_left, agent_id, agent_id, timestamp, acc) do
    %{acc | status: :left, left_at: timestamp}
  end

  defp apply_channel_status_event(:channel_member_revoked, agent_id, agent_id, timestamp, acc) do
    %{acc | status: :revoked, left_at: timestamp}
  end

  defp apply_channel_status_event(:channel_destroyed, _event_agent_id, _agent_id, timestamp, acc) do
    if acc.status == :member do
      %{acc | status: :channel_destroyed, left_at: timestamp}
    else
      acc
    end
  end

  defp apply_channel_status_event(_type, _event_agent_id, _agent_id, _timestamp, acc), do: acc

  # ── Stats ──

  @doc "Get overall historian statistics."
  @spec stats() :: map()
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

  When the durable target is ready, this appends in-process and returns
  only after that append is observed. `{:ok, _}` from the durable backend
  means the event is already readable on that target. A ready durable
  append that fails or raises returns `{:error, :persist_failed}`. Missing
  or invalid durable targets log a bounded gap and still return `:ok`
  after the hot append.

  The durable write is `Arbor.Persistence.EventLog.Client.append/5`. It applies
  the EventLog operation deadline (default 5s). That wait is the back-pressure
  seam. This path does not spawn a waiter or consult
  `:durable_task_starter`.
  """
  @spec persist_durable_event(String.t(), term(), map(), keyword()) ::
          :ok | {:error, :persist_failed}
  def persist_durable_event(stream_id, event_type, data, opts \\ []),
    do: DurableSignalSink.persist(stream_id, event_type, data, opts)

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

  @doc "Persist a bounded source-owned invocation event; acknowledge only exact durable content."
  def persist_security_invocation(event),
    do: Arbor.Historian.SecurityInvocationSink.persist(event)

  @doc "Read durable invocation evidence; a missing terminal outcome is indeterminate."
  def security_invocation(id), do: Arbor.Historian.SecurityInvocationSink.read(id)

  @doc "Read source-owned invocation audit target identity; volatile backends are refused."
  def security_audit_identity, do: Arbor.Historian.SecurityInvocationSink.identity()

  # ============================================================================
  # Complete history stream content (VP-05D2C3I0C4C)
  # ============================================================================

  @doc """
  Delete one exact complete-history stream's content from durable authority and
  evict its hot projection.

  Short facade for `delete_complete_history_stream_content/2`. Callers pass only
  a stream id and optional `:timeout_ms` (default 5000 ms, bound `1..60_000`).
  One outer monotonic deadline is captured; durable purge, durable absence
  verification, and hot eviction each receive only remaining budget (never
  reminted). Returns `:ok` only after durable absence is proven and the hot
  projection acknowledges exact-stream eviction. Partial or uncertain outcomes
  report `{:error, {:delete_incomplete, stream_id, stage, proven_progress}}`.
  Security authority-mutation and invocation audit streams are append-only here:
  deleting `security:authority_mutation:` or `security:invocation:` streams returns
  `{:error, :delete_not_supported}` before contacting either store. Read-only
  absence checks remain supported.
  """
  @spec delete_stream_content(String.t(), keyword()) ::
          Arbor.Contracts.API.Historian.stream_content_delete_result()
  def delete_stream_content(stream_id, opts \\ []),
    do: delete_complete_history_stream_content(stream_id, opts)

  @doc """
  Prove whether one exact complete-history stream's durable content is absent.

  Short facade for `check_complete_history_stream_content_absent/2`. Read-only.
  Uses one outer deadline from optional `:timeout_ms` (default 5000 ms, bound
  `1..60_000`) and one remaining-budget observation of the Config-owned durable
  authority. The replaceable hot projection is never consulted.
  """
  @spec stream_content_absent?(String.t(), keyword()) ::
          Arbor.Contracts.API.Historian.stream_content_absence_result()
  def stream_content_absent?(stream_id, opts \\ []),
    do: check_complete_history_stream_content_absent(stream_id, opts)

  @impl Arbor.Contracts.API.Historian
  @spec delete_complete_history_stream_content(String.t(), keyword()) ::
          Arbor.Contracts.API.Historian.stream_content_delete_result()
  def delete_complete_history_stream_content(stream_id, opts),
    do: StreamContent.delete(stream_id, opts)

  @impl Arbor.Contracts.API.Historian
  @spec check_complete_history_stream_content_absent(String.t(), keyword()) ::
          Arbor.Contracts.API.Historian.stream_content_absence_result()
  def check_complete_history_stream_content_absent(stream_id, opts),
    do: StreamContent.absent?(stream_id, opts)

  # ============================================================================
  # Contract Callbacks (Arbor.Contracts.API.Historian)
  # ============================================================================

  # -- Querying --

  @impl Arbor.Contracts.API.Historian
  def read_recent_history_entries(opts), do: QueryEngine.read_global(opts)

  @impl Arbor.Contracts.API.Historian
  def read_history_entries_for_agent(agent_id, opts),
    do: QueryEngine.read_agent(agent_id, opts)

  @impl Arbor.Contracts.API.Historian
  def read_history_entries_for_category(category, opts),
    do: QueryEngine.read_category(category, opts)

  @impl Arbor.Contracts.API.Historian
  def read_history_entries_for_session(session_id, opts),
    do: QueryEngine.read_session(session_id, opts)

  @impl Arbor.Contracts.API.Historian
  def read_history_entries_for_correlation(correlation_id, opts),
    do: QueryEngine.read_correlation(correlation_id, opts)

  @impl Arbor.Contracts.API.Historian
  def query_history_entries_with_filters(opts), do: QueryEngine.query(opts)

  @impl Arbor.Contracts.API.Historian
  def find_history_entry_by_signal_id(signal_id, opts),
    do: QueryEngine.find_by_signal_id(signal_id, opts)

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

  # -- Aggregation (optional) --

  @impl Arbor.Contracts.API.Historian
  def count_history_entries_by_category(category, opts),
    do: Aggregator.count_by_category(category, opts)

  @impl Arbor.Contracts.API.Historian
  def count_error_history_entries(opts), do: Aggregator.error_count(opts)

  @impl Arbor.Contracts.API.Historian
  def read_category_distribution(opts), do: Aggregator.category_distribution(opts)

  @impl Arbor.Contracts.API.Historian
  def read_type_distribution(opts), do: Aggregator.type_distribution(opts)

  @impl Arbor.Contracts.API.Historian
  def read_agent_activity_summary(agent_id, opts),
    do: Aggregator.agent_activity(agent_id, opts)

  # -- Timeline (optional) --

  @impl Arbor.Contracts.API.Historian
  def reconstruct_timeline_for_span(span, opts), do: Timeline.reconstruct(span, opts)

  @impl Arbor.Contracts.API.Historian
  def read_timeline_for_agent(agent_id, from, to, opts),
    do: Timeline.for_agent(agent_id, from, to, opts)

  @impl Arbor.Contracts.API.Historian
  def read_causality_chain_for_signal(signal_id, opts),
    do: Timeline.for_causality_chain(signal_id, opts)

  @impl Arbor.Contracts.API.Historian
  def read_timeline_summary_for_span(span, opts), do: Timeline.summary(span, opts)

  # -- Streams (optional) --

  @impl Arbor.Contracts.API.Historian
  def list_all_stream_ids, do: StreamRegistry.list_streams()

  @impl Arbor.Contracts.API.Historian
  def read_stream_info_by_id(stream_id), do: StreamRegistry.get_stream(stream_id)

  @impl Arbor.Contracts.API.Historian
  def read_all_streams_metadata, do: StreamRegistry.all_streams()

  @impl Arbor.Contracts.API.Historian
  def read_historian_stats, do: stats()

  # ── Cross-Node Queries (Distributed Pipeline Durability) ──

  @doc """
  Query history entries across all cluster nodes.

  In shared-Postgres mode, the local query already covers all nodes (same DB).
  In ETS-only mode, queries each peer node via RPC and merges results.

  Options are the same as `recent/1` plus:
  - `:timeout` — per-node RPC timeout in ms (default: 5000)
  """
  def cluster_recent(opts \\ []) do
    timeout = Keyword.get(opts, :timeout, 5_000)
    query_opts = Keyword.delete(opts, :timeout)

    # Local results
    local =
      case recent(query_opts) do
        {:ok, entries} -> entries
        _ -> []
      end

    # Query peer nodes in parallel
    tasks =
      Node.list()
      |> Enum.map(fn node ->
        Task.async(fn ->
          try do
            case :erpc.call(node, __MODULE__, :recent, [query_opts], timeout) do
              {:ok, entries} -> entries
              _ -> []
            end
          catch
            _, _ -> []
          end
        end)
      end)

    remote =
      Task.yield_many(tasks, timeout + 1_000)
      |> Enum.flat_map(fn
        {_task, {:ok, entries}} ->
          entries

        {task, nil} ->
          Task.shutdown(task, :brutal_kill)
          []

        _ ->
          []
      end)

    # Merge and deduplicate by event ID, sort by timestamp descending
    merged =
      (local ++ remote)
      |> Enum.uniq_by(fn entry ->
        Map.get(entry, :id) || Map.get(entry, "id") || :rand.uniform(1_000_000)
      end)
      |> Enum.sort_by(
        fn entry ->
          Map.get(entry, :timestamp) || Map.get(entry, "timestamp")
        end,
        {:desc, DateTime}
      )

    limit = Keyword.get(opts, :limit, 50)
    {:ok, Enum.take(merged, limit)}
  end

  @doc """
  Query pipeline-specific events across the cluster.

  Looks up events in the `orchestrator:pipeline:{run_id}` stream.
  In shared-Postgres mode, works locally. In ETS-only, queries peers.
  """
  def cluster_pipeline_events(run_id, opts \\ []) do
    stream_id = "orchestrator:pipeline:#{run_id}"
    timeout = Keyword.get(opts, :timeout, 5_000)

    # Try local first
    local =
      case QueryEngine.read_stream(stream_id, opts) do
        {:ok, entries} -> entries
        _ -> []
      end

    if local != [] do
      {:ok, local}
    else
      # Query peers for this pipeline's events
      results =
        Node.list()
        |> Enum.find_value(fn node ->
          try do
            case :erpc.call(
                   node,
                   Arbor.Historian.QueryEngine,
                   :read_stream,
                   [stream_id, opts],
                   timeout
                 ) do
              {:ok, entries} when entries != [] -> entries
              _ -> nil
            end
          catch
            _, _ -> nil
          end
        end)

      {:ok, results || []}
    end
  end
end
