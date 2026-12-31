defmodule Arbor.Memory.Host.SignalProvidersTest do
  use ExUnit.Case, async: true

  @bus_calls [
    {:bus_running?, :bus_running?, []},
    {:healthy?, :healthy?, []},
    {:emit, :emit, [:memory, :fixture, %{agent_id: "a"}]},
    {:emit, :emit, [:memory, :fixture, %{agent_id: "a"}, [source: "fixture:"]]},
    {:subscribe, :subscribe, ["bridge.intent", :handler_placeholder]},
    {:unsubscribe, :unsubscribe, ["subscription"]},
    {:query, :query, [[source: "fixture:", limit: 3]]},
    {:recent, :recent, [[limit: 4]]},
    {:interrupt, :interrupt, ["target", :fixture, [allow_resume: false]]},
    {:interrupted?, :interrupted?, ["target"]},
    {:clear_interrupt, :clear_interrupt, ["target"]},
    {:durable_emit, :durable_emit, [:memory, :fixture, %{agent_id: "a"}, [stream_id: "s"]]},
    {:delete_agent_content, :delete_memory_agent_content, ["a", [timeout: 123]]},
    {:agent_content_absent?, :memory_agent_content_absent?, ["a", [timeout: 456]]}
  ]

  test "fixed host adapters forward exact calls, returns and all fault classes" do
    signal_mfas = Enum.map(@bus_calls, fn {_host_name, name, args} -> {name, length(args)} end)

    source = """
    defmodule Recorder do
      def call(target, name, args) do
        Process.put(:calls, Process.get(:calls, []) ++ [{target, name, args}])
        case Process.get(:fault) do
          :raise -> raise "provider fixture"
          :exit -> exit(:provider_fixture)
          :throw -> throw(:provider_fixture)
          nil -> Process.get(:reply)
        end
      end
    end
    #{facade("Arbor.Signals", signal_mfas)}
    #{facade("Arbor.Signals.Taint", bind_durable_provenance: 2, resolve_durable_provenance: 2)}
    true = Code.ensure_loaded?(Arbor.Memory.Host.SignalBus)
    true = Code.ensure_loaded?(Arbor.Memory.Host.DurableProvenance)
    handler = fn _ -> :ok end
    bus = Enum.map(#{inspect(@bus_calls)}, fn {host_name, target_name, args} ->
      args = Enum.map(args, fn :handler_placeholder -> handler; arg -> arg end)
      {Arbor.Memory.Host.SignalBus, Arbor.Signals, host_name, target_name, args}
    end)
    provenance = for name <- [:bind_durable_provenance, :resolve_durable_provenance],
      do: {Arbor.Memory.Host.DurableProvenance, Arbor.Signals.Taint, name, name, [%{payload: 1}, %{marker: 2}]}
    for {host, target, host_name, target_name, args} <- bus ++ provenance do
      Process.put(:fault, nil)
      for reply <- [{:ok, %{exact: [1, 2]}}, {:error, :exact_refusal}, :unchanged] do
        Process.put(:calls, [])
        Process.put(:reply, reply)
        ^reply = apply(host, host_name, args)
        [{^target, ^target_name, ^args}] = Process.get(:calls)
      end
      for fault <- [:raise, :exit, :throw] do
        Process.put(:calls, [])
        Process.put(:fault, fault)
        result = try do
          apply(host, host_name, args)
          :fault_was_swallowed
        rescue
          error in RuntimeError -> {:raise, Exception.message(error)}
        catch
          kind, reason -> {kind, reason}
        end
        expected = case fault do
          :raise -> {:raise, "provider fixture"}
          kind -> {kind, :provider_fixture}
        end
        ^expected = result
        [{^target, ^target_name, ^args}] = Process.get(:calls)
      end
    end
    [] = for {app, _, _} <- Application.started_applications(),
             String.starts_with?(Atom.to_string(app), "arbor_"), do: app
    IO.puts("fixed-signal-providers-forwarding-ok")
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
    assert output =~ "fixed-signal-providers-forwarding-ok"
  end

  defp facade(module, mfas) do
    definitions =
      Enum.map_join(mfas, "\n", fn {name, arity} ->
        args = if arity == 0, do: "", else: Enum.map_join(1..arity, ", ", &"arg#{&1}")
        "def #{name}(#{args}), do: Recorder.call(__MODULE__, #{inspect(name)}, [#{args}])"
      end)

    "defmodule #{module} do\n#{definitions}\nend\n"
  end
end
