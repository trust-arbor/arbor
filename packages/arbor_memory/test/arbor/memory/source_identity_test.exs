defmodule Arbor.Memory.SourceIdentityTest do
  use ExUnit.Case, async: false

  alias Arbor.Contracts.Memory.{Intent, Percept}
  alias Arbor.Memory.{Bridge, Intents}
  alias Arbor.Memory.Signals, as: MemorySignals

  @prefixes %{memory: "fixture-memory:", bridge: "fixture-bridge:"}
  @fake_signals """
  defmodule Arbor.Signals do
    def healthy?, do: true
    def emit(category, type, data, opts) do
      record({:emit, category, type, data, opts})
      :ok
    end
    def interrupt(target, reason, opts) do
      record({:interrupt, target, reason, opts})
      if Process.get(:mutate_after_interrupt),
        do: Application.put_env(:arbor_memory, :signal_source_prefixes, nil)
      :ok
    end
    def recent(opts), do: query(opts)
    def query(opts) do
      record({:query, opts})
      {:ok, []}
    end
    defp record(effect), do: Process.put(:effects, Process.get(:effects, []) ++ [effect])
  end
  """

  setup do
    prior = Application.fetch_env(:arbor_memory, :signal_source_prefixes)

    on_exit(fn ->
      case prior do
        {:ok, value} -> Application.put_env(:arbor_memory, :signal_source_prefixes, value)
        :error -> Application.delete_env(:arbor_memory, :signal_source_prefixes)
      end
    end)

    :ok
  end

  for topology <- [false, true] do
    @topology topology
    @tag timeout: 120_000
    test "invalid prefix data refuses startup before Memory side effects: #{@topology}" do
      invalid = [
        :absent,
        nil,
        false,
        "not a map",
        [memory: "m:", bridge: "b:"],
        %{},
        %{memory: "m:"},
        %{bridge: "b:"},
        %{memory: "m:", bridge: "b:", extra: true},
        %{"memory" => "m:", "bridge" => "b:"},
        %{memory: "", bridge: "b:"},
        %{memory: "m:", bridge: ""},
        %{memory: 42, bridge: "b:"},
        %{memory: "m:", bridge: false},
        %{memory: <<255>>, bridge: "b:"},
        %{memory: "m:", bridge: <<255>>},
        %{memory: "m:\0", bridge: "b:"},
        %{memory: "m:", bridge: "b:\0"}
      ]

      output =
        peer!("""
        Application.put_env(:arbor_memory, :start_children, #{inspect(@topology)})
        for app <- [:arbor_signals, :arbor_historian, :arbor_llm],
          do: ({:ok, _} = Application.ensure_all_started(app))
        for config <- #{inspect(invalid, limit: :infinity)} do
          unless Process.whereis(Arbor.Memory.Supervisor) == nil and
                   :ets.whereis(:arbor_memory_mutation_admission_runtime) == :undefined and
                   :ets.whereis(:arbor_memory_graphs) == :undefined,
            do: raise("Memory state exists before the case")
          if config == :absent,
            do: Application.delete_env(:arbor_memory, :signal_source_prefixes),
            else: Application.put_env(:arbor_memory, :signal_source_prefixes, config)
          result = Arbor.Memory.Application.start(:normal, [])
          unless result == {:error, :invalid_signal_source_prefixes},
            do: raise("unexpected startup result: " <> inspect(result))
          unless Process.whereis(Arbor.Memory.Supervisor) == nil and
                   :ets.whereis(:arbor_memory_mutation_admission_runtime) == :undefined and
                   :ets.whereis(:arbor_memory_graphs) == :undefined,
            do: raise("invalid configuration created Memory state")
        end
        IO.puts("prefix-start-validation-ok")
        """)

      assert output =~ "prefix-start-validation-ok"
    end
  end

  test "public emissions and historical reads use the same explicit prefixes" do
    {:ok, _} = Application.ensure_all_started(:arbor_signals)
    Application.put_env(:arbor_memory, :signal_source_prefixes, @prefixes)
    agent = "source_#{System.unique_integer([:positive])}"
    intent = Intent.action(:fixture_action, %{})
    assert :ok = Intents.emit_intent(agent, intent)
    assert :ok = Intents.emit_percept(agent, Percept.success(intent.id, %{}))
    assert :ok = Bridge.emit_intent(agent, intent, source: "ignored:")
    assert :ok = MemorySignals.emit_memory_signal(agent, :source_fixture, %{})

    rows = await_rows(@prefixes.bridge <> agent, 3)
    assert Enum.all?(rows, &(&1.source == @prefixes.bridge <> agent))
    await_rows(@prefixes.memory <> agent, 1)
    assert {:ok, [row]} = MemorySignals.query_recent(agent)
    assert row.source == @prefixes.memory <> agent
  end

  test "the product binding retains its existing source bytes" do
    {:ok, _} = Application.ensure_all_started(:arbor_signals)

    Application.put_env(:arbor_memory, :signal_source_prefixes, %{
      memory: "arbor://memory/",
      bridge: "arbor://bridge/"
    })

    assert MemorySignals.memory_source("agent_1") == "arbor://memory/agent_1"
    assert MemorySignals.memory_source("a/b%") == "arbor://memory/a/b%"
    assert MemorySignals.memory_source(42) == "arbor://memory/42"
    assert MemorySignals.memory_source(nil) == "arbor://memory/"
    agent = "product_source_#{System.unique_integer([:positive])}"
    assert :ok = Intents.emit_intent(agent, Intent.action(:fixture_action, %{}))
    assert [row] = await_rows("arbor://bridge/" <> agent, 1)
    assert row.source == "arbor://bridge/" <> agent
  end

  test "missing Signals keeps the earlier unavailable outcomes" do
    output =
      peer!("""
      defmodule Arbor.Signals do
      end
       Application.delete_env(:arbor_memory, :signal_bus_provider)
      Application.delete_env(:arbor_memory, :signal_source_prefixes)
      intent = Arbor.Contracts.Memory.Intent.action(:fixture_action, %{})
      {:error, :signals_not_available} = Arbor.Memory.Intents.emit_intent("a", intent)
      {:error, :signals_not_available} = Arbor.Memory.Intents.emit_percept("a", Arbor.Contracts.Memory.Percept.success(intent.id, %{}))
      {:ok, []} = Arbor.Memory.Signals.query_recent("a")
      IO.puts("prefix-earlier-availability-ok")
      """)

    assert output =~ "prefix-earlier-availability-ok"
  end

  test "invalid post-start maps reach no interrupt, emission or historical query" do
    output =
      peer!(
        @fake_signals <>
          """
          intent = Arbor.Contracts.Memory.Intent.action(:fixture_action, %{})
          for config <- [nil, %{memory: "m:", bridge: ""}, %{memory: "", bridge: "b:"}] do
            Application.put_env(:arbor_memory, :signal_source_prefixes, config)
            operations = [
              fn -> Arbor.Memory.Intents.emit_intent("a", intent) end,
              fn -> Arbor.Memory.Intents.emit_percept("a", Arbor.Contracts.Memory.Percept.success(intent.id, %{})) end,
              fn -> Arbor.Memory.Signals.emit_memory_signal("a", :source_fixture, %{}) end,
              fn -> Arbor.Memory.Signals.query_recent("a") end,
              fn -> Arbor.Memory.Bridge.interrupt("a", "body", :fixture) end
            ]
            results = for operation <- operations do
              try do
                operation.()
                :unexpected_success
              rescue
                ArgumentError -> :rejected
              end
            end
            unless Enum.all?(results, &(&1 == :rejected)) and Process.get(:effects, []) == [],
              do: raise("invalid data reached effects: " <> inspect({results, Process.get(:effects, [])}))
          end
          IO.puts("prefix-dispatch-rejection-ok")
          """
      )

    assert output =~ "prefix-dispatch-rejection-ok"
  end

  test "interrupt captures both sources before dispatch and keeps that snapshot" do
    output =
      peer!(
        @fake_signals <>
          """
          Application.put_env(:arbor_memory, :signal_source_prefixes, %{memory: "m:", bridge: "b:"})
          Process.put(:mutate_after_interrupt, true)
          :ok = Arbor.Memory.Bridge.interrupt("a", "body", :fixture)
          effects = Process.get(:effects)
          case effects do
            [{:interrupt, "body", :fixture, _}, {:emit, :bridge, :interrupt, _, bridge_opts},
             {:emit, :memory, :bridge_interrupt, _, memory_opts}] ->
              unless bridge_opts[:source] == "b:a" and memory_opts[:source] == "m:a",
                do: raise("wrong captured sources: " <> inspect(effects))
            _ -> raise("wrong interrupt effect order: " <> inspect(effects))
          end
          IO.puts("prefix-interrupt-snapshot-ok")
          """
      )

    assert output =~ "prefix-interrupt-snapshot-ok"
  end

  test "existing intent argument matching precedes source configuration" do
    Application.delete_env(:arbor_memory, :signal_source_prefixes)
    assert_raise FunctionClauseError, fn -> Intents.emit_intent("a", :not_an_intent) end
  end

  defp await_rows(source, count, attempts \\ 200)
  defp await_rows(_source, _count, 0), do: flunk("source signal was not observed")

  defp await_rows(source, count, attempts) do
    {:ok, rows} = Arbor.Signals.recent(source: source, limit: 10)

    if length(rows) == count do
      rows
    else
      Process.sleep(10)
      await_rows(source, count, attempts - 1)
    end
  end

  defp peer!(source) do
    suffix = Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)
    runtime = Path.join(System.tmp_dir!(), "memory-source-#{suffix}")
    File.mkdir!(runtime)
    File.chmod!(runtime, 0o700)
    on_exit(fn -> File.rm_rf!(runtime) end)
    allowed = ~w(PATH HOME USER LOGNAME LANG LC_ALL TZ)
    cleared = for {key, _} <- System.get_env(), key not in allowed, do: {key, nil}

    env =
      cleared ++
        [
          {"TMPDIR", runtime},
          {"ARBOR_HOME", Path.join(runtime, "arbor")},
          {"ARBOR_DATA_DIR", Path.join(runtime, "data")},
          {"ERL_FLAGS", "+S 2:2"},
          {"MEMORY_SOURCE_FIXTURE_ROOT", runtime}
        ]

    setup = """
    Application.put_env(:arbor_memory, :signal_bus_provider, Arbor.Memory.Test.SignalBusProvider)
    Application.put_env(:arbor_memory, :durable_provenance_provider, Arbor.Memory.Test.DurableProvenanceProvider)
    root = System.fetch_env!("MEMORY_SOURCE_FIXTURE_ROOT")
    Application.put_env(:arbor_llm, :oauth_store_dir, Path.join(root, "oauth"))
    Application.put_env(:arbor_llm, :oauth_source_files, %{openai: Path.join(root, "no-auth.json")})
    Application.put_env(:arbor_llm, :oauth_cli_files, %{openai: Path.join(root, "no-cli.json"), xai: Path.join(root, "no-xai.json")})
    Application.put_env(:arbor_llm, :discover_local_providers, false)
    """

    paths = Enum.flat_map(:code.get_path(), &["-pa", List.to_string(&1)])

    {output, status} =
      System.cmd(System.find_executable("elixir"), paths ++ ["-e", setup <> source],
        env: env,
        stderr_to_stdout: true
      )

    assert status == 0, output
    output
  end
end
