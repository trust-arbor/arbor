defmodule Arbor.Actions.Historian do
  @moduledoc """
  Historian query operations as Jido actions.

  This module provides Jido-compatible actions for querying the event log,
  tracing causality chains, and reconstructing historical state. Actions
  wrap the `Arbor.Historian` facade and provide proper observability.

  ## Actions

  | Action | Description |
  |--------|-------------|
  | `QueryEvents` | Query the event log with filters |
  | `CausalityTree` | Build a causal chain from an event |
  | `ReconstructState` | Reconstruct system state at a point in time |

  ## Examples

      # Query recent events
      {:ok, result} = Arbor.Actions.Historian.QueryEvents.run(
        %{category: "agent", limit: 50},
        %{}
      )
      result.events  # => [%{...}, ...]

      # Trace causality
      {:ok, result} = Arbor.Actions.Historian.CausalityTree.run(
        %{event_id: "evt_123"},
        %{}
      )
      result.tree  # => nested cause/effect structure

  ## Authorization

  With `arbor://historian/query` an agent can call the actions above and read its
  own stream. Everything else needs a capability below that address, as listed in
  `Arbor.Historian.authorize_query/3`. The actions return no event that this query
  would refuse to the same agent:

  - `ReconstructState` needs the capability for the stream that it reads.
  - `CausalityTree` needs `arbor://historian/query/general`, because a chain crosses
    streams. Events of the `security` category are left out without
    `arbor://historian/query/security`.

  A call without an agent comes from the trusted host and is not checked.
  """

  defmodule QueryEvents do
    alias Arbor.Actions.Observations, as: ActionObservations

    @moduledoc """
    Query the event log through an action.

    Wraps `Arbor.Historian.query/1` as a Jido action for consistent
    execution and LLM tool schema generation.

    ## Parameters

    | Name | Type | Required | Description |
    |------|------|----------|-------------|
    | `stream` | string | no | Stream ID to query |
    | `category` | string | no | Event category filter (e.g., "agent", "security") |
    | `type` | string | no | Event type filter |
    | `source` | string | no | Event source filter |
    | `from` | string | no | Start time (ISO8601), a time without a zone is UTC |
    | `to` | string | no | End time (ISO8601), a day means its beginning |
    | `limit` | integer | no | Maximum events to return (default: 100) |

    A filter that is not understood is an error. Without it the answer would hold other
    events than the caller asked for.

    ## Returns

    - `events` - List of matching events
    - `count` - Number of events returned
    """

    use Jido.Action,
      name: "historian_query_events",
      description: "Query the event log with optional filters",
      category: "historian",
      tags: ["historian", "events", "query", "audit"],
      schema: [
        stream: [
          type: :string,
          doc: "Stream ID to query"
        ],
        category: [
          type: :string,
          doc: "Event category filter (e.g., 'agent', 'security', 'shell')"
        ],
        type: [
          type: :string,
          doc: "Event type filter"
        ],
        source: [
          type: :string,
          doc: "Event source filter"
        ],
        from: [
          type: :string,
          doc: "Start time in ISO8601 format, UTC without a zone"
        ],
        to: [
          type: :string,
          doc: "End time in ISO8601 format, UTC without a zone"
        ],
        limit: [
          type: :integer,
          default: 100,
          doc: "Maximum number of events to return"
        ]
      ]

    alias Arbor.Actions
    alias Arbor.Common.SafeAtom

    def taint_roles do
      %{
        stream: :control,
        category: :control,
        type: :control,
        source: :control,
        from: :data,
        to: :data,
        limit: :data
      }
    end

    # The agent's own event stream, when the caller is an agent and asked for
    # nothing else. The default used to be the global "general" stream, which
    # an agent never holds a grant for — so "show me my recent events" failed
    # authorization instead of reading the agent's own history (2026-08-25).
    @doc false
    def self_scoped_resource(params, context) do
      case context[:agent_id] do
        id when is_binary(id) ->
          if is_nil(params[:stream]) and is_nil(params[:category]) do
            "arbor://historian/query/" <> Arbor.Historian.agent_stream_id(id)
          end

        _ ->
          nil
      end
    end

    @impl true
    @spec run(map(), map()) :: {:ok, map()} | {:error, term()}
    def run(params, context) do
      ActionObservations.emit_started(__MODULE__, sanitize_params(params))

      case query(params, context) do
        {:ok, events} ->
          result = %{
            events: events,
            count: length(events)
          }

          ActionObservations.emit_completed(__MODULE__, %{count: length(events)})
          {:ok, result}

        {:ok, :pending_approval, proposal_id} ->
          {:ok, %{status: "pending_approval", proposal_id: proposal_id}}

        {:error, {:unauthorized, _} = reason} ->
          ActionObservations.emit_failed(__MODULE__, reason)
          {:error, format_error(reason)}

        {:error, reason} ->
          ActionObservations.emit_failed(__MODULE__, reason)
          {:error, format_error(reason)}
      end
    end

    defp query(params, context) do
      with {:ok, opts} <- build_opts(params) do
        opts = default_to_self_stream(opts, context)

        if context[:agent_id],
          do:
            Arbor.Historian.authorize_query(
              context[:agent_id],
              opts,
              Actions.auth_scope(context)
            ),
          else: Arbor.Historian.query(opts)
      end
    end

    defp default_to_self_stream(opts, context) do
      case context[:agent_id] do
        id when is_binary(id) ->
          if Keyword.has_key?(opts, :stream) or Keyword.has_key?(opts, :category) do
            opts
          else
            Keyword.put(opts, :stream, Arbor.Historian.agent_stream_id(id))
          end

        _ ->
          opts
      end
    end

    defp build_opts(params) do
      filters = [:stream, :category, :type, :source, :from, :to, :limit]

      Enum.reduce_while(filters, {:ok, []}, fn key, {:ok, opts} ->
        case filter(key, params[key], opts) do
          {:ok, nil} -> {:cont, {:ok, opts}}
          {:ok, value} -> {:cont, {:ok, [{key, value} | opts]}}
          :error -> {:halt, {:error, {:unknown_filter, key, params[key]}}}
        end
      end)
    end

    defp filter(_key, nil, _opts), do: {:ok, nil}

    # Names are atoms here, and this node has those of the modules that it has loaded.
    # Only the types of security events are compared as text.
    defp filter(key, value, opts) when key in [:category, :type] and is_binary(value) do
      case SafeAtom.to_existing(value) do
        {:ok, name} -> {:ok, name}
        _ when key == :type -> if opts[:category] == :security, do: {:ok, value}, else: :error
        _ -> :error
      end
    end

    defp filter(key, value, _opts) when key in [:from, :to] and is_binary(value) do
      Enum.find_value(["", "Z", "T00:00:00Z"], :error, fn rest ->
        case DateTime.from_iso8601(value <> rest) do
          {:ok, time, _offset} -> {:ok, time}
          _ -> nil
        end
      end)
    end

    defp filter(_key, value, _opts), do: {:ok, value}

    defp sanitize_params(params) do
      Map.take(params, [:category, :type, :limit])
    end

    defp format_error({:unauthorized, reason}), do: "Unauthorized: #{inspect(reason)}"

    defp format_error({:unknown_filter, key, value}) when key in [:from, :to],
      do: "#{key} is not a time: #{inspect(value)}. Write it like 2026-12-24T08:00:00Z."

    defp format_error({:unknown_filter, key, value}),
      do: "No event #{key} #{inspect(value)} is known here, so nothing was searched."

    defp format_error(reason), do: "Query failed: #{inspect(reason)}"
  end

  defmodule CausalityTree do
    alias Arbor.Actions.Observations, as: ActionObservations

    @moduledoc """
    Build a causal chain from an event backward.

    Traces cause-effect chains through correlation IDs to help with
    root cause analysis and debugging.

    ## Parameters

    | Name | Type | Required | Description |
    |------|------|----------|-------------|
    | `event_id` | string | yes | The event ID to trace from |
    | `max_depth` | integer | no | Maximum chain depth (default: 10) |

    ## Returns

    - `root_event` - The starting event
    - `chain` - List of causally-related events (newest first)
    - `depth` - Actual depth of the chain
    """

    use Jido.Action,
      name: "historian_causality_tree",
      description: "Build a causal chain from an event for root cause analysis",
      category: "historian",
      tags: ["historian", "causality", "debug", "trace"],
      schema: [
        event_id: [
          type: :string,
          required: true,
          doc: "The event ID (signal ID) to trace from"
        ],
        max_depth: [
          type: :integer,
          default: 10,
          doc: "Maximum depth to trace (default: 10)"
        ]
      ]

    alias Arbor.Actions

    def taint_roles do
      %{event_id: :control, max_depth: :data}
    end

    @impl true
    @spec run(map(), map()) :: {:ok, map()} | {:error, term()}
    def run(%{event_id: event_id} = params, context) do
      max_depth = params[:max_depth] || 10

      ActionObservations.emit_started(__MODULE__, %{
        event_id: event_id,
        max_depth: max_depth
      })

      # Use causality_chain from Historian.Timeline
      opts = [max_depth: max_depth]

      case causality_chain(event_id, opts, context) do
        {:ok, []} ->
          # No chain found - event exists but has no causal relationships
          result = %{
            root_event: nil,
            chain: [],
            depth: 0
          }

          ActionObservations.emit_completed(__MODULE__, %{depth: 0})
          {:ok, result}

        {:ok, chain} when is_list(chain) ->
          result = %{
            root_event: List.last(chain),
            chain: chain,
            depth: length(chain)
          }

          ActionObservations.emit_completed(__MODULE__, %{depth: result.depth})
          {:ok, result}

        {:ok, :pending_approval, proposal_id} ->
          {:ok, %{status: "pending_approval", proposal_id: proposal_id}}

        {:error, reason} ->
          ActionObservations.emit_failed(__MODULE__, reason)
          {:error, format_error(reason)}
      end
    end

    defp causality_chain(event_id, opts, context) do
      if context[:agent_id] do
        Arbor.Historian.authorize_causality_chain(
          context[:agent_id],
          event_id,
          opts,
          Actions.auth_scope(context)
        )
      else
        Arbor.Historian.causality_chain(event_id, opts)
      end
    end

    defp format_error(:not_found), do: "Event not found"
    defp format_error({:unauthorized, reason}), do: "Unauthorized: #{inspect(reason)}"
    defp format_error(reason), do: "Causality trace failed: #{inspect(reason)}"
  end

  defmodule ReconstructState do
    alias Arbor.Actions.Observations, as: ActionObservations

    @moduledoc """
    Reconstruct system state at a point in time.

    Uses event sourcing replay to reconstruct what the system state
    looked like at a specific timestamp. Useful for debugging and
    understanding "what did the system look like when this failed?"

    An agent gets an error for a stream with more than 10,000 events, because a
    part of them would give a wrong state.

    ## Parameters

    | Name | Type | Required | Description |
    |------|------|----------|-------------|
    | `stream` | string | yes | Stream to reconstruct (e.g., "agent:agent_001") |
    | `as_of` | string | yes | Timestamp to reconstruct to (ISO8601) |
    | `include_events` | boolean | no | Include the events in the response (default: false) |

    ## Returns

    - `state` - Reconstructed state map
    - `event_count` - Number of events processed
    - `events` - List of events (if include_events was true)
    - `as_of` - The timestamp reconstructed to
    """

    use Jido.Action,
      name: "historian_reconstruct_state",
      description: "Reconstruct system state at a point in time via event replay",
      category: "historian",
      tags: ["historian", "state", "replay", "debug"],
      schema: [
        stream: [
          type: :string,
          required: true,
          doc: "Stream to reconstruct (e.g., 'agent:agent_001')"
        ],
        as_of: [
          type: :string,
          required: true,
          doc: "Timestamp to reconstruct to (ISO8601 format)"
        ],
        include_events: [
          type: :boolean,
          default: false,
          doc: "Include the events used in reconstruction"
        ]
      ]

    alias Arbor.Actions

    def taint_roles do
      %{stream: :control, as_of: :data, include_events: :data}
    end

    # The parent address opens the agent's own stream. A rule that blocks this
    # stream has to be looked up under the address of the stream.
    @doc false
    def self_scoped_resource(%{stream: stream}, %{agent_id: agent_id}) when is_binary(agent_id) do
      if stream == Arbor.Historian.agent_stream_id(agent_id),
        do: "arbor://historian/query/" <> stream
    end

    def self_scoped_resource(_params, _context), do: nil

    @impl true
    @spec run(map(), map()) :: {:ok, map()} | {:error, term()}
    def run(%{stream: stream, as_of: as_of_str} = params, context) do
      include_events = params[:include_events] || false

      ActionObservations.emit_started(__MODULE__, %{stream: stream})

      with {:ok, as_of} <- parse_datetime(as_of_str),
           {:ok, events} <- fetch_events_up_to(stream, as_of, context) do
        state = reconstruct_from_events(events)

        result = %{
          state: state,
          event_count: length(events),
          as_of: DateTime.to_iso8601(as_of)
        }

        result = if include_events, do: Map.put(result, :events, events), else: result

        ActionObservations.emit_completed(__MODULE__, %{
          stream: stream,
          event_count: length(events)
        })

        {:ok, result}
      else
        {:ok, :pending_approval, proposal_id} ->
          {:ok, %{status: "pending_approval", proposal_id: proposal_id}}

        {:error, reason} ->
          ActionObservations.emit_failed(__MODULE__, reason)
          {:error, format_error(reason)}
      end
    end

    defp parse_datetime(str) when is_binary(str) do
      case DateTime.from_iso8601(str) do
        {:ok, dt, _offset} -> {:ok, dt}
        _ -> {:error, "Invalid datetime format: #{str}"}
      end
    end

    defp parse_datetime(%DateTime{} = dt), do: {:ok, dt}

    defp fetch_events_up_to(stream, as_of, %{agent_id: agent_id} = context)
         when not is_nil(agent_id) do
      opts = [stream: stream, to: as_of]
      scope = Actions.auth_scope(context)

      with {:ok, events} <- Arbor.Historian.authorize_query(agent_id, opts, scope),
           do: {:ok, Enum.sort_by(events, & &1.timestamp, DateTime)}
    end

    defp fetch_events_up_to(stream, as_of, _context) do
      # Create a span from epoch to as_of
      epoch = ~U[1970-01-01 00:00:00Z]
      span = Arbor.Historian.span(from: epoch, to: as_of, streams: [stream])

      case Arbor.Historian.reconstruct(span) do
        {:ok, events} -> {:ok, events}
        error -> error
      end
    end

    defp reconstruct_from_events(events) do
      # Aggregate events into a state map
      # This is a simple implementation - real state reconstruction
      # would depend on the stream type and event schemas
      events
      |> Enum.reduce(%{}, fn event, acc ->
        # Extract key data from each event
        update = %{
          last_event_id: Map.get(event, :id) || Map.get(event, :signal_id),
          last_event_type: Map.get(event, :type),
          last_event_at: Map.get(event, :timestamp) || Map.get(event, :occurred_at)
        }

        # Merge metadata if present
        metadata = Map.get(event, :metadata, %{})

        acc
        |> Map.merge(update)
        |> Map.update(:event_types, [event.type], &[event.type | &1])
        |> Map.update(:metadata_keys, Map.keys(metadata), fn keys ->
          Enum.uniq(keys ++ Map.keys(metadata))
        end)
      end)
    end

    defp format_error({:unauthorized, reason}), do: "Unauthorized: #{inspect(reason)}"
    defp format_error(reason), do: "State reconstruction failed: #{inspect(reason)}"
  end

  defmodule TaintTrace do
    alias Arbor.Actions.Observations, as: ActionObservations

    @moduledoc """
    Query taint chains through the historian.

    Provides agent-accessible taint provenance queries for tracing how tainted
    data flows through the system.

    ## Query Types

    | Type | Description |
    |------|-------------|
    | `:trace_backward` | Follow taint chain backward from a signal to its origin |
    | `:trace_forward` | Follow taint flow forward to see downstream effects |
    | `:events` | Query filtered taint events |
    | `:summary` | Get aggregated taint activity summary for an agent |

    ## Examples

        # Trace backward from an event
        {:ok, result} = Arbor.Actions.Historian.TaintTrace.run(
          %{query_type: :trace_backward, signal_id: "sig_123"},
          %{}
        )

        # Get taint summary for an agent
        {:ok, result} = Arbor.Actions.Historian.TaintTrace.run(
          %{query_type: :summary, agent_id: "agent_001"},
          %{}
        )

    ## Authorization

    Capability URI: `arbor://historian/query`
    Queries access the security stream, which may require additional capabilities.
    """

    use Jido.Action,
      name: "historian_taint_trace",
      description: "Trace taint provenance chains through the security event log",
      category: "historian",
      tags: ["historian", "security", "taint", "provenance", "trace"],
      schema: [
        query_type: [
          type: {:in, [:trace_backward, :trace_forward, :events, :summary]},
          required: true,
          doc: "Type of taint query: trace_backward, trace_forward, events, or summary"
        ],
        signal_id: [
          type: :string,
          doc: "Signal ID for trace_backward/trace_forward queries"
        ],
        agent_id: [
          type: :string,
          doc: "Agent ID for summary queries or filtering events"
        ],
        taint_level: [
          type: :atom,
          doc: "Filter by taint level (trusted, derived, untrusted, hostile)"
        ],
        event_type: [
          type: :atom,
          doc: "Filter by taint event type (taint_blocked, taint_propagated, etc.)"
        ],
        limit: [
          type: :integer,
          default: 100,
          doc: "Maximum number of results to return"
        ]
      ]

    alias Arbor.Actions

    def taint_roles do
      %{
        query_type: :control,
        signal_id: :control,
        agent_id: :control,
        taint_level: :control,
        event_type: :control,
        limit: :data
      }
    end

    @impl true
    @spec run(map(), map()) :: {:ok, map()} | {:error, term()}
    def run(params, _context) do
      ActionObservations.emit_started(__MODULE__, sanitize_params(params))

      result =
        case params.query_type do
          :trace_backward ->
            with {:ok, signal_id} <- require_param(params, :signal_id) do
              Arbor.Historian.Taint.trace(signal_id, build_opts(params))
            end

          :trace_forward ->
            with {:ok, signal_id} <- require_param(params, :signal_id) do
              Arbor.Historian.Taint.flow(signal_id, build_opts(params))
            end

          :events ->
            Arbor.Historian.Taint.events(build_opts(params))

          :summary ->
            with {:ok, agent_id} <- require_param(params, :agent_id) do
              Arbor.Historian.Taint.summary(agent_id, build_opts(params))
            end
        end

      case result do
        {:ok, data} ->
          ActionObservations.emit_completed(__MODULE__, %{
            query_type: params.query_type,
            count: result_count(data)
          })

          {:ok, wrap_result(params.query_type, data)}

        {:error, reason} ->
          ActionObservations.emit_failed(__MODULE__, reason)
          {:error, format_error(reason)}
      end
    end

    defp require_param(params, key) do
      case Map.get(params, key) do
        nil -> {:error, {:missing_param, key}}
        "" -> {:error, {:missing_param, key}}
        value -> {:ok, value}
      end
    end

    defp build_opts(params) do
      []
      |> maybe_add(:taint_level, Map.get(params, :taint_level))
      |> maybe_add(:agent_id, Map.get(params, :agent_id))
      |> maybe_add(:event_type, Map.get(params, :event_type))
      |> maybe_add(:limit, Map.get(params, :limit))
    end

    defp maybe_add(opts, _key, nil), do: opts
    defp maybe_add(opts, key, value), do: Keyword.put(opts, key, value)

    defp result_count(data) when is_list(data), do: length(data)
    defp result_count(data) when is_map(data), do: 1
    defp result_count(_), do: 0

    defp wrap_result(:trace_backward, chain) do
      %{chain: chain, depth: length(chain)}
    end

    defp wrap_result(:trace_forward, chain) do
      %{chain: chain, depth: length(chain)}
    end

    defp wrap_result(:events, events) do
      %{events: events, count: length(events)}
    end

    defp wrap_result(:summary, summary) do
      summary
    end

    defp sanitize_params(params) do
      Map.take(params, [:query_type, :signal_id, :agent_id, :taint_level, :event_type, :limit])
    end

    defp format_error({:missing_param, key}), do: "Missing required parameter: #{key}"
    defp format_error({:unauthorized, reason}), do: "Unauthorized: #{inspect(reason)}"

    defp format_error(:taint_history_unavailable) do
      "Taint cannot be traced here, which does not mean that there was none. " <>
        "historian_query_events finds blocked and reduced taint with category security " <>
        "and type taint_blocked or taint_reduced."
    end

    defp format_error(reason), do: "Taint trace failed: #{inspect(reason)}"
  end
end
