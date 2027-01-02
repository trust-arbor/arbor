# Fresh BEAM: compile the actual port sources and start no Arbor application.
ExUnit.start(autorun: false)

defmodule Arbor.Orchestrator.Engine.Context do
  def get(context, key), do: Map.fetch!(context, key)
end

defmodule Arbor.Signals do
  def durable_emit(category, type, data, opts \\ []) do
    send(self(), {:sink, category, type, data, opts})
    {:error, :sink_unavailable}
  end
end

defmodule Arbor.Historian do
  def read_durable_event_stream(stream, opts) do
    send(self(), {:history, stream, opts})
    {:error, :history_unavailable}
  end
end

defmodule WorkflowObservationFixture do
  def stream_id(id) do
    send(self(), {:stream_id, id})
    if id == :bad_stream, do: raise(ArgumentError, "bad stream")
    "fixture:#{id}"
  end

  def emit(type, data, stream) do
    send(self(), {:emit, type, data, stream})

    case type do
      :raise -> raise ArgumentError, "sink failure"
      :exit -> exit(:sink_exit)
      :throw -> throw(:sink_throw)
      _ -> {:error, :sink_unavailable}
    end
  end

  def read_events(stream, opts) do
    send(self(), {:read_events, stream, opts})
    {:error, :fixture_read_failure}
  end

  def emit_taint_reduced(from, to, reason, scope, actor) do
    send(self(), {:taint, from, to, reason, scope, actor})
    :ok
  end
end

defmodule WorkflowObservationFixtureChecks do
  import ExUnit.Assertions

  def run("unbound") do
    # Neither a broken String.Chars run id nor invalid keyword data is touched.
    assert :ok = Arbor.Orchestrator.Events.dual_emit(%{type: :event, pid: self()}, :invalid_opts)
    assert :ok = Arbor.Orchestrator.Observation.validate_configuration()
    assert {:error, :observation_unavailable} = Arbor.Orchestrator.Events.read_run_events(self())
    assert_raise ArgumentError, fn -> Arbor.Orchestrator.Events.stream_id(self()) end
    # Unbound observation must not inspect this deliberately invalid context.
    assert :ok =
             Arbor.Orchestrator.Observation.emit_taint_reduced(
               :untrusted,
               :derived,
               :test,
               :no_node,
               :invalid_context
             )

    refute_receive _, 0
    IO.puts("UNBOUND_OK")
  end

  def run("configured") do
    assert :ok = Arbor.Orchestrator.Observation.validate_configuration()
    event = %{type: :event, timestamp: :removed, payload: {:value, self()}}
    assert :ok = Arbor.Orchestrator.Events.dual_emit(event, run_id: "run")
    assert_receive first
    assert first == {:stream_id, "run"}
    assert_receive second
    assert {:emit, :event, data, "fixture:run"} = second
    refute Map.has_key?(data, :timestamp)
    assert data.type == :event
    assert is_list(data.payload)

    assert {:error, :fixture_read_failure} =
             Arbor.Orchestrator.Events.read_run_events("run", limit: 2)

    assert_receive first_read
    assert first_read == {:stream_id, "run"}
    assert_receive second_read
    assert second_read == {:read_events, "fixture:run", [limit: 2]}

    assert_raise ArgumentError, "bad stream", fn ->
      Arbor.Orchestrator.Events.dual_emit(%{type: :event}, run_id: :bad_stream)
    end

    assert_receive {:stream_id, :bad_stream}
    refute_receive {:emit, _, _, _}, 0

    assert_raise ArgumentError, "sink failure", fn ->
      Arbor.Orchestrator.Events.dual_emit(%{type: :raise}, [])
    end

    assert catch_exit(Arbor.Orchestrator.Events.dual_emit(%{type: :exit})) == :sink_exit
    assert catch_throw(Arbor.Orchestrator.Events.dual_emit(%{type: :throw})) == :sink_throw

    assert :ok =
             Arbor.Orchestrator.Observation.emit_taint_reduced(
               :untrusted,
               :derived,
               :test,
               {:node, "node"},
               %{"fixture.actor" => "actor"}
             )

    assert_receive {:taint, :untrusted, :derived, :test, {:node, "node"}, "actor"}
    # A runtime env edit cannot replace a compiled provider identity.
    Application.put_env(:arbor_orchestrator, :observation_provider, String)
    assert :ok = Arbor.Orchestrator.Observation.validate_configuration()
    IO.puts("CONFIGURED_OK")
  end

  def run("invalid") do
    assert {:error, :invalid_workflow_observation} =
             Arbor.Orchestrator.Observation.validate_configuration()

    assert_raise ArgumentError, fn -> Arbor.Orchestrator.Events.dual_emit(%{type: :event}) end
    Code.require_file(Path.expand("../../lib/arbor/orchestrator/application.ex", __DIR__))

    assert {:error, :invalid_workflow_observation} =
             Arbor.Orchestrator.Application.start(:normal, [])

    assert Process.whereis(Arbor.Orchestrator.Supervisor) == nil
    IO.puts("INVALID_OK")
  end

  def run("host") do
    host = Arbor.Orchestrator.Host.Observation
    assert host.stream_id(nil) == "orchestrator:pipeline:unknown"
    assert host.stream_id("run") == "orchestrator:pipeline:run"
    assert_raise Protocol.UndefinedError, fn -> host.stream_id(self()) end
    assert {:error, :sink_unavailable} = host.emit(:event, %{key: :value}, "stream")
    assert_receive {:sink, :orchestrator, :event, %{key: :value}, [stream_id: "stream"]}
    assert {:error, :history_unavailable} = host.read_events("stream", limit: 3)
    assert_receive {:history, "stream", [limit: 3]}

    assert {:error, :sink_unavailable} =
             host.emit_taint_reduced(:untrusted, :derived, :test, {:node, nil}, "actor")

    assert_receive {:sink, :security, :taint_reduced, with_node, []}

    assert with_node == %{
             from_level: :untrusted,
             to_level: :derived,
             reason: :test,
             node_id: nil,
             agent_id: "actor"
           }

    assert {:error, :sink_unavailable} =
             host.emit_taint_reduced(:untrusted, :derived, :verified_pipeline, :no_node, "actor")

    assert_receive {:sink, :security, :taint_reduced, without_node, []}

    assert without_node == %{
             from_level: :untrusted,
             to_level: :derived,
             reason: :verified_pipeline,
             agent_id: "actor"
           }

    IO.puts("HOST_OK")
  end
end

[scenario] = System.argv()

case scenario do
  "configured" ->
    Application.put_env(:arbor_orchestrator, :observation_provider, WorkflowObservationFixture)
    Application.put_env(:arbor_orchestrator, :observation_actor_key, "fixture.actor")

  "invalid" ->
    Application.put_env(:arbor_orchestrator, :observation_provider, String)

  "unbound" ->
    :ok

  "host" ->
    :ok
end

root = Path.expand("../..", __DIR__)

for file <- [
      "lib/arbor/contracts/workflow/observation.ex",
      "lib/arbor/orchestrator/host/observation.ex",
      "lib/arbor/orchestrator/observation.ex",
      "lib/arbor/orchestrator/json_safe.ex",
      "lib/arbor/orchestrator/events.ex"
    ] do
  path = Path.join(root, file)
  if File.exists?(path), do: Code.require_file(path)
end

WorkflowObservationFixtureChecks.run(scenario)
