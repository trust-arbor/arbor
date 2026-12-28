defmodule Arbor.Agent.Executor.IntentSubscriptionTest do
  use ExUnit.Case, async: false

  alias Arbor.Agent.Executor
  alias Arbor.Contracts.Memory.Intent
  alias Arbor.Memory.Intents
  alias Arbor.Signals.TestSupport.Runtime, as: SignalsRuntime

  @moduletag :fast

  test "termination closes the Memory-owned subscription and tolerates repeated cleanup" do
    :ok = SignalsRuntime.restore_runtime_fixture()
    agent_id = "executor_subscription_#{System.unique_integer([:positive])}"
    parent = self()

    assert {:ok, subscription} =
             Intents.subscribe_to_intents(agent_id, &send(parent, {:intent, &1}))

    on_exit(fn -> Intents.unsubscribe(subscription) end)

    intent = Intent.action(:file_read, %{})
    assert :ok = Intents.emit_intent(agent_id, intent)
    assert_receive {:intent, %Intent{}}, 1_000

    state = %{intent_subscription: subscription}
    assert :ok = Executor.terminate(:normal, state)
    assert :ok = Intents.emit_intent(agent_id, intent)
    refute_receive {:intent, _}, 100
    assert :ok = Executor.terminate(:normal, state)
    assert :ok = Executor.terminate(:normal, %{intent_subscription: nil})
  end
end
