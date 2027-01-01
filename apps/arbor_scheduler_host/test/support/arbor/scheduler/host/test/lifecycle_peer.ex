defmodule Arbor.Scheduler.Host.Test.LifecyclePeer do
  @moduledoc false

  # Test-only topology observations reach private children without widening any
  # product boundary or admitting this module into the actual application tree.
  use Boundary, top_level?: true, check: [in: false, out: false], exports: []

  @core_root :"Elixir.Arbor.Scheduler.ApplicationSupervisor"
  @runtime_root :"Elixir.Arbor.Scheduler.Supervisor"
  @host_root Arbor.Scheduler.Host.Supervisor
  @deadline_ms 30_000

  def run(scenario, root) do
    parent = self()

    deadline =
      spawn(fn ->
        receive do
          {:finished, ^parent} -> :ok
        after
          @deadline_ms -> System.halt(124)
        end
      end)

    false = Node.alive?()
    configure(root)
    :ok = Application.load(:arbor_scheduler_host)
    :ok = Application.load(:arbor_scheduler)
    specifications = application_specifications()
    false = :arbor_scheduler in Application.spec(:arbor_scheduler_host, :applications)
    perform(scenario, root)
    ^specifications = application_specifications()
    false = Node.alive?()

    assert_no_upward_apps_started()

    send(deadline, {:finished, parent})
    IO.puts("SCHEDULER_HOST_LIFECYCLE_OK=#{scenario}")
    System.halt(0)
  end

  # Build only these explicit passive inputs. Constructing the owned boot
  # fixture must not mutate the builder VM's application env or copy credentials.
  def boot_fixture_config(root) do
    base = Config.Reader.read!(Path.join(root, "core-test-config.exs"), env: :test, target: :host)

    # Keep actual Host dependencies and application callbacks. This is an
    # explicit passive fixture composition, not full product/release evidence.
    overrides = [
      arbor_scheduler: [start_children: false],
      arbor_scheduler_host: [core_restart_type: :temporary],
      arbor_persistence_host: [start_children: false],
      arbor_persistence: [
        contract_modules: %{
          record: Arbor.Contracts.Persistence.Record,
          revision: Arbor.Contracts.Persistence.Revision,
          filter: Arbor.Contracts.Persistence.Filter,
          append_operation: Arbor.Contracts.Persistence.AppendOperation
        }
      ],
      arbor_kernel: [
        kernel_runtime: [
          start_profile: :activation_only,
          boot_profile: [
            manifest_bytes: File.read!(Path.join(root, "boot_profile_manifest.json")),
            signature_bytes: File.read!(Path.join(root, "boot_profile_signature.json")),
            trusted_signers: [
              %{
                "signer_id" => "installer.arbor",
                "key_id" => "37eb0623867f14c690e51a9e24c55fd98ae4b353a00cd3a37ec953330ddda395",
                "public_key" => "347f4f2c0221027fb01086e2d5b8ee0264ae43ddb99aea3dacf04ce0331f89b8"
              }
            ],
            expected_release_id: "arbor.platform.release.1",
            expected_profile_id: "safe_recovery",
            expected_revocation_input_id: "revocation.platform.1",
            expected_payload_digests: [
              %{
                "id" => "payload.kernel",
                "sha256" => String.duplicate("1", 64)
              },
              %{
                "id" => "payload.kernel_runtime",
                "sha256" => String.duplicate("2", 64)
              }
            ],
            min_boot_epoch: 1,
            revoked_signer_key_ids: [],
            revoked_platform_key_ids: []
          ]
        ]
      ]
    ]

    base
    |> Keyword.merge(overrides, fn _app, left, right -> Keyword.merge(left, right) end)
    |> Enum.sort()
  end

  defp configure(root) do
    for {app, entries} <- boot_fixture_config(root), {key, value} <- entries do
      Application.put_env(app, key, value, persistent: true)
    end

    :ok
  end

  defp perform("full_core_topology", root), do: full_core_topology(root)
  defp perform(scenario, _root), do: perform(scenario)

  defp perform("start_stop_retry_" <> restart_type) do
    type =
      case restart_type do
        "temporary" -> :temporary
        "transient" -> :transient
      end

    Application.put_env(:arbor_scheduler_host, :core_restart_type, type)
    nil = Process.whereis(@core_root)
    {:ok, started} = Application.ensure_all_started(:arbor_scheduler_host, :temporary)
    true = :arbor_scheduler_host in started
    true = :arbor_scheduler in started_apps()
    assert_normal_host_dependencies_started()
    first = core_identity(type)
    host = host_identity()
    false = host in Tuple.to_list(first)
    :ok = Application.stop(:arbor_scheduler_host)
    nil = Process.whereis(@host_root)
    false = Process.alive?(host)
    ^first = core_identity(type)

    {:ok, [:arbor_scheduler_host]} =
      Application.ensure_all_started(:arbor_scheduler_host, :temporary)

    true = host_identity() != host
    ^first = core_identity(type)
    :ok = Application.stop(:arbor_scheduler_host)
    ^first = core_identity(type)
  end

  defp perform("preexisting_mismatch") do
    start_normal_host_dependencies()
    {:ok, _} = Application.ensure_all_started(:arbor_scheduler, :temporary)
    first = core_identity(:temporary)

    {:ok, [:arbor_scheduler_host]} =
      Application.ensure_all_started(:arbor_scheduler_host, :temporary)

    ^first = core_identity(:temporary)
    :ok = Application.stop(:arbor_scheduler_host)

    Application.put_env(:arbor_scheduler_host, :core_restart_type, :transient)
    :scheduler_core_restart_type_mismatch = host_failure(start_host())
    ^first = core_identity(:temporary)
    nil = Process.whereis(@host_root)

    Application.put_env(:arbor_scheduler_host, :core_restart_type, :temporary)
    Application.put_env(:arbor_scheduler, :start_children, true)
    :scheduler_core_restart_type_mismatch = host_failure(start_host())
    {:error, :scheduler_runtime_contract_mismatch} = Arbor.Scheduler.validate_running()
    true = core_processes_live?(first)
    nil = Process.whereis(@host_root)

    Application.put_env(:arbor_scheduler, :start_children, false)
    ^first = core_identity(:temporary)
    {:ok, [:arbor_scheduler_host]} = start_host()
    ^first = core_identity(:temporary)
  end

  defp perform("rollback_new_core") do
    start_normal_host_dependencies()
    before = started_apps()
    peers = peer_roots()
    nil = Process.whereis(@core_root)
    occupier = occupy_host_name()
    {core_application, _args} = Application.spec(:arbor_scheduler, :mod)
    Code.ensure_loaded!(core_application)

    1 =
      :erlang.trace_pattern({core_application, :start, 2}, [{:_, [], [{:return_trace}]}], [:local])

    :erlang.trace(:new, true, [:call, {:tracer, self()}])
    {:already_started, ^occupier} = host_failure(start_host())

    core_pid =
      receive do
        {:trace, _caller, :return_from, {^core_application, :start, 2}, {:ok, pid}} -> pid
      after
        5_000 -> raise "actual Core startup return was not observed"
      end

    :erlang.trace(:new, false, [:call])
    :erlang.trace_pattern({core_application, :start, 2}, false, [:local])
    false = Process.alive?(core_pid)
    nil = Process.whereis(@core_root)
    ^before = started_apps()
    ^peers = peer_roots()
    true = Process.alive?(occupier)
    release_host_name(occupier)
    {:ok, _} = start_host()
    true = elem(core_identity(:temporary), 0) != core_pid
    ^peers = peer_roots()
  end

  defp perform("preserve_preexisting_core") do
    start_normal_host_dependencies()
    {:ok, _} = Application.ensure_all_started(:arbor_scheduler, :temporary)
    first = core_identity(:temporary)
    peers = peer_roots()
    occupier = occupy_host_name()
    {:already_started, ^occupier} = host_failure(start_host())
    ^first = core_identity(:temporary)
    ^peers = peer_roots()
    release_host_name(occupier)
    {:ok, [:arbor_scheduler_host]} = start_host()
    ^first = core_identity(:temporary)
    ^peers = peer_roots()
  end

  defp perform("invalid_restart_type") do
    start_normal_host_dependencies()
    peers = peer_roots()

    for type <- [:missing, nil, :unknown, "temporary"] do
      if type == :missing,
        do: Application.delete_env(:arbor_scheduler_host, :core_restart_type),
        else: Application.put_env(:arbor_scheduler_host, :core_restart_type, type)

      {:invalid_scheduler_core_restart_type, :core_restart_type} = host_failure(start_host())
      nil = Process.whereis(@core_root)
      nil = Process.whereis(@host_root)
      ^peers = peer_roots()
    end
  end

  defp perform("permanent_core_abnormal_exit" = scenario) do
    {{core, _runtime, _owner}, _host, _peers} = start_for_core_exit(:permanent)
    IO.puts("SCHEDULER_HOST_LIFECYCLE_BEFORE_KILL=#{scenario}")
    true = Process.exit(core, :kill)

    # Only OTP may terminate this VM successfully for this scenario. Returning
    # here would print the ordinary success marker; the existing child deadline
    # exits 124 if application_controller never terminates the owned VM.
    receive do
    after
      @deadline_ms -> raise "permanent Core death did not terminate its owned VM"
    end
  end

  defp perform("temporary_core_abnormal_exit" = scenario) do
    {first, host, peers} = start_for_core_exit(:temporary)
    {core, runtime, owner} = first
    master = :application_controller.get_master(:arbor_scheduler)
    true = is_pid(master) and Process.alive?(master)
    core_monitor = Process.monitor(core)
    master_monitor = Process.monitor(master)
    IO.puts("SCHEDULER_HOST_LIFECYCLE_BEFORE_KILL=#{scenario}")
    true = Process.exit(core, :kill)

    receive do
      {:DOWN, ^core_monitor, :process, ^core, :killed} -> :ok
    after
      5_000 -> raise "temporary Core root did not die abnormally"
    end

    receive do
      {:DOWN, ^master_monitor, :process, ^master, :killed} -> :ok
    after
      5_000 -> raise "temporary Core application master did not finish teardown"
    end

    await_core_stopped(System.monotonic_time(:millisecond) + 5_000)
    nil = Process.whereis(@core_root)
    nil = Process.whereis(@runtime_root)
    false = Enum.any?([core, runtime, owner], &Process.alive?/1)
    {:error, :scheduler_runtime_contract_unavailable} = Arbor.Scheduler.validate_running()
    ^host = host_identity()
    ^peers = peer_roots()
    true = MapSet.member?(started_apps(), :arbor_scheduler_host)
    assert_normal_host_dependencies_started()
  end

  defp start_for_core_exit(type) do
    specifications = application_specifications()
    Application.put_env(:arbor_scheduler_host, :core_restart_type, type)
    nil = Process.whereis(@core_root)
    {:ok, started} = start_host()
    true = :arbor_scheduler_host in started
    true = MapSet.member?(started_apps(), :arbor_scheduler)
    assert_normal_host_dependencies_started()
    first = core_identity(type)
    host = host_identity()
    false = host in Tuple.to_list(first)
    ^specifications = application_specifications()
    false = Node.alive?()
    assert_no_upward_apps_started()
    {first, host, peer_roots()}
  end

  defp await_core_stopped(deadline) do
    if MapSet.member?(started_apps(), :arbor_scheduler) do
      if System.monotonic_time(:millisecond) >= deadline do
        raise "application_controller still reports temporary Core running"
      end

      receive do
      after
        10 -> await_core_stopped(deadline)
      end
    else
      :ok
    end
  end

  defp full_core_topology(root) do
    start_normal_host_dependencies()
    :ok = Arbor.Security.TestBootstrap.start!()
    :ok = Arbor.Trust.TestSupport.Runtime.restore_runtime_fixture()
    peers = peer_roots()
    nil = Process.whereis(@core_root)
    nil = Process.whereis(Arbor.Persistence.Repo)
    Ecto.Adapters.SQLite3 = Arbor.Persistence.Repo.__adapter__()
    database = Path.join(root, "data/full-core.sqlite3")
    false = File.exists?(database)

    repo_opts = [
      database: database,
      pool: DBConnection.ConnectionPool,
      pool_size: 1,
      busy_timeout: 5_000,
      journal_mode: :wal
    ]

    Application.put_env(:arbor_persistence_host, Arbor.Persistence.Repo, repo_opts)

    {:ok, repo_owner} =
      Supervisor.start_link([{Arbor.Persistence.Repo, repo_opts}], strategy: :one_for_one)

    [{Arbor.Persistence.Repo, repo, :supervisor, _modules}] =
      Supervisor.which_children(repo_owner)

    ^repo = Process.whereis(Arbor.Persistence.Repo)
    true = Process.alive?(repo_owner) and Process.alive?(repo)
    DBConnection.ConnectionPool = Arbor.Persistence.Repo.config()[:pool]
    ^database = Arbor.Persistence.Repo.config()[:database]
    migrations = Application.app_dir(:arbor_persistence_host, "priv/repo/migrations")
    [_ | _] = Ecto.Migrator.run(Arbor.Persistence.Repo, migrations, :up, all: true, log: false)

    Application.put_env(:arbor_scheduler, Oban,
      repo: Arbor.Persistence.Repo,
      engine: Oban.Engines.Lite,
      notifier: Oban.Notifiers.PG,
      prefix: false,
      testing: :manual,
      queues: false,
      plugins: false
    )

    Application.put_env(:arbor_scheduler, :start_children, true)
    Application.put_env(:arbor_scheduler_host, :core_restart_type, :temporary)
    {:ok, [:arbor_scheduler_host]} = start_host()
    first = {core, runtime, journal} = core_identity(:temporary)
    host = host_identity()
    false = host in Tuple.to_list(first)
    false = repo_owner in Tuple.to_list(first)
    false = repo in Tuple.to_list(first)

    # Pinned OTP lists these static children in reverse startup order, as the
    # owning Security test bootstrap also checks. JournalOwner starts first.
    [
      {Arbor.Scheduler.RuntimeSupervisor, ^runtime, :supervisor, _runtime_modules},
      {Arbor.Scheduler.RunLease.JournalOwner, ^journal, :worker, _journal_modules}
    ] = Supervisor.which_children(core)

    children = Supervisor.which_children(runtime)

    [
      Oban,
      Arbor.Scheduler.RunIdentityReaper,
      Arbor.Scheduler.RunLeaseSupervisor,
      Arbor.Scheduler.Identity
    ] = Enum.map(children, &elem(&1, 0))

    for {_id, pid, _type, _modules} <- children do
      true = is_pid(pid) and Process.alive?(pid)
    end

    {Arbor.Scheduler.Identity, identity, :worker, _identity_modules} =
      List.keyfind(children, Arbor.Scheduler.Identity, 0)

    {:ok, ^identity} =
      Arbor.Custody.supervised_registered_child_pid(
        :arbor_scheduler,
        [Arbor.Scheduler.RuntimeSupervisor, Arbor.Scheduler.Identity],
        Arbor.Scheduler.Identity
      )

    # validate_running compares the retained descriptor with the currently
    # selected full profile; it does not expose the private descriptor itself.
    true = Application.fetch_env!(:arbor_scheduler, :start_children)
    {:ok, ^journal} = Arbor.Scheduler.validate_running()
    :ok = Arbor.Scheduler.RunIdentityReaper.await_ready()

    required = [
      "arbor://orchestrator/execute/**",
      "arbor://security/identity/register",
      "arbor://security/grant/**",
      "arbor://security/revoke/**",
      "arbor://security/identity/deregister/**"
    ]

    %{
      state: :dormant,
      principal_id: principal,
      missing_capabilities: ^required,
      reason: {:capability_provision_failed, {:scheduler_capability_not_provisioned, missing}}
    } = Arbor.Scheduler.Identity.status()

    true = is_binary(principal) and byte_size(principal) > 0
    true = missing == hd(required)
    {:ok, []} = Arbor.Security.list_capabilities(principal)
    {:error, {:scheduler_identity_dormant, _reason}} = Arbor.Scheduler.Identity.await_ready()

    {Oban, oban, :supervisor, _oban_modules} = List.keyfind(children, Oban, 0)
    ^oban = Oban.whereis(Oban)

    {:ok, %{start: {Oban, :start_link, [standby_opts]}}} =
      :supervisor.get_childspec(runtime, Oban)

    Arbor.Persistence.Repo = Keyword.fetch!(standby_opts, :repo)
    :manual = Keyword.fetch!(standby_opts, :testing)
    false = Keyword.fetch!(standby_opts, :queues)
    false = Keyword.fetch!(standby_opts, :plugins)

    %{
      repo: Arbor.Persistence.Repo,
      testing: :manual,
      queues: [],
      plugins: []
    } = Oban.config(Oban)

    # With queues/plugins configured false, Runtime.oban_mode calls this
    # equivalent inactive configuration :active. Observe the actual standby
    # options and absence of work instead of asserting that nominal mode tag.
    0 = Arbor.Persistence.Repo.aggregate(Oban.Job, :count)
    [] = DynamicSupervisor.which_children(Arbor.Scheduler.RunLease.DynamicSupervisor)
    active_agents = Arbor.Scheduler.RunLease.active_agent_ids()
    true = active_agents == MapSet.new()
    ^first = core_identity(:temporary)
    ^host = host_identity()
    ^peers = peer_roots()
    true = Process.alive?(repo_owner) and Process.alive?(repo)
    assert_normal_host_dependencies_started()
  end

  defp start_host, do: Application.ensure_all_started(:arbor_scheduler_host, :temporary)

  defp host_failure({:error, {:arbor_scheduler_host, {reason, {module, :start, _args}}}})
       when module == Arbor.Scheduler.Host.Application,
       do: reason

  defp host_failure(_other), do: raise("unexpected Host failure shape")

  defp core_identity(type) do
    pid = Process.whereis(@core_root)
    true = is_pid(pid) and Process.alive?(pid)
    {:ok, :arbor_scheduler} = :application.get_application(pid)
    runtime = Process.whereis(@runtime_root)
    true = is_pid(runtime) and Process.alive?(runtime)
    {:ok, owner} = Arbor.Scheduler.validate_running()
    started = :application_controller.info()[:started]
    [{:arbor_scheduler, ^type}] = Enum.filter(started, &(elem(&1, 0) == :arbor_scheduler))
    {pid, runtime, owner}
  end

  defp core_processes_live?({root, runtime, owner}),
    do: Enum.all?([root, runtime, owner], &(is_pid(&1) and Process.alive?(&1)))

  defp host_identity do
    pid = Process.whereis(@host_root)
    true = is_pid(pid) and Process.alive?(pid)
    {:ok, :arbor_scheduler_host} = :application.get_application(pid)
    pid
  end

  defp start_normal_host_dependencies do
    for app <- Application.spec(:arbor_scheduler_host, :applications) do
      {:ok, _} = Application.ensure_all_started(app, :temporary)
    end

    assert_normal_host_dependencies_started()
  end

  defp assert_normal_host_dependencies_started do
    started = started_apps()

    for app <- Application.spec(:arbor_scheduler_host, :applications) do
      true = MapSet.member?(started, app)
    end
  end

  defp started_apps,
    do: Application.started_applications() |> Enum.map(&elem(&1, 0)) |> MapSet.new()

  defp assert_no_upward_apps_started do
    for app <- [:arbor_actions, :arbor_orchestrator] do
      false = MapSet.member?(started_apps(), app)
    end
  end

  defp peer_roots do
    for name <- [
          :"Elixir.Arbor.KernelRuntime.Supervisor",
          :"Elixir.Arbor.Persistence.Supervisor",
          :"Elixir.Arbor.Security.Supervisor",
          :"Elixir.Arbor.Trust.ApplicationSupervisor"
        ] do
      pid = Process.whereis(name)
      true = is_pid(pid) and Process.alive?(pid)
      {name, pid}
    end
  end

  defp occupy_host_name do
    parent = self()

    pid =
      spawn(fn ->
        true = Process.register(self(), @host_root)
        send(parent, {:host_name_occupied, self()})

        receive do
          :release -> :ok
        end
      end)

    receive do
      {:host_name_occupied, ^pid} -> pid
    after
      5_000 -> raise "Host name collision fixture did not start"
    end
  end

  defp release_host_name(pid) do
    monitor = Process.monitor(pid)
    send(pid, :release)

    receive do
      {:DOWN, ^monitor, :process, ^pid, :normal} -> :ok
    after
      5_000 -> raise "Host name collision fixture did not exit"
    end
  end

  defp application_specifications do
    for app <- [:arbor_scheduler, :arbor_scheduler_host] do
      {app, Application.spec(app, :applications), Application.spec(app, :mod)}
    end
  end
end
