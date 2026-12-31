defmodule Arbor.Common.RegistryHostContractTest do
  use ExUnit.Case, async: false

  alias __MODULE__.{ProviderOnly, ScopeOnly, Unbound}

  defmodule Provider do
    @behaviour Arbor.Common.RegistryBase.ConfigProvider

    @impl true
    def registry_distribution_policy, do: read(:policy)

    @impl true
    def registry_lock_core_timeout, do: read(:timeout)

    defp read(key) do
      send(Application.fetch_env!(:arbor_registry, :test_observer), {:provider_read, key})

      case Application.fetch_env!(:arbor_registry, key) do
        :raise -> raise "provider unavailable"
        :exit -> exit(:provider_unavailable)
        :throw -> throw(:provider_unavailable)
        value -> value
      end
    end
  end

  defmodule PartialProvider do
    def registry_distribution_policy, do: nil
  end

  defmodule AllowPolicy do
    def local_zone, do: 2
    def trust_zone(_), do: 0
    def can_resolve?(_, _), do: true
  end

  @fixtures [
    {:Unbound, :registry_host_contract_Unbound, []},
    {:ProviderOnly, :registry_host_contract_ProviderOnly, [config_provider: Provider]},
    {:ScopeOnly, :registry_host_contract_ScopeOnly, [pg_scope: :registry_host_contract_pg]},
    {:Both, :registry_host_contract_Both,
     [config_provider: Provider, pg_scope: :registry_host_contract_pg]},
    {:StoppedScope, :registry_host_contract_StoppedScope,
     [pg_scope: :registry_host_contract_stopped_pg]},
    {:MissingProvider, :registry_host_contract_MissingProvider,
     [config_provider: :registry_host_contract_missing_provider]},
    {:PartialProviderRegistry, :registry_host_contract_PartialProviderRegistry,
     [config_provider: PartialProvider]},
    {:InvalidProvider, :registry_host_contract_InvalidProvider, [config_provider: "invalid"]},
    {:InvalidScope, :registry_host_contract_InvalidScope, [pg_scope: "invalid"]},
    {:Enabled, :registry_host_contract_Enabled, [allow_test_mutations: true]},
    {:Disabled, :registry_host_contract_Disabled, [allow_test_mutations: false]},
    {:Truthy, :registry_host_contract_Truthy, [allow_test_mutations: :yes]},
    {:NilFlag, :registry_host_contract_NilFlag, [allow_test_mutations: nil]},
    {:NumberFlag, :registry_host_contract_NumberFlag, [allow_test_mutations: 1]},
    {:StringFlag, :registry_host_contract_StringFlag, [allow_test_mutations: "true"]},
    {:MapFlag, :registry_host_contract_MapFlag, [allow_test_mutations: %{}]}
  ]

  @fixture_tables Map.new(@fixtures, fn {name, table, _opts} -> {name, table} end)

  for {name, table, opts} <- @fixtures do
    module = Module.concat(__MODULE__, name)

    Module.create(
      module,
      quote do
        use Arbor.Common.RegistryBase, unquote(Macro.escape([table_name: table] ++ opts))
      end,
      Macro.Env.location(__ENV__)
    )
  end

  setup do
    for {key, value} <- [test_observer: self(), policy: AllowPolicy, timeout: 1_234] do
      old = Application.fetch_env(:arbor_registry, key)
      Application.put_env(:arbor_registry, key, value)

      on_exit(fn ->
        case old do
          {:ok, previous} -> Application.put_env(:arbor_registry, key, previous)
          :error -> Application.delete_env(:arbor_registry, key)
        end
      end)
    end

    :ok
  end

  test "provider and pg scope are independent explicit host options" do
    start_supervised!(%{
      id: :registry_host_contract_pg,
      start: {:pg, :start_link, [:registry_host_contract_pg]}
    })

    for name <- [:Unbound, :ProviderOnly, :ScopeOnly, :Both] do
      module = start_registry(name)
      assert :ok = module.register("local", String)
      assert {:ok, String} = module.resolve("local")
      members = :pg.get_members(:registry_host_contract_pg, {:registry, table(name)})
      assert Process.whereis(module) in members == name in [:ScopeOnly, :Both]
    end

    refute_receive {:provider_read, _}
  end

  test "an explicit scope that is not running neither starts it nor prevents local use" do
    assert Process.whereis(:registry_host_contract_stopped_pg) == nil
    module = start_registry(:StoppedScope)
    assert :ok = module.register("local", String)
    assert {:ok, String} = module.resolve("local")
    assert Process.whereis(:registry_host_contract_stopped_pg) == nil
  end

  for {name, error} <- [
        {:MissingProvider, :invalid_registry_config_provider},
        {:PartialProviderRegistry, :invalid_registry_config_provider},
        {:InvalidProvider, :invalid_registry_config_provider},
        {:InvalidScope, :invalid_registry_pg_scope}
      ] do
    test "#{name} refuses startup before allocating registry or authority resources" do
      module = Module.concat(__MODULE__, unquote(name))
      table = table(unquote(name))
      before = owned_tables()

      assert {:stop, unquote(error)} =
               module.init(
                 core_registration_authority: [
                   name: :registry_contract_authority,
                   directory: :registry_contract_directory,
                   application: :registry_contract_host,
                   child_path: [:root, :owner]
                 ]
               )

      assert owned_tables() == before
      assert :ets.whereis(table) == :undefined
      assert Process.whereis(Module.concat(module, Heir)) == nil

      result =
        Task.async(fn ->
          Process.flag(:trap_exit, true)
          module.start_link()
        end)
        |> Task.await()

      assert {:error, unquote(error)} = result
    end
  end

  test "nil pg scope performs no startup pg calls" do
    {result, calls} =
      traced_calls(fn -> Unbound.init([]) end, [
        {:pg, :join, 3},
        {:pg, :monitor, 2},
        {:pg, :get_members, 2}
      ])

    assert {:ok, %{heir_pid: heir}} = result
    on_exit(fn -> if Process.alive?(heir), do: Process.exit(heir, :kill) end)
    assert calls == []
  end

  test "the startup trace observes real pg calls for an explicit running scope" do
    start_supervised!(%{
      id: :registry_host_contract_pg,
      start: {:pg, :start_link, [:registry_host_contract_pg]}
    })

    {result, calls} =
      traced_calls(fn -> ScopeOnly.init([]) end, [
        {:pg, :join, 3},
        {:pg, :monitor, 2},
        {:pg, :get_members, 2}
      ])

    assert {:ok, %{heir_pid: heir}} = result
    on_exit(fn -> if Process.alive?(heir), do: Process.exit(heir, :kill) end)
    group = {:registry, table(:ScopeOnly)}
    assert Enum.any?(calls, &match?({:pg, :join, [:registry_host_contract_pg, ^group, [_]]}, &1))
    assert {:pg, :monitor, [:registry_host_contract_pg, group]} in calls
  end

  test "unbound lock_core retains its default and explicit arities bypass the provider" do
    start_registry(:Unbound)
    start_registry(:ProviderOnly)

    {result, calls} = traced_calls(fn -> Unbound.lock_core() end, [{GenServer, :call, 3}])
    assert result == :ok
    assert {GenServer, :call, [Unbound, :lock_core, 60_000]} in calls

    Application.put_env(:arbor_registry, :timeout, :raise)
    assert :ok = ProviderOnly.lock_core(1_234)

    assert {:error, :invalid_core_registration_authority} =
             ProviderOnly.lock_core("custody", 1_234)

    refute_receive {:provider_read, :timeout}
  end

  test "lock_core reads the current provider timeout on every call" do
    start_registry(:ProviderOnly)

    for timeout <- [1_234, :infinity] do
      Application.put_env(:arbor_registry, :timeout, timeout)
      {result, calls} = traced_calls(fn -> ProviderOnly.lock_core() end, [{GenServer, :call, 3}])
      assert result == :ok
      assert {GenServer, :call, [ProviderOnly, :lock_core, timeout]} in calls
      assert_receive {:provider_read, :timeout}
    end
  end

  test "configured timeout getter faults propagate instead of silently choosing a deadline" do
    start_registry(:ProviderOnly)
    Application.put_env(:arbor_registry, :timeout, :raise)
    assert_raise RuntimeError, "provider unavailable", fn -> ProviderOnly.lock_core() end
    Application.put_env(:arbor_registry, :timeout, :exit)
    assert catch_exit(ProviderOnly.lock_core()) == :provider_unavailable
    Application.put_env(:arbor_registry, :timeout, :throw)
    assert catch_throw(ProviderOnly.lock_core()) == :provider_unavailable
    refute ProviderOnly.core_locked?()
  end

  test "cache policy is read late and getter faults preserve unavailable handling" do
    start_registry(:ProviderOnly)
    expiry = System.monotonic_time(:millisecond) + 30_000

    :sys.replace_state(ProviderOnly, fn state ->
      %{state | remote_cache: %{{"remote", :remote@host} => {String, :remote@host, expiry}}}
    end)

    assert {:ok, String, :remote@host} = cached(ProviderOnly)
    assert_receive {:provider_read, :policy}

    for unavailable <- [nil, :raise, :exit, :throw] do
      Application.put_env(:arbor_registry, :policy, unavailable)
      assert {:error, {:zone_violation, :unavailable, :unavailable}} = cached(ProviderOnly)
      assert Process.alive?(Process.whereis(ProviderOnly))
    end

    Application.put_env(:arbor_registry, :policy, AllowPolicy)
    assert {:ok, String, :remote@host} = cached(ProviderOnly)

    assert {:error, :unauthenticated_remote_resolution} =
             ProviderOnly.resolve("remote", node: :remote@host)

    assert {:error, :unauthenticated_remote_resolution} =
             GenServer.call(ProviderOnly, {:cache_remote, "remote", String, %{}, :remote@host})
  end

  test "only literal true enables both reset and restore" do
    for name <- [
          :Enabled,
          :Disabled,
          :Truthy,
          :NilFlag,
          :NumberFlag,
          :StringFlag,
          :MapFlag,
          :Unbound
        ] do
      module = start_registry(name)
      assert :ok = module.register("original", String)
      snapshot = module.snapshot()
      assert :ok = module.lock_core(1_234)

      if name == :Enabled do
        assert :ok = module.reset()
        assert {:error, :not_found} = module.resolve("original")
        assert :ok = module.restore(snapshot)
        assert {:ok, String} = module.resolve("original")
      else
        assert {:error, :test_only} = module.reset()
        assert {:error, :test_only} = module.restore(snapshot)
        assert {:ok, String} = module.resolve("original")
        assert module.core_locked?()
      end
    end
  end

  defp start_registry(name) do
    module = Module.concat(__MODULE__, name)
    pid = start_supervised!(module)
    heir = :ets.info(table(name), :heir)
    assert :ets.info(table(name), :owner) == pid
    on_exit(fn -> if Process.alive?(heir), do: Process.exit(heir, :kill) end)
    module
  end

  defp table(name), do: Map.fetch!(@fixture_tables, name)

  defp owned_tables do
    :ets.all() |> Enum.filter(&(:ets.info(&1, :owner) == self())) |> MapSet.new()
  end

  defp cached(module), do: GenServer.call(module, {:remote_cache_lookup, "remote", :remote@host})

  # Inspect the actual dispatched timeout without imposing an OS scheduling deadline.
  defp traced_calls(fun, patterns) do
    parent = self()

    pid =
      spawn(fn ->
        receive do
          :run ->
            send(parent, {:traced_result, self(), fun.()})

            receive do
              :stop -> :ok
            end
        end
      end)

    try do
      for pattern <- patterns, do: :erlang.trace_pattern(pattern, true, [:local])
      :erlang.trace(pid, true, [:call, {:tracer, self()}])
      send(pid, :run)
      assert_receive {:traced_result, ^pid, result}, 5_000
      ref = :erlang.trace_delivered(pid)
      assert_receive {:trace_delivered, ^pid, ^ref}, 5_000
      {result, collect_calls(pid, [])}
    after
      if Process.alive?(pid), do: :erlang.trace(pid, false, [:call])
      for pattern <- patterns, do: :erlang.trace_pattern(pattern, false, [:local])
      send(pid, :stop)
    end
  end

  defp collect_calls(pid, calls) do
    receive do
      {:trace, ^pid, :call, call} -> collect_calls(pid, [call | calls])
    after
      0 -> Enum.reverse(calls)
    end
  end
end
