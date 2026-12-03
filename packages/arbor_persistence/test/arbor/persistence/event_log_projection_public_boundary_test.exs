defmodule Arbor.Persistence.EventLogProjectionPublicBoundaryTest do
  @moduledoc """
  The projection primitive as consumers reach it: through `Arbor.Persistence.EventLog.Client`,
  never by calling backend internals.
  """

  use ExUnit.Case, async: true
  @moduletag :fast
  alias Arbor.Persistence.EventLog.Client, as: EventLogClient
  alias Arbor.Persistence.Event
  alias Arbor.Persistence.EventLog
  alias Arbor.Persistence.EventLog.ETS
  alias Arbor.Persistence.Store.ETS, as: StoreETS

  @timestamp ~U[2026-08-21 00:00:00.000000Z]

  defmodule BlockingEvictionBackend do
    @moduledoc false

    def evict_projected_stream(_stream_id, name: name) when is_atom(name) do
      receive do
        :never -> {:ok, %{evicted: 0}}
      end
    end

    def evict_projected_stream(_stream_id, _unsealed_opts),
      do: {:error, :invalid_precondition}
  end

  setup do
    {:ok, name: start_projection()}
  end

  describe "supports_projection?/1" do
    test "is true only for a backend exporting project_committed_events/2" do
      assert EventLogClient.supports_projection?(ETS)
      refute EventLogClient.supports_projection?(StoreETS)
      refute EventLogClient.supports_projection?(:not_a_module)
      refute EventLogClient.supports_projection?(nil)
      refute EventLogClient.supports_projection?("Elixir.Nope")
    end
  end

  describe "project_committed_events/4" do
    test "projects already-committed events at their exact positions", %{name: name} do
      events = [
        event(id: "evt_a", stream_id: "alpha", event_number: 4, global_position: 88),
        event(id: "evt_b", stream_id: "alpha", event_number: 5, global_position: 91)
      ]

      assert {:ok, %{projected: 2, skipped: 0}} =
               EventLogClient.project_committed_events(name, ETS, events)

      assert {:ok, [first, second]} = EventLogClient.read_stream(name, ETS, "alpha")
      assert {first.event_number, first.global_position} == {4, 88}
      assert {second.event_number, second.global_position} == {5, 91}

      assert {:ok, %{projected: 0, skipped: 2}} =
               EventLogClient.project_committed_events(name, ETS, events)
    end

    test "rejects an event above the authoritative EventLog byte ceiling", %{name: name} do
      max_event_bytes = EventLog.admission_byte_limits().event

      oversized =
        event_with_external_size(max_event_bytes + 1,
          id: "evt_oversized",
          event_number: 1,
          global_position: 1
        )

      assert {:error, :projection_event_too_large} =
               EventLogClient.project_committed_events(name, ETS, [oversized])

      assert {:ok, 0} = EventLogClient.event_count(name, ETS)
      assert {:ok, []} = EventLogClient.list_streams(name, ETS)
    end

    test "surfaces the per-surface conflict vocabulary", %{name: name} do
      assert {:ok, _} =
               EventLogClient.project_committed_events(name, ETS, [
                 event(id: "evt_a", event_number: 1, global_position: 1)
               ])

      assert {:error, :global_position_conflict} =
               EventLogClient.project_committed_events(name, ETS, [
                 event(id: "evt_b", event_number: 2, global_position: 1)
               ])

      assert {:error, :stream_position_conflict} =
               EventLogClient.project_committed_events(name, ETS, [
                 event(id: "evt_c", event_number: 1, global_position: 2)
               ])

      assert {:error, :event_id_conflict} =
               EventLogClient.project_committed_events(name, ETS, [
                 event(id: "evt_a", event_number: 1, global_position: 1, data: %{"v" => 2})
               ])
    end

    test "rejects a backend that does not implement projection", %{name: name} do
      assert {:error, :projection_not_supported} =
               EventLogClient.project_committed_events(name, StoreETS, [
                 event(id: "evt_a", event_number: 1, global_position: 1)
               ])

      assert {:error, :projection_not_supported} =
               EventLogClient.project_committed_events(name, NotALoadedModule, [])
    end

    test "rejects an invalid store name and invalid options", %{name: name} do
      events = [event(id: "evt_a", event_number: 1, global_position: 1)]

      assert {:error, :invalid_precondition} =
               EventLogClient.project_committed_events("not_an_atom", ETS, events)

      assert {:error, :invalid_precondition} =
               EventLogClient.project_committed_events(name, ETS, events, %{not: :a_keyword_list})
    end

    test "refuses an authoritative backend without touching it" do
      authoritative = unique_name("el_auth")
      start_supervised!({ETS, name: authoritative}, id: authoritative)

      assert {:error, :projection_mode_required} =
               EventLogClient.project_committed_events(authoritative, ETS, [
                 event(id: "evt_a", event_number: 1, global_position: 1)
               ])

      assert {:ok, 0} = EventLogClient.event_count(authoritative, ETS)
      assert {:ok, []} = EventLogClient.list_streams(authoritative, ETS)
    end
  end

  test "projection, replay, version and eviction use the same store", %{name: name} do
    events = [event(id: "evt_a", event_number: 1, global_position: 1)]

    assert {:ok, %{projected: 1, skipped: 0}} =
             EventLogClient.project_committed_events(name, ETS, events, [])

    assert {:ok, %{projected: 0, skipped: 1}} =
             EventLogClient.project_committed_events(name, ETS, events, [])

    assert {:ok, 1} = EventLogClient.resident_projected_stream_version(name, ETS, "stream", [])
    assert {:ok, %{evicted: 1}} = EventLogClient.evict_projected_stream(name, ETS, "stream", [])
  end

  test "reads through the facade describe resident rows only", %{name: name} do
    assert {:ok, _} =
             EventLogClient.project_committed_events(name, ETS, [
               event(id: "evt_a", stream_id: "alpha", event_number: 2, global_position: 700)
             ])

    assert {:ok, 1} = EventLogClient.event_count(name, ETS)
    assert {:ok, 1} = EventLogClient.stream_count(name, ETS)
    assert {:ok, ["alpha"]} = EventLogClient.list_streams(name, ETS)
    assert EventLogClient.stream_exists?(name, ETS, "alpha")
    assert {:error, :head_unavailable} = EventLogClient.read_stream_head(name, ETS, "alpha")
  end

  test "the facade refuses to assert absence on a projection", %{name: name} do
    assert {:error, :absence_not_supported} =
             EventLogClient.event_stream_absent?(name, ETS, "alpha")
  end

  test "security regression: authoritative stream_version never derives projection authority",
       %{name: name} do
    events = [
      event(id: "evt_low", stream_id: "gapped", event_number: 4, global_position: 40),
      event(id: "evt_high", stream_id: "gapped", event_number: 9, global_position: 90)
    ]

    assert {:ok, %{projected: 2}} =
             EventLogClient.project_committed_events(name, ETS, events)

    assert {:error, :stream_version_unavailable} =
             EventLogClient.stream_version(name, ETS, "gapped")

    assert {:ok, 9} = EventLogClient.resident_projected_stream_version(name, ETS, "gapped")
    assert {:ok, 0} = EventLogClient.resident_projected_stream_version(name, ETS, "missing")
  end

  test "security regression: durable purge cannot evict a resident projection", %{name: name} do
    projected = event(id: "evt_a", event_number: 7, global_position: 41)

    assert {:ok, %{projected: 1}} =
             EventLogClient.project_committed_events(name, ETS, [projected])

    assert {:error, :purge_not_supported} =
             EventLogClient.purge_stream(name, ETS, "stream")

    assert {:ok, [^projected]} = EventLogClient.read_stream(name, ETS, "stream")
    assert {:ok, 7} = EventLogClient.resident_projected_stream_version(name, ETS, "stream")
  end

  test "projection eviction is exact, idempotent, and permits byte-identical re-projection",
       %{name: name} do
    alpha = event(id: "evt_a", stream_id: "alpha", event_number: 7, global_position: 41)
    beta = event(id: "evt_b", stream_id: "beta", event_number: 3, global_position: 42)

    assert {:ok, %{projected: 2}} =
             EventLogClient.project_committed_events(name, ETS, [alpha, beta])

    assert {:ok, %{evicted: 1}} =
             EventLogClient.evict_projected_stream(name, ETS, "alpha")

    assert {:ok, %{evicted: 0}} =
             EventLogClient.evict_projected_stream(name, ETS, "alpha")

    assert {:ok, []} = EventLogClient.read_stream(name, ETS, "alpha")
    assert {:ok, [^beta]} = EventLogClient.read_stream(name, ETS, "beta")
    assert {:ok, 0} = EventLogClient.resident_projected_stream_version(name, ETS, "alpha")

    assert {:ok, %{projected: 1, skipped: 0}} =
             EventLogClient.project_committed_events(name, ETS, [alpha])
  end

  test "projection eviction bounds dispatch and keeps backend projection opts sealed" do
    started_mono = System.monotonic_time(:millisecond)

    assert {:error, :backend_unavailable} =
             EventLogClient.evict_projected_stream(
               :bounded_projection,
               BlockingEvictionBackend,
               "alpha",
               timeout_ms: 25
             )

    elapsed_ms = System.monotonic_time(:millisecond) - started_mono
    assert elapsed_ms >= 10
    assert elapsed_ms < 1_000
  end

  test "projection control APIs reject unsupported backends and invalid inputs", %{name: name} do
    assert {:error, :projection_not_supported} =
             EventLogClient.evict_projected_stream(name, StoreETS, "stream")

    assert {:error, :projection_not_supported} =
             EventLogClient.resident_projected_stream_version(name, StoreETS, "stream")

    assert {:error, :invalid_stream_id} =
             EventLogClient.evict_projected_stream(name, ETS, "")

    assert {:error, :invalid_precondition} =
             EventLogClient.resident_projected_stream_version(name, ETS, "stream", %{bad: :opts})

    assert {:error, :invalid_precondition} =
             EventLogClient.evict_projected_stream(name, ETS, "stream", timeout_ms: 0)

    assert {:error, :invalid_precondition} =
             EventLogClient.evict_projected_stream(name, ETS, "stream", timeout_ms: 60_001)
  end

  test "authoritative mode retains purge and version authority but rejects projection controls" do
    name = unique_name("el_authoritative_boundary")
    start_supervised!({ETS, name: name}, id: name)

    assert {:ok, [_]} =
             EventLogClient.append(name, ETS, "authoritative", [
               Event.new("authoritative", "created", %{"value" => 1})
             ])

    assert {:ok, 1} = EventLogClient.stream_version(name, ETS, "authoritative")

    assert {:error, :projection_mode_required} =
             EventLogClient.resident_projected_stream_version(name, ETS, "authoritative")

    assert {:error, :projection_mode_required} =
             EventLogClient.evict_projected_stream(name, ETS, "authoritative")

    assert :ok = EventLogClient.purge_stream(name, ETS, "authoritative")
    assert {:ok, 0} = EventLogClient.stream_version(name, ETS, "authoritative")
  end

  # --- helpers ---

  defp start_projection do
    name = unique_name("el_projection_boundary")
    start_supervised!({ETS, name: name, mode: :projection}, id: name)
    name
  end

  defp unique_name(prefix) do
    # credo:disable-for-next-line Credo.Check.Security.UnsafeAtomConversion
    :"#{prefix}_#{:erlang.unique_integer([:positive])}"
  end

  defp event(opts) do
    stream_id = Keyword.get(opts, :stream_id, "stream")

    event = %Event{
      id: Keyword.fetch!(opts, :id),
      stream_id: stream_id,
      event_number: Keyword.fetch!(opts, :event_number),
      global_position: Keyword.fetch!(opts, :global_position),
      type: "projected",
      data: Keyword.get(opts, :data, %{"value" => "v"}),
      metadata: %{},
      timestamp: @timestamp
    }

    %Event{event | operation_fingerprint: EventLog.event_fingerprint(stream_id, event)}
  end

  defp event_with_external_size(target_bytes, opts) do
    opts
    |> Keyword.put(:data, %{"blob" => ""})
    |> event()
    |> resize_event(target_bytes)
    |> then(fn %Event{} = event ->
      %Event{
        event
        | operation_fingerprint: EventLog.event_fingerprint(event.stream_id, event)
      }
    end)
  end

  defp resize_event(%Event{} = event, target_bytes) do
    difference = target_bytes - :erlang.external_size(event)

    cond do
      difference == 0 ->
        event

      difference > 0 ->
        blob = event.data["blob"] <> String.duplicate("x", difference)
        resize_event(%Event{event | data: %{"blob" => blob}}, target_bytes)

      true ->
        blob = event.data["blob"]
        keep = byte_size(blob) + difference
        resize_event(%Event{event | data: %{"blob" => binary_part(blob, 0, keep)}}, target_bytes)
    end
  end
end
