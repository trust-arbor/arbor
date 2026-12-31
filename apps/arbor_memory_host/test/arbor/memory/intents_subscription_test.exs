defmodule Arbor.Memory.IntentsSubscriptionTest do
  use ExUnit.Case, async: false

  alias Arbor.Contracts.Memory.{Intent, Percept}
  alias Arbor.Memory.Intents
  alias Arbor.Signals.TestSupport.Runtime, as: SignalsRuntime

  @moduletag :fast

  test "typed callbacks filter agents and close through their owning facade" do
    :ok = SignalsRuntime.restore_runtime_fixture()
    agent_id = "intent_subscription_#{System.unique_integer([:positive])}"
    parent = self()

    assert {:ok, intents} = Intents.subscribe_to_intents(agent_id, &send(parent, {:intent, &1}))

    assert {:ok, percepts} =
             Intents.subscribe_to_percepts(agent_id, &send(parent, {:percept, &1}))

    on_exit(fn ->
      Intents.unsubscribe(intents)
      Intents.unsubscribe(percepts)
    end)

    intent = Intent.action(:file_read, %{"path" => "/tmp/x"})
    percept = Percept.success(intent.id, %{"result" => "done"})
    intent_id = intent.id
    percept_id = percept.id

    assert :ok = Intents.emit_intent(agent_id <> "_other", intent)
    assert :ok = Intents.emit_percept(agent_id <> "_other", percept)
    refute_receive {:intent, _}, 100
    refute_receive {:percept, _}, 100

    assert :ok = Intents.emit_intent(agent_id, intent)
    assert :ok = Intents.emit_percept(agent_id, percept)
    assert_receive {:intent, %Intent{id: ^intent_id, action: :file_read}}, 1_000

    assert_receive {:percept,
                    %Percept{id: ^percept_id, intent_id: ^intent_id, outcome: :success}},
                   1_000

    assert :ok = Intents.unsubscribe(intents)
    assert :ok = Intents.unsubscribe(percepts)
    assert :ok = Intents.emit_intent(agent_id, intent)
    assert :ok = Intents.emit_percept(agent_id, percept)
    refute_receive {:intent, _}, 100
    refute_receive {:percept, _}, 100
  end

  test "an isolated VM without Signals retains every bridge unavailable error" do
    {:ok, peer, _node} =
      :peer.start(%{
        connection: :standard_io,
        args: [~c"+S", ~c"2:2"],
        wait_boot: 30_000
      })

    on_exit(fn -> :peer.stop(peer) end)

    paths =
      Enum.reject(:code.get_path(), fn path ->
        Path.basename(Path.dirname(List.to_string(path))) == "arbor_signals"
      end)

    assert :ok = :peer.call(peer, :code, :add_paths, [paths, :cache])
    assert {:ok, _} = :peer.call(peer, :application, :ensure_all_started, [:logger])
    refute :peer.call(peer, Code, :ensure_loaded?, [Arbor.Signals])

    intent = Intent.action(:file_read, %{})
    percept = Percept.success(intent.id, %{})

    for {function, args} <- [
          emit_intent: ["agent_isolated", intent],
          emit_percept: ["agent_isolated", percept],
          subscribe_to_intents: ["agent_isolated", &__MODULE__.ignore/1],
          subscribe_to_percepts: ["agent_isolated", &__MODULE__.ignore/1],
          unsubscribe: ["subscription_missing"]
        ] do
      assert {:error, :signals_not_available} = :peer.call(peer, Intents, function, args)
    end
  end

  def ignore(_value), do: :ok
end
