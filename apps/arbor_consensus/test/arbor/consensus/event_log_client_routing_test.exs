defmodule Arbor.Consensus.EventLogClientRoutingTest do
  use ExUnit.Case, async: false

  alias Arbor.Consensus.Coordinator
  alias Arbor.Consensus.EventEmitter
  alias Arbor.Consensus.StateRecovery
  alias Arbor.Consensus.Config
  alias Arbor.Consensus.TestHelpers
  alias Arbor.Contracts.Consensus.Events
  alias Arbor.Persistence.EventLog.ETS

  defmodule RecordingLog do
    def append(stream_id, events, opts) do
      send(Keyword.fetch!(opts, :observer), {:backend_append, stream_id, events, opts})
      Process.sleep(Keyword.get(opts, :delay_ms, 0))
      Keyword.get(opts, :append_reply, {:ok, events})
    end

    def read_stream(stream_id, opts) do
      send(Keyword.fetch!(opts, :observer), {:backend_read, stream_id, opts})
      Process.sleep(Keyword.get(opts, :read_delay_ms, 0))
      Keyword.get(opts, :read_reply, {:ok, []})
    end
  end

  test "malformed non-nil target remains enabled and fails closed" do
    original_strategy = Application.fetch_env(:arbor_consensus, :event_persistence_strategy)

    on_exit(fn ->
      case original_strategy do
        {:ok, value} -> Application.put_env(:arbor_consensus, :event_persistence_strategy, value)
        :error -> Application.delete_env(:arbor_consensus, :event_persistence_strategy)
      end
    end)

    Application.put_env(:arbor_consensus, :event_persistence_strategy, :with_event_log)
    Application.put_env(:arbor_consensus, :event_log, {RecordingLog, observer: self()})

    assert EventEmitter.enabled?()
    assert Config.event_log_enabled?()
    assert {:error, :invalid_event_log} = EventEmitter.emit(proposal_event("invalid_enabled"))
    refute_received {:backend_append, _, _, _}
  end

  test "Coordinator rejects a malformed target before storing a proposal" do
    Application.put_env(:arbor_consensus, :event_log, nil)
    {_pid, coord} = TestHelpers.start_test_coordinator()
    proposal = TestHelpers.build_proposal()

    Application.put_env(:arbor_consensus, :event_log, {RecordingLog, observer: self()})

    assert {:error, :invalid_event_log} =
             Coordinator.submit(proposal, server: coord, human_approval: true)

    assert Coordinator.list_proposals(coord) == []
    assert {:error, :not_found} = Coordinator.get_status(proposal.id, coord)
    refute_received {:backend_append, _, _, _}
  end

  setup do
    original = Application.fetch_env(:arbor_consensus, :event_log)

    on_exit(fn ->
      case original do
        {:ok, value} -> Application.put_env(:arbor_consensus, :event_log, value)
        :error -> Application.delete_env(:arbor_consensus, :event_log)
      end
    end)

    :ok
  end

  test "rejects malformed configured targets before either append or read dispatch" do
    event = proposal_event("invalid_target")

    invalid_targets = [
      :malformed,
      {RecordingLog, []},
      {RecordingLog, name: nil, observer: self()},
      {RecordingLog, name: "not_an_atom", observer: self()},
      {RecordingLog, [name: :one, name: :two, observer: self()]},
      {RecordingLog, %{name: :a, observer: self()}},
      {RecordingLog, [{:name, :a}, {:observer, self()} | :improper]},
      {nil, name: :a, observer: self()},
      {__MODULE__, name: :a, observer: self()}
    ]

    for target <- invalid_targets do
      Application.put_env(:arbor_consensus, :event_log, target)
      assert {:error, :invalid_event_log} = EventEmitter.emit(event)
      assert {:error, :invalid_event_log} = EventEmitter.emit_all([event])
      assert {:error, :invalid_event_log} = StateRecovery.rebuild_from_events(target)
    end

    refute_received {:backend_append, _, _, _}
    refute_received {:backend_read, _, _}
  end

  test "single append sends canonical events and the configured name through the client" do
    id = "single_#{System.unique_integer([:positive])}"
    configure_recording_log()

    assert :ok =
             EventEmitter.emit(proposal_event(id),
               correlation_id: id,
               metadata: %{nested: %{flag: true}}
             )

    assert_received {:backend_append, "arbor:consensus", [event], opts}
    assert Keyword.fetch!(opts, :name) == :consensus_routing_test
    assert event.correlation_id == id
    assert event.data["proposal_id"] == id
    assert event.data["change_type"] == "code_modification"
    assert event.metadata["nested"] == %{"flag" => true}
    assert event.metadata["source_node"] == to_string(node())
  end

  test "batch append preserves both event identities through the client" do
    configure_recording_log()

    ids = [
      "batch_1_#{System.unique_integer([:positive])}",
      "batch_2_#{System.unique_integer([:positive])}"
    ]

    assert :ok = EventEmitter.emit_all(Enum.map(ids, &proposal_event/1))
    assert_received {:backend_append, "arbor:consensus", events, opts}
    assert Keyword.fetch!(opts, :name) == :consensus_routing_test
    assert Enum.map(events, & &1.data["proposal_id"]) == ids
    assert Enum.all?(events, &is_binary(&1.id))
    assert length(Enum.uniq_by(events, & &1.id)) == 2
  end

  test "on-time backend errors propagate for single and batch append" do
    configure_recording_log(append_reply: {:error, :backend_unavailable})
    event = proposal_event("on_time_error")

    assert {:error, :backend_unavailable} = EventEmitter.emit(event)
    assert {:error, :backend_unavailable} = EventEmitter.emit_all([event])
    assert_received {:backend_append, _, _, _}
    assert_received {:backend_append, _, _, _}
  end

  test "late backend result is indeterminate after synchronous dispatch" do
    configure_recording_log(delay_ms: 300, append_timeout_ms: 200)

    assert {:error, {:append_indeterminate, operation}} =
             EventEmitter.emit(proposal_event("late_result"))

    assert operation.stream_id == "arbor:consensus"
    assert_received {:backend_append, "arbor:consensus", [_event], _opts}
  end

  test "named reads preserve both missing-stream forms" do
    for reply <- [{:error, :stream_not_found}, {:ok, []}] do
      target =
        {RecordingLog,
         name: :consensus_routing_test, observer: self(), read_reply: reply, read_delay_ms: 25}

      assert {:ok, %{events_replayed: 0, proposals: %{}}} =
               StateRecovery.rebuild_from_events(target)

      assert_received {:backend_read, "arbor:consensus", opts}
      assert Keyword.fetch!(opts, :name) == :consensus_routing_test
    end
  end

  test "named ETS batch append can be replayed" do
    # credo:disable-for-next-line Credo.Check.Security.UnsafeAtomConversion
    name = :"consensus_routing_#{System.unique_integer([:positive])}"
    {:ok, _pid} = ETS.start_link(name: name)
    Application.put_env(:arbor_consensus, :event_log, {ETS, name: name})

    ids = [
      "replay_1_#{System.unique_integer([:positive])}",
      "replay_2_#{System.unique_integer([:positive])}"
    ]

    assert :ok = EventEmitter.emit_all(Enum.map(ids, &proposal_event/1))
    assert {:ok, state} = StateRecovery.rebuild_from_events({ETS, name: name})
    assert state.events_replayed >= 2
    assert Enum.all?(ids, &Map.has_key?(state.proposals, &1))
  end

  defp configure_recording_log(opts \\ []) do
    target_opts = [name: :consensus_routing_test, observer: self()] ++ opts
    Application.put_env(:arbor_consensus, :event_log, {RecordingLog, target_opts})
  end

  defp proposal_event(id) do
    Events.ProposalSubmitted.new(%{
      proposal_id: id,
      proposer: "agent_1",
      change_type: :code_modification,
      description: "EventLog client route"
    })
  end
end
