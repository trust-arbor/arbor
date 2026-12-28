defmodule Arbor.RepoGuards.MemoryIntentInterruptionPublicSurfaceTest do
  use ExUnit.Case, async: true

  @moduletag :fast
  @operations [locked_intents: 1, block_intent: 3]

  test "compiled Executor routes interrupted intents through Intents" do
    {:ok, {_module, [imports: imports]}} =
      Arbor.Agent.Executor |> :code.which() |> :beam_lib.chunks([:imports])

    for {function, arity} <- @operations do
      assert {Arbor.Memory.Intents, function, arity} in imports
      refute {Arbor.Memory, function, arity} in imports
      refute {Arbor.Memory.GoalIntentOps, function, arity} in imports
      refute {Arbor.Memory.IntentStore, function, arity} in imports
    end
  end

  test "Intents owns the direct store delegates without root aliases" do
    assert Code.ensure_loaded?(Arbor.Memory.Intents)

    {:ok, {_module, [imports: imports]}} =
      Arbor.Memory.Intents |> :code.which() |> :beam_lib.chunks([:imports])

    for {function, arity} <- @operations do
      assert function_exported?(Arbor.Memory.Intents, function, arity)
      assert {Arbor.Memory.IntentStore, function, arity} in imports

      for retired <- [Arbor.Memory, Arbor.Memory.GoalIntentOps] do
        assert Code.ensure_loaded?(retired)
        refute function_exported?(retired, function, arity)
      end
    end
  end
end
