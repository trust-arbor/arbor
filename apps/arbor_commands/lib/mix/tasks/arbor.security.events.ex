defmodule Mix.Tasks.Arbor.Security.Events do
  @shortdoc "Show the stored security events"

  @moduledoc """
  Show the security events that the running Arbor node has stored, newest first.

  The database holds them sealed, so there is no other way to read them. The node opens
  them with its master key (`~/.arbor/security/master.key`). Without that key they stay
  closed for good, so keep a backup of it apart from the backup of the database.

  ## Usage

      mix arbor.security.events
      mix arbor.security.events --type trust_profile_changed
      mix arbor.security.events --principal agent_0123abcd
      mix arbor.security.events --from 2026-12-24 --to 2026-12-25T08:00:00Z --limit 500
      mix arbor.security.events --json > events.jsonl

  `--limit` is 100 unless you say otherwise, and at most 1,000. A time without a zone is
  UTC, and a day means its beginning. `--json` prints one event per line with everything
  that is known about it.

  If some records do not open, for example because they were sealed with another key, a
  line on stderr says how many and from when. If the clock was fast when an event was
  stored, `--to` with a later day finds it.

  Older events, from before this store existed, were not sealed. They are not shown.
  """

  use Mix.Task

  alias Mix.Tasks.Arbor.Helpers, as: ArborServer

  @usage "Usage: mix arbor.security.events [--type TYPE] [--principal ID] [--from TIME] " <>
           "[--to TIME] [--limit N] [--json]"

  # The two classes of events are searched separately, so this can be twice as many.
  @max_scan 100_000

  @impl true
  def run(args) do
    case execute(args, &call_server/1) do
      {:ok, lines, notes} ->
        Enum.each(lines, &Mix.shell().info(&1))
        Enum.each(notes, &Mix.shell().error(&1))

      {:error, message} ->
        Mix.raise(message)
    end
  end

  @doc false
  @spec execute([String.t()], (keyword() -> {:ok, [struct()]} | {:error, term()})) ::
          {:ok, [String.t()], [String.t()]} | {:error, String.t()}
  def execute(args, read) do
    switches = [
      type: :string,
      principal: :string,
      from: :string,
      to: :string,
      limit: :integer,
      json: :boolean
    ]

    with {opts, [], []} <- OptionParser.parse(args, strict: switches),
         {:ok, query} <- query(opts) do
      case read.(query) do
        # What somebody looks for could be among these, so they have to know about them.
        {:error, {:records_closed, closed}} ->
          show(read.([{:skip_closed, true} | query]), opts, [closed(closed)])

        answer ->
          show(answer, opts, [])
      end
    else
      _ -> {:error, @usage}
    end
  end

  defp show({:ok, []}, _opts, []), do: {:ok, [], ["No events."]}

  defp show({:ok, events}, opts, notes),
    do: {:ok, Enum.map(events, &line(&1, opts[:json])), notes}

  defp show({:error, reason}, _opts, _notes), do: {:error, failed(reason)}

  defp closed(%{count: count, reasons: reasons, first: first, last: last}) do
    reasons = Enum.map_join(reasons, ", ", fn {reason, number} -> "#{number} #{reason}" end)

    "Records that do not open and are not shown: #{count}, from #{time_text(first)} to " <>
      "#{time_text(last)} (#{reasons})."
  end

  defp failed({:scan_limit_exceeded, _}),
    do: "There are too many events to search. Narrow it down with --from and --to, or --type."

  defp failed(:audit_key_unavailable),
    do: "The node cannot read its master key, so no event can be opened."

  defp failed(reason), do: "The events cannot be read: #{inspect(reason)}"

  defp query(opts) do
    opts
    |> Keyword.delete(:json)
    |> Enum.reduce_while({:ok, [max_scan: @max_scan]}, fn
      {key, text}, {:ok, query} when key in [:from, :to] ->
        case time(text) do
          {:ok, time} -> {:cont, {:ok, [{key, time} | query]}}
          :error -> {:halt, :error}
        end

      {:limit, limit}, _query when limit < 1 ->
        {:halt, :error}

      {:principal, id}, {:ok, query} ->
        {:cont, {:ok, [{:principal_id, id} | query]}}

      option, {:ok, query} ->
        {:cont, {:ok, [option | query]}}
    end)
  end

  defp time(text) do
    with {:error, _} <- DateTime.from_iso8601(text),
         {:error, _} <- DateTime.from_iso8601(text <> "Z"),
         {:error, _} <- DateTime.from_iso8601(text <> "T00:00:00Z") do
      :error
    else
      {:ok, time, _offset} -> {:ok, time}
    end
  end

  defp line(event, true) do
    event
    |> Map.take([:id, :type, :timestamp, :agent_id, :correlation_id, :causation_id])
    |> Map.merge(%{data: event.data, metadata: event.metadata})
    |> Jason.encode!()
  end

  defp line(event, _json),
    do: "#{time_text(event.timestamp)}  #{event.type}  #{Jason.encode!(event.data)}"

  defp time_text(time), do: time |> DateTime.truncate(:second) |> DateTime.to_iso8601()

  defp call_server(query) do
    ArborServer.require_server!()
    |> ArborServer.rpc!(Arbor.Historian, :read_security_events, [query])
  end
end
