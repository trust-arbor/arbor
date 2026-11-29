Code.require_file("owned_native_test_observer.exs", __DIR__)

defmodule Arbor.Shell.OwnedNativeTestObserverTest do
  use ExUnit.Case, async: true

  alias Arbor.Shell.OwnedNativeTestObserver, as: Observer

  @moduletag :fast

  setup do
    self_pid = String.to_integer(System.pid())
    caller = %{pid: self_pid, euid: 501, started: "current VM", ucomm: "beam.smp"}
    launcher = %{pid: self_pid + 1, euid: 501, started: "same process", ucomm: "arbor_shell_laun"}
    changed = %{launcher | ucomm: "git"}
    initial_rows = %{caller.pid => caller, launcher.pid => launcher}
    fresh_rows = Map.put(initial_rows, launcher.pid, changed)
    path = Path.join(to_string(:code.priv_dir(:arbor_shell)), "arbor_shell_launcher")
    %{major_device: device, inode: inode} = File.stat!(path)

    %{
      launcher: launcher,
      changed: changed,
      initial: initial_rows,
      fresh: fresh_rows,
      native: %{device: device, inode: inode}
    }
  end

  test "an exec before inspecting mappings requires a full fresh scan", context do
    pid = context.launcher.pid

    read_rows =
      metadata_reader([
        {nil, context.initial},
        {pid, %{pid => context.changed}},
        {nil, context.fresh}
      ])

    assert %{scope: :metadata_owned_artifact_launcher_absence_only} =
             Observer.metadata_launcher_absence_checkpoint!(read_rows, fn ^pid -> :unproved end)

    assert_received :metadata_reads_complete
  end

  test "a missing first process lookup does not discard a proved private mapping", context do
    pid = context.launcher.pid

    assert_raise RuntimeError, "private native launcher is still present", fn ->
      Observer.metadata_launcher_absence_checkpoint!(
        metadata_reader([{nil, context.initial}, {pid, %{}}]),
        fn ^pid -> {:ok, [context.native]} end
      )
    end
  end

  test "an exec at the first lookup does not discard a proved private mapping", context do
    pid = context.launcher.pid

    assert_raise RuntimeError, "private native launcher is still present", fn ->
      Observer.metadata_launcher_absence_checkpoint!(
        metadata_reader([{nil, context.initial}, {pid, %{pid => context.changed}}]),
        fn ^pid -> {:ok, [context.native]} end
      )
    end
  end

  test "a missing first lookup with unproved mappings requires a fresh scan", context do
    pid = context.launcher.pid
    fresh = Map.delete(context.initial, pid)
    read_rows = metadata_reader([{nil, context.initial}, {pid, %{}}, {nil, fresh}])

    assert %{scope: :metadata_owned_artifact_launcher_absence_only} =
             Observer.metadata_launcher_absence_checkpoint!(read_rows, fn ^pid -> :unproved end)

    assert_received :metadata_reads_complete
  end

  test "an exec after inspecting a different artifact requires a full fresh scan", context do
    pid = context.launcher.pid
    unrelated = %{context.native | inode: context.native.inode + 1}

    assert %{scope: :metadata_owned_artifact_launcher_absence_only} =
             Observer.metadata_launcher_absence_checkpoint!(
               metadata_reader(post_lookup_change(context)),
               fn ^pid -> {:ok, [unrelated]} end
             )

    assert_received :metadata_reads_complete
  end

  test "a changed first row with a different inode requires a fresh scan", context do
    pid = context.launcher.pid
    unrelated = %{context.native | inode: context.native.inode + 1}

    read_rows =
      metadata_reader([
        {nil, context.initial},
        {pid, %{pid => context.changed}},
        {nil, context.fresh}
      ])

    assert %{scope: :metadata_owned_artifact_launcher_absence_only} =
             Observer.metadata_launcher_absence_checkpoint!(
               read_rows,
               fn ^pid -> {:ok, [unrelated]} end
             )

    assert_received :metadata_reads_complete
  end

  test "a missing confirming row with a different inode requires a fresh scan", context do
    pid = context.launcher.pid
    fresh = Map.delete(context.initial, pid)
    unrelated = %{context.native | inode: context.native.inode + 1}

    read_rows =
      metadata_reader([
        {nil, context.initial},
        {pid, %{pid => context.launcher}},
        {pid, %{}},
        {nil, fresh}
      ])

    assert %{scope: :metadata_owned_artifact_launcher_absence_only} =
             Observer.metadata_launcher_absence_checkpoint!(
               read_rows,
               fn ^pid -> {:ok, [unrelated]} end
             )

    assert_received :metadata_reads_complete
  end

  test "observing the private artifact still fails when process metadata changes", context do
    pid = context.launcher.pid

    assert_raise RuntimeError, "private native launcher is still present", fn ->
      Observer.metadata_launcher_absence_checkpoint!(
        metadata_reader(Enum.take(post_lookup_change(context), 3)),
        fn ^pid -> {:ok, [context.native]} end
      )
    end
  end

  test "observing the private artifact still fails when the confirming row disappears", context do
    pid = context.launcher.pid

    assert_raise RuntimeError, "private native launcher is still present", fn ->
      Observer.metadata_launcher_absence_checkpoint!(
        metadata_reader([{nil, context.initial}, {pid, %{pid => context.launcher}}, {pid, %{}}]),
        fn ^pid -> {:ok, [context.native]} end
      )
    end
  end

  test "a missing confirming row after an unproved mapping requires a fresh scan", context do
    pid = context.launcher.pid
    fresh = Map.delete(context.initial, pid)

    read_rows =
      metadata_reader([
        {nil, context.initial},
        {pid, %{pid => context.launcher}},
        {pid, %{}},
        {nil, fresh}
      ])

    assert %{scope: :metadata_owned_artifact_launcher_absence_only} =
             Observer.metadata_launcher_absence_checkpoint!(read_rows, fn ^pid -> :unproved end)

    assert_received :metadata_reads_complete
  end

  test "ongoing metadata churn leaves absence unproved", context do
    pid = context.launcher.pid
    sample = [{nil, context.initial}, {pid, %{pid => context.changed}}]

    assert_raise RuntimeError,
                 "native launcher metadata changed during every absence check",
                 fn ->
                   Observer.metadata_launcher_absence_checkpoint!(
                     metadata_reader(List.flatten(List.duplicate(sample, 3))),
                     fn ^pid -> :unproved end
                   )
                 end
  end

  test "stable metadata without a proved text mapping still fails", context do
    pid = context.launcher.pid
    rows = %{pid => context.launcher}

    assert_raise RuntimeError, "native launcher text mapping is unproved", fn ->
      Observer.metadata_launcher_absence_checkpoint!(
        metadata_reader([{nil, context.initial}, {pid, rows}, {pid, rows}]),
        fn ^pid -> :unproved end
      )
    end
  end

  test "a matching inode with an unproved device fails with stable metadata", context do
    pid = context.launcher.pid
    rows = %{pid => context.launcher}
    uncertain = %{context.native | device: context.native.device + 1}

    assert_raise MatchError, fn ->
      Observer.metadata_launcher_absence_checkpoint!(
        metadata_reader([{nil, context.initial}, {pid, rows}, {pid, rows}]),
        fn ^pid -> {:ok, [uncertain]} end
      )
    end
  end

  test "a matching inode with an unproved device fails when metadata changes", context do
    pid = context.launcher.pid
    uncertain = %{context.native | device: context.native.device + 1}

    assert_raise MatchError, fn ->
      Observer.metadata_launcher_absence_checkpoint!(
        metadata_reader(post_lookup_change(context)),
        fn ^pid -> {:ok, [uncertain]} end
      )
    end
  end

  defp post_lookup_change(context) do
    pid = context.launcher.pid

    [
      {nil, context.initial},
      {pid, %{pid => context.launcher}},
      {pid, %{pid => context.changed}},
      {nil, context.fresh}
    ]
  end

  defp metadata_reader(rows) do
    key = make_ref()
    Process.put(key, rows)

    fn pid ->
      [{^pid, sample} | remaining] = Process.get(key)
      Process.put(key, remaining)
      if remaining == [], do: send(self(), :metadata_reads_complete)
      sample
    end
  end
end
