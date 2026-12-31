defmodule Arbor.Memory.EventsArchiveReadRegressionTest do
  use ExUnit.Case, async: false

  alias Arbor.Memory.Events
  alias Arbor.Memory.Test.DurableEventLog
  alias Arbor.Persistence
  alias Arbor.Persistence.Event
  alias Arbor.Persistence.EventLog.ETS

  @moduletag :fast

  test "archive identity uses the public EventLog client" do
    {:ok, {_module, chunks}} =
      Events
      |> :code.which()
      |> :beam_lib.chunks([:imports])

    imports = Keyword.fetch!(chunks, :imports)

    assert {Arbor.Persistence.EventLog.Client, :canonical_event_fingerprint, 2} in imports
    refute {Arbor.Persistence, :canonical_event_fingerprint, 2} in imports
    refute {Arbor.Persistence.EventLog, :event_fingerprint, 2} in imports
  end

  defmodule ProbeEventLog do
    @moduledoc false

    def stream_version(_stream_id, opts) do
      notify(opts, :stream_version)
      Keyword.get(opts, :probe_version_reply, {:ok, 0})
    end

    def read_stream_range(_stream_id, opts) do
      notify(opts, :read_stream_range)

      cond do
        Keyword.has_key?(opts, :probe_range_reply) ->
          Keyword.fetch!(opts, :probe_range_reply)

        events = Keyword.get(opts, :probe_events) ->
          {:ok, select_range(events, opts)}

        true ->
          {:ok, []}
      end
    end

    def event_identity(_stream_id, event_id, opts) do
      notify(opts, :event_identity)
      identities = Keyword.get(opts, :probe_identities, %{})
      {:ok, Map.get(identities, event_id)}
    end

    defp notify(opts, operation) do
      if probe_pid = Keyword.get(opts, :probe_pid) do
        send(probe_pid, {:archive_read_probe, Keyword.get(opts, :probe_ref), operation, opts})
      end
    end

    defp select_range(events, opts) do
      from = Keyword.fetch!(opts, :from)
      to = Keyword.fetch!(opts, :to)
      limit = Keyword.fetch!(opts, :limit)
      sorter = if Keyword.fetch!(opts, :direction) == :forward, do: :asc, else: :desc

      events
      |> Enum.filter(&(&1.event_number >= from and &1.event_number <= to))
      |> Enum.sort_by(& &1.event_number, sorter)
      |> Enum.take(limit)
    end
  end

  defmodule RaisingEventLog do
    @moduledoc false
    def stream_version(_stream_id, _opts), do: raise("secret database exception")
  end

  defmodule ExitingEventLog do
    @moduledoc false
    def stream_version(_stream_id, _opts), do: exit({:secret_database_exit, "credential"})
  end

  defmodule RawEctoErrorEventLog do
    @moduledoc false

    def stream_version(_stream_id, _opts) do
      {:error, {:read_failed, %RuntimeError{message: "secret Ecto error"}}}
    end
  end

  test "source range reads retain the bounded caller page and override target offsets" do
    agent_id = unique_id("bounded_sources")
    probe_ref = make_ref()
    base = ~U[2026-08-05 12:00:00Z]

    events =
      for number <- 1..20 do
        Event.new(
          stream_id(agent_id),
          "knowledge_archived",
          %{"sequence" => number},
          id: unique_id("probe_event"),
          event_number: number,
          timestamp: DateTime.add(base, number, :second)
        )
      end

    lease_probe_target(probe_ref,
      probe_version_reply: {:ok, 20},
      probe_events: events,
      limit: 700,
      from: 700,
      to: 700,
      direction: :forward
    )

    assert {:ok, page} =
             Events.get_history_page(agent_id, limit: 7, direction: :backward)

    assert Enum.map(page.events, & &1.event_number) == Enum.to_list(20..14//-1)

    assert_receive {:archive_read_probe, ^probe_ref, :stream_version, _head_opts}
    assert_receive {:archive_read_probe, ^probe_ref, :read_stream_range, durable_opts}
    assert Keyword.get(durable_opts, :limit) == 20
    assert Keyword.get(durable_opts, :from) == 1
    assert Keyword.get(durable_opts, :to) == 20
    assert Keyword.get(durable_opts, :direction) == :backward
  end

  test "gapped source pages fail closed in both directions" do
    base = ~U[2026-08-05 12:00:00Z]

    for direction <- [:forward, :backward] do
      agent_id = unique_id("gapped_#{direction}")

      events =
        [1, 3]
        |> then(fn numbers ->
          if direction == :forward, do: numbers, else: Enum.reverse(numbers)
        end)
        |> Enum.map(fn number ->
          Event.new(
            stream_id(agent_id),
            "knowledge_archived",
            %{"sequence" => number},
            id: unique_id("gapped_event"),
            event_number: number,
            timestamp: DateTime.add(base, number, :second)
          )
        end)

      lease_probe_target(make_ref(),
        probe_version_reply: {:ok, 3},
        probe_range_reply: {:ok, events}
      )

      assert {:error, :archive_read_unavailable} =
               Events.get_history_page(agent_id, limit: 3, direction: direction)
    end
  end

  test "security regression: signed cursors hide targets and reject forged snapshot authority" do
    agent_id = unique_id("signed_cursor")
    stream_id = stream_id(agent_id)
    probe_ref = make_ref()
    sentinel = "cursor-secret-sentinel-#{System.unique_integer([:positive])}"
    base = ~U[2026-08-05 12:00:00Z]
    shared_id = unique_id("signed_cursor_conflict")

    filler =
      agent_id
      |> archive_event(unique_id("signed_cursor_filler"), timestamp: base)
      |> append_legacy!()

    middle =
      agent_id
      |> archive_event(unique_id("signed_cursor_middle"),
        timestamp: DateTime.add(base, 1, :second)
      )
      |> append_legacy!()

    append_legacy!(
      archive_event(agent_id, shared_id,
        timestamp: DateTime.add(base, 2, :second),
        data: %{"version" => "legacy"}
      )
    )

    durable_conflict =
      archive_event(agent_id, shared_id,
        timestamp: DateTime.add(base, 2, :second),
        data: %{"version" => "durable"}
      )

    durable_fingerprint = Persistence.canonical_event_fingerprint(stream_id, durable_conflict)

    target = %{
      name: unique_name(:signed_cursor_probe),
      backend: ProbeEventLog,
      opts: [
        probe_pid: self(),
        probe_ref: probe_ref,
        probe_version_reply: {:ok, 1},
        probe_identities: %{shared_id => durable_fingerprint},
        credential: sentinel
      ]
    }

    DurableEventLog.lease_target!(target)

    assert {:ok, %{events: [%Event{id: filler_id}], next_cursor: first_cursor}} =
             Events.get_history_page(agent_id, limit: 1)

    assert filler_id == filler.id
    assert is_binary(first_cursor)
    refute term_contains_binary?(first_cursor, sentinel)
    refute String.contains?(inspect(first_cursor), sentinel)

    decoded_cursor = decode_cursor_payload(first_cursor)
    refute Map.has_key?(decoded_cursor, :target)
    refute term_contains_binary?(decoded_cursor, sentinel)

    assert {:ok, %{events: [%Event{id: middle_id}], next_cursor: cursor}} =
             Events.get_history_page(agent_id, limit: 1, cursor: first_cursor)

    assert middle_id == middle.id
    drain_probe_messages(probe_ref)

    mutations = [
      {:legacy_head, 0},
      {:durable_head, 0},
      {:legacy_position, 1},
      {:durable_position, 0},
      {:direction, :backward},
      {:event_type, :knowledge_archived},
      {:stream_id, "memory:forged"},
      {:epoch, :durable},
      {:version, 2}
    ]

    for {field, value} <- mutations do
      forged = tamper_cursor(cursor, &Map.put(&1, field, value))

      assert {:error, :invalid_archive_cursor} =
               Events.get_history_page(agent_id, limit: 1, cursor: forged)

      refute_receive {:archive_read_probe, ^probe_ref, _operation, _opts}, 0
    end

    assert {:error, :invalid_archive_cursor} =
             Events.get_history_page(agent_id,
               limit: 1,
               direction: :backward,
               cursor: cursor
             )

    refute_receive {:archive_read_probe, ^probe_ref, _operation, _opts}, 0

    assert {:error, :invalid_archive_cursor} =
             Events.get_history_page("different-agent", limit: 1, cursor: cursor)

    refute_receive {:archive_read_probe, ^probe_ref, _operation, _opts}, 0

    assert {:error, :invalid_archive_cursor} =
             Events.get_by_type_page(agent_id, :knowledge_archived,
               limit: 1,
               cursor: cursor
             )

    refute_receive {:archive_read_probe, ^probe_ref, _operation, _opts}, 0

    assert {:error, :archive_event_conflict} =
             Events.get_history_page(agent_id, limit: 1, cursor: cursor)

    drain_probe_messages(probe_ref)

    changed_target = put_in(target.opts[:credential], sentinel <> "-changed")
    Application.put_env(:arbor_memory, :maintenance_archive_target, changed_target)

    assert {:error, :invalid_archive_cursor} =
             Events.get_history_page(agent_id, limit: 1, cursor: cursor)

    refute_receive {:archive_read_probe, ^probe_ref, _operation, _opts}, 0
    Application.put_env(:arbor_memory, :maintenance_archive_target, target)

    assert :ok =
             Supervisor.terminate_child(
               Arbor.Memory.Supervisor,
               Arbor.Memory.ArchiveCursorSigner
             )

    assert {:ok, _pid} =
             Supervisor.restart_child(
               Arbor.Memory.Supervisor,
               Arbor.Memory.ArchiveCursorSigner
             )

    assert {:error, :invalid_archive_cursor} =
             Events.get_history_page(agent_id, limit: 1, cursor: cursor)

    refute_receive {:archive_read_probe, ^probe_ref, _operation, _opts}, 0
  end

  test "read limits are capped and scalar cross-source offsets fail before dispatch" do
    agent_id = unique_id("bounded_options")
    probe_ref = make_ref()
    base = ~U[2026-08-05 12:00:00Z]

    events =
      for number <- 1..1_000 do
        Event.new(
          stream_id(agent_id),
          "knowledge_archived",
          %{"sequence" => number},
          id: unique_id("capped_event"),
          event_number: number,
          timestamp: DateTime.add(base, number, :second)
        )
      end

    lease_probe_target(probe_ref,
      probe_version_reply: {:ok, 2_000},
      probe_range_reply: {:ok, events}
    )

    assert {:ok, %{events: capped, next_cursor: next_cursor}} =
             Events.get_history_page(agent_id, limit: 10_000)

    assert length(capped) == 1_000
    assert not is_nil(next_cursor)
    assert_receive {:archive_read_probe, ^probe_ref, :stream_version, _head_opts}
    assert_receive {:archive_read_probe, ^probe_ref, :read_stream_range, range_opts}
    assert Keyword.get(range_opts, :limit) == 1_000

    drain_probe_messages(probe_ref)

    lease_probe_target(probe_ref,
      probe_version_reply: {:ok, 2_000},
      probe_events: events
    )

    assert {:ok, defaulted} = Events.get_history(agent_id, limit: nil)
    assert length(defaulted) == 100

    assert_receive {:archive_read_probe, ^probe_ref, :read_stream_range, default_opts}
    assert Keyword.get(default_opts, :limit) == 128

    assert {:ok, []} = Events.get_history(agent_id, limit: 0)
    drain_probe_messages(probe_ref)

    for read <- [&Events.get_history/2, &Events.get_history_page/2] do
      assert {:error, :archive_scalar_cursor_unsupported} = read.(agent_id, from: 1)
    end

    for invalid_opts <- [
          [limit: -1],
          [limit: "many"],
          [direction: :sideways],
          [unknown: true],
          [{:limit, 1} | :improper]
        ] do
      assert {:error, :invalid_archive_read_options} =
               Events.get_history_page(agent_id, invalid_opts)
    end

    refute_receive {:archive_read_probe, ^probe_ref, _operation, _opts}
  end

  test "legacy first-page helpers retain source order and recent direction" do
    agent_id = unique_id("legacy_order")
    lease_probe_target(make_ref())
    base = ~U[2026-08-05 12:00:00Z]

    ids =
      for number <- 1..5 do
        event =
          archive_event(agent_id, "legacy-#{number}",
            timestamp: DateTime.add(base, 10 - number, :second),
            data: %{"sequence" => number}
          )

        append_legacy!(event).id
      end

    assert {:ok, forward} = Events.get_history(agent_id, limit: 2)
    assert Enum.map(forward, & &1.id) == Enum.take(ids, 2)

    assert {:ok, backward} = Events.get_history(agent_id, direction: :backward, limit: 2)
    assert Enum.map(backward, & &1.id) == ids |> Enum.reverse() |> Enum.take(2)

    assert {:ok, recent} = Events.get_recent(agent_id, 2)
    assert Enum.map(recent, & &1.id) == Enum.take(ids, -2)
  end

  test "typed pages scan a bounded page for matches in either direction" do
    lease_probe_target(make_ref())
    base = ~U[2026-08-05 12:00:00Z]

    forward_agent = unique_id("typed_forward")

    for number <- 1..4 do
      append_legacy!(ordinary_event(forward_agent, number, DateTime.add(base, number, :second)))
    end

    forward_archive =
      forward_agent
      |> archive_event(unique_id("forward_archive"), timestamp: DateTime.add(base, 5, :second))
      |> append_legacy!()

    assert {:ok, [%Event{id: forward_id}]} =
             Events.get_by_type(forward_agent, :knowledge_archived, limit: 1)

    assert forward_id == forward_archive.id

    backward_agent = unique_id("typed_backward")

    backward_archive =
      backward_agent
      |> archive_event(unique_id("backward_archive"), timestamp: base)
      |> append_legacy!()

    for number <- 1..4 do
      append_legacy!(ordinary_event(backward_agent, number, DateTime.add(base, number, :second)))
    end

    assert {:ok, [%Event{id: backward_id}]} =
             Events.get_by_type(backward_agent, :knowledge_archived,
               direction: :backward,
               limit: 1
             )

    assert backward_id == backward_archive.id
  end

  test "typed convenience reports an incomplete legacy scan and its page reaches durable data" do
    %{target: target} = DurableEventLog.start!()
    agent_id = unique_id("typed_incomplete")
    base = ~U[2026-08-05 12:00:00Z]

    legacy_events =
      for number <- 1..1_000 do
        ordinary_event(agent_id, number, DateTime.add(base, number, :second))
      end

    append_legacy_batch!(legacy_events)

    durable =
      append_target!(
        target,
        archive_event(agent_id, unique_id("durable_after_nonmatches"),
          timestamp: DateTime.add(base, 2_000, :second)
        )
      )

    assert {:error, :archive_read_incomplete} =
             Events.get_by_type(agent_id, :knowledge_archived, limit: 1)

    assert {:ok, %{events: [], next_cursor: cursor}} =
             Events.get_by_type_page(agent_id, :knowledge_archived, limit: 1)

    assert is_binary(cursor)

    assert {:ok, %{events: [%Event{id: durable_id}], next_cursor: nil}} =
             Events.get_by_type_page(agent_id, :knowledge_archived,
               limit: 1,
               cursor: cursor
             )

    assert durable_id == durable.id
  end

  test "filtered scans use bounded chunks rather than one backend call per nonmatch" do
    agent_id = unique_id("filtered_chunks")
    probe_ref = make_ref()
    base = ~U[2026-08-05 12:00:00Z]

    events =
      for number <- 1..1_001 do
        type = if number == 1_001, do: "knowledge_archived", else: "identity_changed"

        Event.new(
          stream_id(agent_id),
          type,
          %{"sequence" => number},
          id: unique_id("filtered_probe_event"),
          event_number: number,
          timestamp: DateTime.add(base, number, :second)
        )
      end

    lease_probe_target(probe_ref,
      probe_version_reply: {:ok, 1_001},
      probe_events: events
    )

    assert {:ok, %{events: [], next_cursor: cursor}} =
             Events.get_by_type_page(agent_id, :knowledge_archived, limit: 1)

    first_messages = take_probe_messages(probe_ref)

    range_opts =
      for {:archive_read_probe, ^probe_ref, :read_stream_range, opts} <- first_messages,
          do: opts

    assert length(range_opts) == 8
    assert Enum.all?(range_opts, &(Keyword.fetch!(&1, :limit) <= 128))
    assert range_opts |> List.first() |> Keyword.fetch!(:from) == 1
    assert range_opts |> List.last() |> Keyword.fetch!(:from) == 897
    assert range_opts |> List.last() |> Keyword.fetch!(:limit) == 104

    assert {:ok, %{events: [%Event{event_number: 1_001}], next_cursor: nil}} =
             Events.get_by_type_page(agent_id, :knowledge_archived,
               limit: 1,
               cursor: cursor
             )

    second_messages = take_probe_messages(probe_ref)

    assert [second_range_opts] =
             for(
               {:archive_read_probe, ^probe_ref, :read_stream_range, opts} <- second_messages,
               do: opts
             )

    assert Keyword.fetch!(second_range_opts, :from) == 1_001
    assert Keyword.fetch!(second_range_opts, :limit) == 1
  end

  test "filtered overfetch advances only through the match returned on each page" do
    agent_id = unique_id("filtered_overfetch")
    probe_ref = make_ref()
    base = ~U[2026-08-05 12:00:00Z]

    events =
      for number <- 1..130 do
        type = if number in [2, 3], do: "knowledge_archived", else: "identity_changed"

        Event.new(
          stream_id(agent_id),
          type,
          %{"sequence" => number},
          id: unique_id("overfetch_probe_event"),
          event_number: number,
          timestamp: DateTime.add(base, number, :second)
        )
      end

    lease_probe_target(probe_ref,
      probe_version_reply: {:ok, 130},
      probe_events: events
    )

    assert {:ok, %{events: [%Event{event_number: 2}], next_cursor: cursor}} =
             Events.get_by_type_page(agent_id, :knowledge_archived, limit: 1)

    first_messages = take_probe_messages(probe_ref)

    assert [first_range_opts] =
             for(
               {:archive_read_probe, ^probe_ref, :read_stream_range, opts} <- first_messages,
               do: opts
             )

    assert Keyword.fetch!(first_range_opts, :from) == 1
    assert Keyword.fetch!(first_range_opts, :limit) == 128

    assert {:ok, %{events: [%Event{event_number: 3}]}} =
             Events.get_by_type_page(agent_id, :knowledge_archived,
               limit: 1,
               cursor: cursor
             )

    second_messages = take_probe_messages(probe_ref)

    assert [second_range_opts] =
             for(
               {:archive_read_probe, ^probe_ref, :read_stream_range, opts} <- second_messages,
               do: opts
             )

    assert Keyword.fetch!(second_range_opts, :from) == 3
  end

  test "typed pages fail closed on a hidden conflicting projection" do
    %{target: target} = DurableEventLog.start!()
    agent_id = unique_id("hidden_conflict")
    shared_id = unique_id("hidden_conflict_event")
    base = ~U[2026-08-05 12:00:00Z]

    hidden_legacy =
      Event.new(
        stream_id(agent_id),
        "identity_changed",
        %{"version" => "legacy"},
        id: shared_id,
        timestamp: base
      )

    append_legacy!(hidden_legacy)

    append_target!(
      target,
      archive_event(agent_id, unique_id("visible_before_hidden_conflict"),
        timestamp: DateTime.add(base, 1, :second)
      )
    )

    append_target!(
      target,
      %Event{hidden_legacy | data: %{"version" => "durable"}}
    )

    assert {:error, :archive_event_conflict} =
             Events.get_by_type_page(agent_id, :knowledge_archived,
               limit: 1,
               direction: :backward
             )
  end

  test "untyped duplicate and hidden scans use bounded range chunks" do
    agent_id = unique_id("untyped_chunks")
    probe_ref = make_ref()
    base = ~U[2026-08-05 12:00:00Z]

    shared =
      for number <- 1..500 do
        archive_event(agent_id, unique_id("untyped_duplicate"),
          timestamp: DateTime.add(base, number, :second),
          data: %{"sequence" => number}
        )
      end

    append_legacy_batch!(shared)

    duplicate_rows =
      shared
      |> Enum.with_index(2)
      |> Enum.map(fn {%Event{} = event, event_number} ->
        %Event{event | event_number: event_number}
      end)

    hidden_rows =
      for offset <- 1..500 do
        event_number = 501 + offset

        Event.new(
          stream_id(agent_id),
          "identity_changed",
          %{"sequence" => offset},
          id: unique_id("untyped_hidden"),
          event_number: event_number,
          timestamp: DateTime.add(base, 1_000 + offset, :second)
        )
      end

    unique =
      Event.new(
        stream_id(agent_id),
        "knowledge_archived",
        %{"unique" => true},
        id: unique_id("untyped_unique"),
        event_number: 1,
        timestamp: DateTime.add(base, 2_000, :second)
      )

    lease_probe_target(probe_ref,
      probe_version_reply: {:ok, 1_001},
      probe_events: [unique | duplicate_rows ++ hidden_rows]
    )

    assert {:ok, %{events: [], next_cursor: cursor}} =
             Events.get_history_page(agent_id, limit: 1, direction: :backward)

    first_messages = take_probe_messages(probe_ref)

    range_opts =
      for {:archive_read_probe, ^probe_ref, :read_stream_range, opts} <- first_messages,
          do: opts

    assert length(range_opts) == 8
    assert Enum.all?(range_opts, &(Keyword.fetch!(&1, :limit) <= 128))

    assert {:ok, %{events: [%Event{id: unique_id}]}} =
             Events.get_history_page(agent_id,
               limit: 1,
               direction: :backward,
               cursor: cursor
             )

    assert unique_id == unique.id

    second_messages = take_probe_messages(probe_ref)

    assert [second_range_opts] =
             for(
               {:archive_read_probe, ^probe_ref, :read_stream_range, opts} <- second_messages,
               do: opts
             )

    assert Keyword.fetch!(second_range_opts, :to) == 1
    assert Keyword.fetch!(second_range_opts, :limit) == 1
  end

  test "snapshot cursors reach more than 1000 legacy and durable events in both directions" do
    %{target: target} = DurableEventLog.start!()
    agent_id = unique_id("large_snapshot")
    base = ~U[2026-08-05 12:00:00Z]

    legacy_events =
      for number <- 1..1_005 do
        archive_event(agent_id, "legacy-page-#{number}",
          timestamp: DateTime.add(base, number, :second),
          data: %{"source" => "legacy", "sequence" => number}
        )
      end

    durable_events =
      for number <- 1..11 do
        archive_event(agent_id, "durable-page-#{number}",
          timestamp: DateTime.add(base, 2_000 + number, :second),
          data: %{"source" => "durable", "sequence" => number}
        )
      end

    legacy_ids = append_legacy_batch!(legacy_events)
    durable_ids = append_target_batch!(target, durable_events)
    expected = legacy_ids ++ durable_ids

    forward = collect_history_pages(agent_id, :forward, 137)
    backward = collect_history_pages(agent_id, :backward, 131)

    assert forward == expected
    assert backward == Enum.reverse(expected)
    assert length(Enum.uniq(forward)) == 1_016
    assert {:ok, 1_016} = Events.count_by_type(agent_id, :knowledge_archived)
  end

  test "cursor high-water marks exclude writes appended after the first page" do
    DurableEventLog.start!()
    agent_id = unique_id("snapshot_high_water")
    base = ~U[2026-08-05 12:00:00Z]

    initial_ids =
      1..3
      |> Enum.map(fn number ->
        archive_event(agent_id, "snapshot-#{number}",
          timestamp: DateTime.add(base, number, :second)
        )
      end)
      |> append_legacy_batch!()

    assert {:ok, %{events: first, next_cursor: cursor}} =
             Events.get_history_page(agent_id, limit: 2)

    late =
      agent_id
      |> archive_event("snapshot-late", timestamp: DateTime.add(base, 10, :second))
      |> append_legacy!()

    remaining = collect_history_pages(agent_id, :forward, 2, cursor)

    assert Enum.map(first, & &1.id) ++ remaining == initial_ids
    refute late.id in remaining
  end

  test "durable snapshot identities ignore matching and conflicting late legacy rows" do
    base = ~U[2026-08-05 12:00:00Z]

    for variant <- [:matching, :conflicting] do
      %{target: target} = DurableEventLog.start!()
      agent_id = unique_id("late_legacy_#{variant}")
      shared_id = unique_id("late_legacy_shared")

      shared =
        archive_event(agent_id, shared_id,
          timestamp: DateTime.add(base, 2, :second),
          data: %{"version" => "snapshot"}
        )

      filler =
        agent_id
        |> archive_event(unique_id("legacy_filler"), timestamp: base)
        |> append_legacy!()

      append_target!(target, shared)

      assert {:ok, %{events: [%Event{id: filler_id}], next_cursor: cursor}} =
               Events.get_history_page(agent_id, limit: 1, direction: :forward)

      assert filler_id == filler.id

      late =
        case variant do
          :matching -> shared
          :conflicting -> %Event{shared | data: %{"version" => "late-conflict"}}
        end

      append_legacy!(late)

      assert {:ok, %{events: [%Event{id: ^shared_id}], next_cursor: nil}} =
               Events.get_history_page(agent_id,
                 limit: 1,
                 direction: :forward,
                 cursor: cursor
               )
    end
  end

  test "legacy snapshot identities ignore matching and conflicting late durable rows" do
    base = ~U[2026-08-05 12:00:00Z]

    for variant <- [:matching, :conflicting] do
      %{target: target} = DurableEventLog.start!()
      agent_id = unique_id("late_durable_#{variant}")
      shared_id = unique_id("late_durable_shared")

      shared =
        archive_event(agent_id, shared_id,
          timestamp: base,
          data: %{"version" => "snapshot"}
        )

      append_legacy!(shared)

      filler =
        target
        |> append_target!(
          archive_event(agent_id, unique_id("durable_filler"),
            timestamp: DateTime.add(base, 2, :second)
          )
        )

      assert {:ok, %{events: [%Event{id: filler_id}], next_cursor: cursor}} =
               Events.get_history_page(agent_id, limit: 1, direction: :backward)

      assert filler_id == filler.id

      late =
        case variant do
          :matching -> shared
          :conflicting -> %Event{shared | data: %{"version" => "late-conflict"}}
        end

      append_target!(target, late)

      assert {:ok, %{events: [%Event{id: ^shared_id}], next_cursor: nil}} =
               Events.get_history_page(agent_id,
                 limit: 1,
                 direction: :backward,
                 cursor: cursor
               )
    end
  end

  test "legacy identity is global authority for equal cross-source duplicates" do
    %{target: target} = DurableEventLog.start!()
    agent_id = unique_id("equal_identity")
    shared_id = unique_id("shared_event")
    timestamp = ~U[2026-08-05 12:00:00Z]

    shared =
      archive_event(agent_id, shared_id,
        timestamp: timestamp,
        data: %{"same" => true}
      )

    append_legacy!(shared)

    predecessor =
      append_target!(
        target,
        archive_event(agent_id, unique_id("durable_predecessor"),
          timestamp: DateTime.add(timestamp, -1, :second)
        )
      )

    append_target!(target, shared)

    assert {:ok, events} = Events.get_history(agent_id, limit: 10)
    assert Enum.count(events, &(&1.id == shared_id)) == 1
    assert Enum.map(events, & &1.id) == [shared_id, predecessor.id]
    assert {:ok, 2} = Events.count_by_type(agent_id, :knowledge_archived)
  end

  test "a conflicting same ID is detected without counterpart page overlap" do
    %{target: target} = DurableEventLog.start!()
    agent_id = unique_id("identity_conflict")
    shared_id = unique_id("conflicting_event")
    timestamp = ~U[2026-08-05 12:00:00Z]

    append_legacy!(
      archive_event(agent_id, shared_id,
        timestamp: timestamp,
        data: %{"version" => "legacy"}
      )
    )

    predecessors =
      for number <- 1..1_000 do
        archive_event(agent_id, "conflict-prefix-#{number}",
          timestamp: DateTime.add(timestamp, number, :second)
        )
      end

    append_target_batch!(target, predecessors)

    append_target!(
      target,
      archive_event(agent_id, shared_id,
        timestamp: timestamp,
        data: %{"version" => "durable"}
      )
    )

    assert {:error, :archive_event_conflict} =
             Events.get_history_page(agent_id, limit: 1, direction: :forward)
  end

  test "count_by_type traverses every bounded page instead of returning a capped count" do
    DurableEventLog.start!()
    agent_id = unique_id("exact_count")
    base = ~U[2026-08-05 12:00:00Z]

    events =
      for number <- 1..1_007 do
        ordinary_event(agent_id, number, DateTime.add(base, number, :second))
      end

    append_legacy_batch!(events)

    assert {:ok, 1_007} = Events.count_by_type(agent_id, :identity_changed)
    assert {:ok, 0} = Events.count_by_type(agent_id, :knowledge_archived)
  end

  test "backend exceptions, exits, and raw Ecto errors are redacted to one public atom" do
    agent_id = unique_id("redacted_errors")

    for backend <- [RaisingEventLog, ExitingEventLog, RawEctoErrorEventLog] do
      DurableEventLog.lease_target!(%{
        name: unique_name(:failing_archive_target),
        backend: backend,
        opts: []
      })

      assert {:error, :archive_read_unavailable} = Events.get_history(agent_id)
    end
  end

  defp lease_probe_target(probe_ref, target_opts \\ []) do
    DurableEventLog.lease_target!(%{
      name: unique_name(:archive_read_probe),
      backend: ProbeEventLog,
      opts: Keyword.merge([probe_pid: self(), probe_ref: probe_ref], target_opts)
    })
  end

  defp collect_history_pages(agent_id, direction, limit, cursor \\ nil, events \\ []) do
    opts = [direction: direction, limit: limit]
    opts = if cursor, do: Keyword.put(opts, :cursor, cursor), else: opts

    assert {:ok, page} = Events.get_history_page(agent_id, opts)
    ids = Enum.map(page.events, & &1.id)
    events = events ++ ids

    case page.next_cursor do
      nil -> events
      ^cursor -> flunk("archive cursor did not advance")
      next_cursor -> collect_history_pages(agent_id, direction, limit, next_cursor, events)
    end
  end

  defp tamper_cursor(cursor, mutation) do
    [prefix, _encoded_payload, encoded_mac] = String.split(cursor, ".", parts: 3)

    mutated_payload =
      cursor
      |> decode_cursor_payload()
      |> mutation.()
      |> :erlang.term_to_binary([:deterministic])
      |> Base.url_encode64(padding: false)

    Enum.join([prefix, mutated_payload, encoded_mac], ".")
  end

  defp decode_cursor_payload(cursor) do
    [_prefix, encoded_payload, _encoded_mac] = String.split(cursor, ".", parts: 3)

    encoded_payload
    |> Base.url_decode64!(padding: false)
    |> :erlang.binary_to_term([:safe])
  end

  defp drain_probe_messages(probe_ref) do
    receive do
      {:archive_read_probe, ^probe_ref, _operation, _opts} -> drain_probe_messages(probe_ref)
    after
      0 -> :ok
    end
  end

  defp take_probe_messages(probe_ref, messages \\ []) do
    receive do
      {:archive_read_probe, ^probe_ref, _operation, _opts} = message ->
        take_probe_messages(probe_ref, [message | messages])
    after
      0 -> Enum.reverse(messages)
    end
  end

  defp term_contains_binary?(term, sentinel) when is_binary(term),
    do: String.contains?(term, sentinel)

  defp term_contains_binary?(term, sentinel) when is_map(term) do
    Enum.any?(term, fn {key, value} ->
      term_contains_binary?(key, sentinel) or term_contains_binary?(value, sentinel)
    end)
  end

  defp term_contains_binary?(term, sentinel) when is_tuple(term),
    do: term |> Tuple.to_list() |> term_contains_binary?(sentinel)

  defp term_contains_binary?(term, sentinel) when is_list(term),
    do: Enum.any?(term, &term_contains_binary?(&1, sentinel))

  defp term_contains_binary?(_term, _sentinel), do: false

  defp archive_event(agent_id, id, opts) do
    Event.new(
      stream_id(agent_id),
      "knowledge_archived",
      Keyword.get(opts, :data, %{"agent_id" => agent_id}),
      id: id,
      timestamp: Keyword.fetch!(opts, :timestamp)
    )
  end

  defp ordinary_event(agent_id, number, timestamp) do
    Event.new(
      stream_id(agent_id),
      "identity_changed",
      %{"sequence" => number},
      id: "ordinary-#{agent_id}-#{number}",
      timestamp: timestamp
    )
  end

  defp append_legacy!(event) do
    assert {:ok, [persisted]} =
             Persistence.append(:memory_events, ETS, event.stream_id, event)

    persisted
  end

  defp append_legacy_batch!(events) do
    events
    |> Enum.chunk_every(1_000)
    |> Enum.flat_map(fn chunk ->
      assert {:ok, persisted} =
               Persistence.append(:memory_events, ETS, hd(chunk).stream_id, chunk)

      Enum.map(persisted, & &1.id)
    end)
  end

  defp append_target!(target, event) do
    assert {:ok, [persisted]} =
             Persistence.append(
               target.name,
               target.backend,
               event.stream_id,
               event,
               target.opts
             )

    persisted
  end

  defp append_target_batch!(target, events) do
    events
    |> Enum.chunk_every(1_000)
    |> Enum.flat_map(fn chunk ->
      assert {:ok, persisted} =
               Persistence.append(
                 target.name,
                 target.backend,
                 hd(chunk).stream_id,
                 chunk,
                 target.opts
               )

      Enum.map(persisted, & &1.id)
    end)
  end

  defp stream_id(agent_id), do: "memory:#{agent_id}"
  defp unique_id(prefix), do: "#{prefix}_#{System.unique_integer([:positive])}"
  defp unique_name(prefix), do: :"#{prefix}_#{System.unique_integer([:positive])}"
end
