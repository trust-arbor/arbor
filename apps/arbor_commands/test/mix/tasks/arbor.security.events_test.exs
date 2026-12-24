defmodule Mix.Tasks.Arbor.Security.EventsTest do
  use ExUnit.Case, async: true

  alias Arbor.Persistence.Event
  alias Mix.Tasks.Arbor.Security.Events

  @moduletag :fast

  test "asks for what the arguments say" do
    args =
      ~w(--type trust_profile_changed --principal agent_a --from 2026-12-24) ++
        ~w(--to 2026-12-25T08:00:00+02:00 --limit 7)

    assert {:ok, [], ["No events."]} = Events.execute(args, answer({:ok, []}))
    assert_received {:asked, query}

    assert query[:type] == "trust_profile_changed"
    assert query[:principal_id] == "agent_a"
    assert query[:from] == ~U[2026-12-24 00:00:00Z]
    assert query[:to] == ~U[2026-12-25 06:00:00Z]
    assert query[:limit] == 7

    # A key that the store does not know would be a filter that does nothing.
    assert Enum.sort(Keyword.keys(query)) == [:from, :limit, :max_scan, :principal_id, :to, :type]
  end

  test "shows an event on one line, or everything about it as JSON" do
    event = %{
      Event.new("security:sealed:changes:2026-12-24", "trust_profile_changed", %{"by" => "a\nb"},
        timestamp: ~U[2026-12-24 08:30:00.123456Z]
      )
      | agent_id: "agent_a",
        metadata: %{"node" => "arbor@here"}
    }

    assert {:ok, [line], []} = Events.execute([], answer({:ok, [event]}))
    assert line == ~S(2026-12-24T08:30:00Z  trust_profile_changed  {"by":"a\nb"})

    assert {:ok, [json], []} = Events.execute(["--json"], answer({:ok, [event]}))

    assert %{
             "id" => _,
             "type" => "trust_profile_changed",
             "timestamp" => "2026-12-24T08:30:00.123456Z",
             "agent_id" => "agent_a",
             "data" => %{"by" => "a\nb"},
             "metadata" => %{"node" => "arbor@here"}
           } = Jason.decode!(json)
  end

  # Whoever looks for one principal and mistypes the filter must not get other events.
  test "asks for nothing when it does not understand the arguments" do
    for args <- [
          ["agent_a"],
          ["--principle", "agent_a"],
          ["--limit", "many"],
          ["--limit", "0"],
          ["--from", "yesterday"]
        ] do
      assert {:error, "Usage: " <> _} = Events.execute(args, answer({:ok, []}))
    end

    refute_received {:asked, _query}
  end

  test "an answer that is not complete is an error" do
    assert {:error, "There are too many events" <> _} =
             Events.execute([], answer({:error, {:scan_limit_exceeded, %{max_scan: 1}}}))

    assert {:error, "The events cannot be read: :durable_unavailable"} =
             Events.execute([], answer({:error, :durable_unavailable}))

    assert {:error, "The node cannot read its master key" <> _} =
             Events.execute([], answer({:error, :audit_key_unavailable}))
  end

  test "security regression: records that do not open are not passed over in silence" do
    closed = %{
      count: 3,
      reasons: %{unknown_audit_key: 2, decryption_failed: 1},
      first: ~U[2026-12-24 08:00:00.5Z],
      last: ~U[2026-12-24 09:00:00.5Z]
    }

    note =
      "Records that do not open and are not shown: 3, from 2026-12-24T08:00:00Z to " <>
        "2026-12-24T09:00:00Z (1 decryption_failed, 2 unknown_audit_key)."

    event =
      Event.new("security:sealed:changes:2026-12-24", "capability_granted", %{},
        timestamp: ~U[2026-12-24 10:00:00Z]
      )

    for {readable, lines} <- [
          {[], []},
          {[event], ["2026-12-24T10:00:00Z  capability_granted  {}"]}
        ] do
      read = fn query ->
        if query[:skip_closed], do: {:ok, readable}, else: {:error, {:records_closed, closed}}
      end

      assert {:ok, ^lines, [^note]} = Events.execute([], read)
    end
  end

  test "calls a function that exists" do
    Code.ensure_loaded!(Arbor.Historian)
    assert function_exported?(Arbor.Historian, :read_security_events, 1)
  end

  defp answer(result) do
    test = self()

    fn query ->
      send(test, {:asked, query})
      result
    end
  end
end
