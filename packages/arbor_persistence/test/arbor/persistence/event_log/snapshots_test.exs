defmodule Arbor.Persistence.EventLog.SnapshotsTest do
  use ExUnit.Case, async: false

  alias Arbor.Persistence.Event
  alias Arbor.Persistence.EventLog.ETS, as: EventLogETS
  alias Arbor.Persistence.EventLog.Snapshots
  alias Arbor.Persistence.EventLog.Snapshotter
  alias Arbor.Persistence.QueryableStore.ETS, as: SnapshotStore

  test "child entry preserves the worker identity and every option" do
    opts = [
      event_log_name: :snapshots_public_log,
      store: SnapshotStore,
      store_opts: [name: :snapshots_public_store],
      interval_ms: 300_000,
      event_threshold: 1_000,
      retention: 5
    ]

    assert Snapshotter.child_spec(opts) == Snapshots.child_spec(opts)

    assert Supervisor.child_spec({Snapshotter, opts}, []) ==
             Supervisor.child_spec({Snapshots, opts}, [])
  end

  test "take requests a snapshot from a named worker" do
    log_name = :snapshots_public_named_log
    store_name = :snapshots_public_named_store
    worker_name = :snapshots_public_named_worker

    start_supervised!({EventLogETS, name: log_name}, id: log_name)
    start_supervised!({SnapshotStore, name: store_name}, id: store_name)

    assert {:ok, [_]} =
             EventLogETS.append(
               "public-snapshots",
               Event.new("public-snapshots", "created", %{}),
               name: log_name
             )

    opts = [
      name: worker_name,
      event_log_name: log_name,
      store: SnapshotStore,
      store_opts: [name: store_name],
      interval_ms: 600_000,
      event_threshold: 100_000
    ]

    start_supervised!({Snapshots, opts}, id: worker_name)

    assert :ok = Snapshots.take(worker_name)
    assert {:ok, snapshot} = SnapshotStore.get("eventlog_snapshots:snapshot:1", name: store_name)
    assert snapshot.data["global_position"] == 1
  end

  test "take uses the worker's unchanged default registered name" do
    start_supervised!({Snapshots, name: Snapshotter, store: nil, interval_ms: 600_000})

    assert :ok = Snapshots.take()
    assert is_pid(Process.whereis(Snapshotter))
  end
end
