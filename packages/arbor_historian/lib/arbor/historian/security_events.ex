defmodule Arbor.Historian.SecurityEvents do
  @moduledoc false
  # The only writer and the only reader of the sealed security streams.
  #
  # Everything about an event is sealed, its type and its principal included. Outside
  # stand only a stream, a random ID and the time, which the log needs. All three are
  # bound into the seal: a record that was copied to another place does not open.
  #
  # There is one stream per day and class. `changes` holds what is rare and matters for
  # long, such as grants, identities, profiles and approvals. `checks` holds what happens
  # at every step. Without the split a change could not be found again among the checks.
  # The day comes from the event's own time, so an event is found where its time says,
  # even if the clock was wrong. It is also what makes it possible to delete by age.

  require Logger

  alias Arbor.Historian.{
    AppendQueue,
    Config,
    DurableSignalSink,
    EventConverter,
    HistoryEntry,
    SecurityEventGaps,
    StreamIds
  }

  alias Arbor.Historian.Ports.AuditCipher
  alias Arbor.Persistence.Core, as: Persistence
  alias Arbor.Persistence.Event
  alias Arbor.Persistence.EventLog.Client, as: EventLogClient

  @outer_type "security.sealed"
  @checks ~w(authorization_granted authorization_pending authorization_denied approval_denied
             egress_observed identity_verification_succeeded identity_verification_failed
             reflex_warning taint_audited taint_propagated)

  # Most callers go on without the record, so they do not wait long for a busy
  # database. Who refuses without it waits for a real answer. The time counts twice,
  # for the turn in the queue and for the append.
  @timeout_ms 250
  @required_timeout_ms 5_000

  # The log takes 1 MiB per event, and the seal adds a third.
  @max_content_bytes 512 * 1024

  # No sealed event is older than the store itself, so nobody would look for one there.
  @first_day ~D[2026-12-20]

  # A clock can be wrong by years. An event that was stored with such a time can still be
  # found, and a search over so many empty days takes about a second.
  @max_days_ahead 20 * 366
  @page_size 500
  @default_limit 100
  @max_limit 1_000
  @default_max_scan 10_000
  @last_position 2_147_483_647

  # ── Writing ──

  @doc "Store one event. `:ok` means that it can be read after a restart."
  @spec persist(atom(), atom(), map(), keyword(), DateTime.t()) :: :ok | {:error, :persist_failed}
  def persist(category, type, data, opts, now \\ DateTime.utc_now()) do
    with {:error, reason} <- store(category, type, data, opts, now) do
      # The log says that something is missing and when, not what it was about.
      Logger.error(
        "[Historian] security event not stored: #{category}.#{type} at #{now} (#{reason})"
      )

      SecurityEventGaps.missed("#{category}.#{type}", now)
      {:error, :persist_failed}
    end
  end

  @doc "Store what `SecurityEventGaps` counted. A failure is not a gap of its own."
  @spec persist_gap(map()) :: :ok | {:error, atom()}
  def persist_gap(gap), do: store(:security, :security_events_missed, gap, [], DateTime.utc_now())

  defp store(category, type, data, opts, now) do
    day = DateTime.to_date(now)
    stream = StreamIds.for_security_events(class(type), day)

    with :ok <- if(Date.before?(day, @first_day), do: {:error, :clock_too_early}, else: :ok),
         {:ok, target} <- target(),
         event = Event.new(stream, @outer_type, %{}, timestamp: now),
         {:ok, sealed} <- AuditCipher.seal(content(category, type, data, opts), context(event)) do
      timeout = if opts[:required], do: @required_timeout_ms, else: @timeout_ms
      AppendQueue.run(timeout, fn -> append(target, %{event | data: sealed}, timeout) end)
    end
  rescue
    _ -> {:error, :raised}
  catch
    _, _ -> {:error, :exited}
  end

  defp append(target, event, timeout) do
    opts = Keyword.put(target.opts, :append_timeout_ms, timeout)

    case EventLogClient.append(target.name, target.backend, event.stream_id, event, opts) do
      {:ok, [committed]} ->
        committed(event, committed)

      # The answer is missing, perhaps not the record. Asking again must use the same
      # sealed record: sealing it anew would store the event twice.
      {:error, {:append_indeterminate, operation}} ->
        case EventLogClient.reconcile_append(target.name, target.backend, operation, opts) do
          {:ok, {:committed, [committed]}} -> committed(event, committed)
          _ -> {:error, :append_unclear}
        end

      _ ->
        {:error, :append_failed}
    end
  end

  defp committed(event, committed) do
    if EventLogClient.committed_event_matches_submission?(event.stream_id, event, committed),
      do: :ok,
      else: {:error, :append_malformed}
  end

  defp class(type), do: if(to_string(type) in @checks, do: :checks, else: :changes)

  defp context(%Event{} = event),
    do: [event.stream_id, event.id, DateTime.to_iso8601(event.timestamp)]

  defp content(category, type, data, opts) do
    content = %{
      "v" => 1,
      "category" => to_string(category),
      "type" => to_string(type),
      "data" => plain(data),
      "metadata" => plain(opts[:metadata] || %{}),
      "agent_id" => plain(opts[:agent_id]),
      "cause_id" => plain(opts[:cause_id]),
      "correlation_id" => plain(opts[:correlation_id]),
      "node" => to_string(node())
    }

    case Jason.encode!(content) do
      json when byte_size(json) <= @max_content_bytes ->
        json

      # That something happened is worth more than nothing at all.
      json ->
        left_out = %{"data" => %{"left_out_bytes" => byte_size(json)}, "metadata" => %{}}
        content |> Map.merge(left_out) |> Jason.encode!()
    end
  end

  # An event must not get lost because somebody put a tuple or a struct into it.
  defp plain(value) when is_number(value) or is_boolean(value) or is_nil(value), do: value
  defp plain(value) when is_atom(value), do: Atom.to_string(value)

  defp plain(value) when is_binary(value),
    do: if(String.valid?(value), do: value, else: "base64:" <> Base.encode64(value))

  defp plain(%module{} = value) when module in [Date, DateTime, NaiveDateTime, Time],
    do: module.to_iso8601(value)

  defp plain(value) when is_struct(value), do: inspect(value)

  defp plain(value) when is_map(value),
    do: Map.new(value, fn {key, item} -> {plain_key(key), plain(item)} end)

  defp plain([_ | _] = value),
    do: if(List.improper?(value), do: inspect(value), else: Enum.map(value, &plain/1))

  defp plain([]), do: []
  defp plain(value), do: inspect(value)

  defp plain_key(key) when is_binary(key) or is_atom(key) or is_number(key),
    do: key |> to_string() |> plain()

  defp plain_key(key), do: inspect(key)

  # ── Reading ──

  @doc """
  The newest events that match, newest first.

  Options: `:type`, `:principal_id`, `:correlation_id`, `:from`, `:to`, `:limit` (100,
  at most 1,000), `:max_scan` (10,000 records of each class that are opened),
  `:direction`, which with `:forward` turns the same events round, and `:skip_closed`.

  An answer that might lack something is an error. A search fails when it reaches
  `:max_scan` before it has `:limit` matches. It also fails when it meets records that do
  not open, because nobody can tell whether they match. `:skip_closed` leaves them out.
  """
  @spec read(keyword()) :: {:ok, [Event.t()]} | {:error, term()}
  def read(opts \\ []) do
    limit = min(positive(opts[:limit], @default_limit), @max_limit)

    with {:ok, days} <- days(opts[:from], opts[:to]),
         {:ok, target} <- target(),
         {:ok, found, closed} <- read_classes(target, days, limit, opts),
         newest = found |> Enum.sort_by(& &1.timestamp, {:desc, DateTime}) |> Enum.take(limit),
         :ok <- check_closed(closed, newest, limit, opts[:skip_closed]) do
      {:ok, if(opts[:direction] == :forward, do: Enum.reverse(newest), else: newest)}
    end
  rescue
    _ -> {:error, {:authoritative_read_failed, :raised}}
  catch
    _, _ -> {:error, {:authoritative_read_failed, :exited}}
  end

  @doc "The same as history entries, for `Arbor.Historian.query/1`."
  @spec query(keyword()) :: {:ok, [HistoryEntry.t()]} | {:error, term()}
  def query(opts) do
    # These events have no source. Ignoring the filter would return what nobody asked for.
    if opts[:source],
      do: {:error, {:invalid_query_options, :source}},
      else: with({:ok, events} <- read(opts), do: {:ok, Enum.map(events, &entry/1)})
  end

  defp entry(event) do
    {:ok, converted} =
      EventConverter.from_persistence_event(%{event | type: "security:" <> event.type})

    HistoryEntry.from_event(converted)
  end

  defp classes(nil), do: [:changes, :checks]
  defp classes(type), do: [class(type)]

  defp read_classes(target, days, limit, opts) do
    Enum.reduce_while(classes(opts[:type]), {:ok, [], []}, fn class, {:ok, found, closed} ->
      case read_class(target, class, days, limit, opts) do
        {:ok, state} -> {:cont, {:ok, Enum.reverse(state.found, found), state.closed ++ closed}}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
  end

  defp read_class(target, class, days, limit, opts) do
    max_scan = positive(opts[:max_scan], @default_max_scan)

    state = %{
      found: [],
      count: 0,
      limit: limit,
      closed: [],
      left: max_scan,
      max_scan: max_scan,
      opts: opts
    }

    Enum.reduce_while(days, {:ok, state}, fn day, {:ok, state} ->
      stream = StreamIds.for_security_events(class, day)

      case read_stream(target, stream, @last_position, state) do
        {:ok, %{count: ^limit}} = full -> {:halt, full}
        {:ok, _state} = more -> {:cont, more}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
  end

  defp read_stream(_target, _stream, 0, state), do: {:ok, state}
  defp read_stream(_target, _stream, _to, %{count: n, limit: n} = state), do: {:ok, state}

  defp read_stream(target, stream, to, state) do
    page = [from: 1, to: to, limit: @page_size, direction: :backward]
    opts = Keyword.merge(target.opts, page)

    case EventLogClient.read_stream_range(target.name, target.backend, stream, opts) do
      {:ok, []} ->
        {:ok, state}

      # To the beginning of the day, even if these events are all too old: the times go
      # back when a clock is set.
      {:ok, events} ->
        with {:ok, state} <- take(events, state),
             do: read_stream(target, stream, List.last(events).event_number - 1, state)

      _ ->
        {:error, {:authoritative_read_failed, :read_failed}}
    end
  end

  defp take([], state), do: {:ok, state}
  defp take(_events, %{count: n, limit: n} = state), do: {:ok, state}

  defp take([event | older], state) do
    if before?(event, state.opts[:from]) or after?(event, state.opts[:to]) do
      take(older, state)
    else
      with {:ok, state} <- take_opened(event, state), do: take(older, state)
    end
  end

  # Only what is opened counts. The time stands outside the seal, so a search for an hour
  # gets to that hour, however much was stored on the same day after it.
  defp take_opened(_event, %{left: 0} = state),
    do: {:error, {:scan_limit_exceeded, %{max_scan: state.max_scan}}}

  defp take_opened(event, state) do
    state = %{state | left: state.left - 1}

    case open(event) do
      {:ok, opened} ->
        if matches?(opened, state.opts),
          do: {:ok, %{state | found: [opened | state.found], count: state.count + 1}},
          else: {:ok, state}

      # Without the key no record opens, and that says nothing about this one.
      {:error, reason} when reason in [:audit_key_unavailable, :audit_cipher_unavailable] ->
        {:error, reason}

      {:error, reason} ->
        {:ok, %{state | closed: [{event.timestamp, reason} | state.closed]}}
    end
  end

  # A full answer has no room for anything older than its last event.
  defp check_closed(closed, newest, limit, skip?) do
    closed =
      if length(newest) == limit,
        do: Enum.reject(closed, &DateTime.before?(elem(&1, 0), List.last(newest).timestamp)),
        else: closed

    if closed == [] do
      :ok
    else
      {times, reasons} = Enum.unzip(closed)

      closed = %{
        count: length(closed),
        reasons: Enum.frequencies(reasons),
        first: Enum.min(times, DateTime),
        last: Enum.max(times, DateTime)
      }

      Logger.warning("[Historian] security records that do not open: #{inspect(closed)}")
      if skip?, do: :ok, else: {:error, {:records_closed, closed}}
    end
  end

  defp before?(_event, nil), do: false
  defp before?(event, %DateTime{} = from), do: DateTime.before?(event.timestamp, from)

  defp after?(_event, nil), do: false
  defp after?(event, %DateTime{} = to), do: DateTime.after?(event.timestamp, to)

  defp matches?(event, opts) do
    (is_nil(opts[:type]) or event.type == to_string(opts[:type])) and
      (is_nil(opts[:principal_id]) or opts[:principal_id] in principals(event)) and
      (is_nil(opts[:correlation_id]) or event.correlation_id == opts[:correlation_id])
  end

  defp principals(event),
    do: [event.agent_id, event.data["principal_id"], event.data["agent_id"]]

  defp open(%Event{type: @outer_type, data: sealed} = event) do
    with {:ok, json} <- AuditCipher.open(sealed, context(event)),
         {:ok, %{"v" => 1, "type" => type, "data" => %{} = data} = content} <- Jason.decode(json) do
      {:ok,
       %{
         event
         | type: type,
           data: data,
           agent_id: content["agent_id"],
           causation_id: content["cause_id"],
           correlation_id: content["correlation_id"],
           metadata:
             Map.merge(content["metadata"] || %{}, Map.take(content, ["category", "node"]))
       }}
    else
      {:error, reason} when is_atom(reason) -> {:error, reason}
      _other -> {:error, :invalid_audit_record}
    end
  end

  # Anything else in the stream was not written here.
  defp open(_event), do: {:error, :invalid_audit_record}

  # From the day of `:to` back to the day of `:from`. Without `:to` the search begins with
  # tomorrow, because a clock can be a few hours fast.
  defp days(from, to) do
    today = Date.utc_today()
    newest = if to, do: utc_day(to), else: Date.add(today, 1)
    oldest = if from, do: Enum.max([utc_day(from), @first_day], Date), else: @first_day

    if Date.diff(newest, today) > @max_days_ahead,
      do: {:error, {:invalid_query_options, :to}},
      else: {:ok, Date.range(newest, oldest, -1)}
  end

  defp utc_day(%DateTime{} = time),
    do: time |> DateTime.shift_zone!("Etc/UTC") |> DateTime.to_date()

  defp positive(value, _default) when is_integer(value) and value > 0, do: value
  defp positive(_value, default), do: default

  # ── Target ──

  # `:ok` promises that the event survives a restart, so a log in memory is no target.
  defp target do
    with true <- AuditCipher.configured?(),
         {:ok, target} <- Config.durable_event_log_target(),
         {:ok, :node_restart} <-
           Persistence.durability_class(target.name, target.backend, target.opts),
         :ok <- DurableSignalSink.durable_ready?(target) do
      {:ok, target}
    else
      false -> {:error, :audit_cipher_unconfigured}
      {:gap, reason} -> {:error, reason}
      _ -> {:error, :durable_unavailable}
    end
  end
end
