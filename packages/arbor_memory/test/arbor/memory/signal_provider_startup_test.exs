defmodule Arbor.Memory.SignalProviderStartupTest do
  use ExUnit.Case, async: true

  @bus_callbacks [
    bus_running?: 0,
    healthy?: 0,
    emit: 3,
    emit: 4,
    subscribe: 2,
    unsubscribe: 1,
    query: 1,
    recent: 1,
    interrupt: 3,
    interrupted?: 1,
    clear_interrupt: 1,
    durable_emit: 4,
    delete_agent_content: 2,
    agent_content_absent?: 2
  ]
  @provenance_callbacks [bind_durable_provenance: 2, resolve_durable_provenance: 2]

  for topology <- [false, true],
      {key, partial, error} <- [
        {:signal_bus_provider, Fixture.PartialBus, :invalid_signal_bus_provider},
        {:durable_provenance_provider, Fixture.PartialProvenance,
         :invalid_durable_provenance_provider}
      ] do
    @topology topology
    @key key
    @partial partial
    @error error
    @tag timeout: 120_000
    test "#{key} refuses invalid configuration before startup effects: #{topology}" do
      invalid = [:absent, nil, true, false, "module", 42, %{}, [], @partial, Fixture.Unloaded]

      output =
        peer!("""
        Application.put_env(:arbor_memory, :start_children, #{inspect(@topology)})
        Application.put_env(:arbor_memory, :signal_source_prefixes, %{memory: "m:", bridge: "b:"})
        Application.put_env(:arbor_memory, :signal_bus_provider, Fixture.Bus)
        Application.put_env(:arbor_memory, :durable_provenance_provider, Fixture.Provenance)
        for value <- #{inspect(invalid)} do
          Check.no_memory_effects!()
          if value == :absent,
            do: Application.delete_env(:arbor_memory, #{inspect(@key)}),
            else: Application.put_env(:arbor_memory, #{inspect(@key)}, value)
          result = Arbor.Memory.Application.start(:normal, [])
          unless result == {:error, #{inspect(@error)}},
            do: raise("unexpected startup result for " <> inspect(value) <> ": " <> inspect(result))
          Check.no_memory_effects!()
        end
        IO.puts("invalid-provider-rejected-before-effects")
        """)

      assert output =~ "invalid-provider-rejected-before-effects"
    end
  end

  test "complete configuration is admitted without invoking unavailable services" do
    output =
      peer!("""
      Check.no_memory_effects!()
      Application.put_env(:arbor_memory, :start_children, false)
      Application.put_env(:arbor_memory, :signal_source_prefixes, %{memory: "m:", bridge: "b:"})
      Application.put_env(:arbor_memory, :signal_bus_provider, Fixture.Bus)
      Application.put_env(:arbor_memory, :durable_provenance_provider, Fixture.Provenance)
      # Every provider callback throws: startup validates the interface only.
      {:ok, pid} = Arbor.Memory.Application.start(:normal, [])
      true = Process.whereis(Arbor.Memory.Supervisor) == pid
      :ok = Supervisor.stop(pid)
      IO.puts("provider-configuration-not-service-readiness")
      """)

    assert output =~ "provider-configuration-not-service-readiness"
  end

  defp peer!(body) do
    fixtures =
      provider("Fixture.Bus", @bus_callbacks) <>
        provider("Fixture.PartialBus", List.keydelete(@bus_callbacks, :query, 0)) <>
        provider("Fixture.Provenance", @provenance_callbacks) <>
        provider("Fixture.PartialProvenance", bind_durable_provenance: 2)

    source = """
    #{fixtures}
    defmodule Check do
      def no_memory_effects! do
        for table <- [:arbor_memory_mutation_admission_runtime, :arbor_memory_graphs,
                      :arbor_working_memory, :arbor_preferences, :arbor_self_knowledge,
                      :arbor_identity_rate_limits, :arbor_consolidation_state] do
          unless :ets.whereis(table) == :undefined, do: raise("Memory table created: " <> inspect(table))
        end
        unless Process.whereis(Arbor.Memory.Supervisor) == nil, do: raise("Memory supervisor created")
      end
    end
    true = System.version() == #{inspect(System.version())}
    true = List.to_string(:erlang.system_info(:otp_release)) == #{inspect(List.to_string(:erlang.system_info(:otp_release)))}
    #{body}
    [] = for {app, _, _} <- Application.started_applications(),
             String.starts_with?(Atom.to_string(app), "arbor_"), do: app
    """

    allowed = ~w(PATH HOME USER LOGNAME LANG LC_ALL TZ)
    removed = for {key, _} <- System.get_env(), key not in allowed, do: {key, nil}
    paths = Enum.flat_map(:code.get_path(), &["-pa", List.to_string(&1)])

    {output, status} =
      System.cmd("elixir", paths ++ ["-e", source],
        env: removed ++ [{"ERL_FLAGS", "+S 2:2"}],
        stderr_to_stdout: true
      )

    assert status == 0, output
    output
  end

  defp provider(module, callbacks) do
    functions =
      Enum.map_join(callbacks, "\n", fn {name, arity} ->
        args = if arity == 0, do: "", else: Enum.map_join(1..arity, ", ", &"_arg#{&1}")
        "def #{name}(#{args}), do: throw(:provider_callback_invoked)"
      end)

    "defmodule #{module} do\n#{functions}\nend\n"
  end
end
