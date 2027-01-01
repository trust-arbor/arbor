defmodule Arbor.Scheduler.Host.Test.BootObserver do
  @moduledoc false

  use Boundary, top_level?: true, check: [in: false, out: false], exports: []

  @core_root :"Elixir.Arbor.Scheduler.ApplicationSupervisor"
  @runtime_root :"Elixir.Arbor.Scheduler.Supervisor"
  @runtime_child :"Elixir.Arbor.Scheduler.RuntimeSupervisor"
  @journal_owner :"Elixir.Arbor.Scheduler.RunLease.JournalOwner"
  @journal_table :"Elixir.Arbor.Scheduler.RunLease.StateOwner"
  @host_root Arbor.Scheduler.Host.Supervisor
  @deadline_ms 30_000

  def before_host(root, restart_type) when restart_type in [:permanent, :temporary] do
    spawn(fn ->
      receive do
      after
        @deadline_ms -> System.halt(124)
      end
    end)

    false = Node.alive?()
    {:"Elixir.Arbor.Scheduler.Application", []} = Application.spec(:arbor_scheduler, :mod)
    {Arbor.Scheduler.Host.Application, []} = Application.spec(:arbor_scheduler_host, :mod)
    false = MapSet.member?(started_apps(), :arbor_scheduler)
    false = MapSet.member?(started_apps(), :arbor_scheduler_host)
    [] = controller_entries(:arbor_scheduler)

    names = Application.spec(:arbor_scheduler, :modules) ++ [@core_root, @runtime_root]

    for name <- Enum.uniq(names) do
      nil = Process.whereis(name)
      :undefined = :ets.whereis(name)
    end

    :undefined = :ets.whereis(:"Elixir.Arbor.Scheduler.Identity.Custody")
    assert_fixture_scope()
    assert_normal_dependencies_started()

    write_receipt(root, "before-host.json", %{
      phase: :before_host,
      restart_type: restart_type,
      core_loaded: true,
      core_started: false,
      host_started: false,
      own_named_resources_absent: true,
      normal_dependencies: Application.spec(:arbor_scheduler_host, :applications),
      scope: :passive_standalone_peers_actual_apps
    })

    IO.puts("SCHEDULER_HOST_BOOT_BEFORE=#{restart_type}")
    :ok
  end

  def after_host(root, restart_type) when restart_type in [:permanent, :temporary] do
    # This apply runs in init. Asking init for its status here would deadlock
    # boot; only the spawned observer waits for the final boot instruction.
    spawn(fn ->
      try do
        await_boot_complete(System.monotonic_time(:millisecond) + @deadline_ms)
        observe_started(root, restart_type)
        IO.puts("SCHEDULER_HOST_BOOT_SCRIPT_OK=#{restart_type}")
        System.halt(0)
      rescue
        exception ->
          IO.puts(:stderr, "SCHEDULER_HOST_BOOT_FAILED=#{Exception.message(exception)}")
          System.halt(1)
      catch
        kind, reason ->
          IO.puts(:stderr, "SCHEDULER_HOST_BOOT_FAILED=#{inspect({kind, reason})}")
          System.halt(1)
      end
    end)

    :ok
  end

  defp observe_started(root, restart_type) do
    false = Node.alive?()
    assert_fixture_scope()
    assert_normal_dependencies_started()
    specifications = application_specifications()
    core = core_identity(restart_type)
    host = host_identity()
    [{:arbor_scheduler_host, :permanent}] = controller_entries(:arbor_scheduler_host)
    false = host in Tuple.to_list(core)

    :ok = Application.stop(:arbor_scheduler_host)
    nil = Process.whereis(@host_root)
    false = Process.alive?(host)
    ^core = core_identity(restart_type)
    assert_normal_dependencies_started()

    {:ok, [:arbor_scheduler_host]} =
      Application.ensure_all_started(:arbor_scheduler_host, :permanent)

    true = host_identity() != host
    [{:arbor_scheduler_host, :permanent}] = controller_entries(:arbor_scheduler_host)
    ^core = core_identity(restart_type)
    ^specifications = application_specifications()
    assert_normal_dependencies_started()
    false = Node.alive?()

    for app <- [:arbor_actions, :arbor_orchestrator] do
      false = MapSet.member?(started_apps(), app)
    end

    write_receipt(root, "after-host.json", %{
      phase: :after_boot,
      restart_type: restart_type,
      core: core |> Tuple.to_list() |> Enum.map(&inspect/1),
      core_reused: true,
      host_restarted: true,
      host_restart_type: :permanent,
      passive_runtime_children: [],
      app_specifications_unchanged: true,
      distribution: false,
      scope: :passive_standalone_peers_actual_apps
    })
  end

  defp core_identity(restart_type) do
    core = Process.whereis(@core_root)
    runtime = Process.whereis(@runtime_root)
    true = is_pid(core) and Process.alive?(core)
    true = is_pid(runtime) and Process.alive?(runtime)
    {:ok, :arbor_scheduler} = :application.get_application(core)
    {:ok, :arbor_scheduler} = :application.get_application(runtime)
    {:ok, owner} = Arbor.Scheduler.validate_running()
    [{:arbor_scheduler, ^restart_type}] = controller_entries(:arbor_scheduler)
    ^owner = :ets.info(@journal_table, :owner)

    children =
      core |> Supervisor.which_children() |> Map.new(fn {id, pid, _, _} -> {id, pid} end)

    2 = map_size(children)
    ^owner = Map.fetch!(children, @journal_owner)
    ^runtime = Map.fetch!(children, @runtime_child)
    [] = Supervisor.which_children(runtime)
    master = :application_controller.get_master(:arbor_scheduler)
    {^core, _} = :application_master.get_child(master)
    {core, runtime, owner}
  end

  defp host_identity do
    host = Process.whereis(@host_root)
    true = is_pid(host) and Process.alive?(host)
    {:ok, :arbor_scheduler_host} = :application.get_application(host)
    master = :application_controller.get_master(:arbor_scheduler_host)
    {^host, _} = :application_master.get_child(master)
    [] = Supervisor.which_children(host)
    host
  end

  defp assert_fixture_scope do
    false = Application.fetch_env!(:arbor_scheduler, :start_children)
    nil = Application.fetch_env!(:arbor_capabilities, :runtime_host)
    nil = Application.fetch_env!(:arbor_trust, :runtime_host)
  end

  defp assert_normal_dependencies_started do
    started = started_apps()

    for app <- Application.spec(:arbor_scheduler_host, :applications) do
      true = MapSet.member?(started, app)
    end
  end

  defp controller_entries(app) do
    :application_controller.info()
    |> Keyword.fetch!(:started)
    |> Enum.filter(fn
      {^app, _} -> true
      _ -> false
    end)
  end

  defp started_apps,
    do: Application.started_applications() |> Enum.map(&elem(&1, 0)) |> MapSet.new()

  defp application_specifications,
    do: Enum.map([:arbor_scheduler, :arbor_scheduler_host], &{&1, Application.spec(&1)})

  defp await_boot_complete(deadline) do
    case :init.get_status() do
      {:started, _} ->
        :ok

      _ ->
        if System.monotonic_time(:millisecond) >= deadline do
          raise "init did not complete the actual boot script"
        end

        receive do
        after
          10 -> await_boot_complete(deadline)
        end
    end
  end

  defp write_receipt(root, name, receipt),
    do: File.write!(Path.join(root, name), Jason.encode!(receipt), [:exclusive, :sync])
end
