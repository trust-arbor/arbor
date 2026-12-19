defmodule Arbor.Agent.MemoryReadFacadeImportsTest do
  @moduledoc """
  Agent's read-only Memory calls use the public Memory facade.

  Inspect compiled imports so aliases and formatting cannot hide a direct
  implementation call from this regression check.
  """

  use ExUnit.Case, async: true

  @moduletag :fast

  @forbidden_imports [
    {Arbor.Agent.Fitness, Arbor.Memory.GoalStore, :get_all_goals, 1},
    {Arbor.Agent.Lifecycle, Arbor.Memory.GoalStore, :get_active_goals, 1},
    {Arbor.Agent.MentalExecutor, Arbor.Memory.Thinking, :recent_thinking, 2},
    {Arbor.Agent.Eval.EffectiveWindowEval, Arbor.Memory.TokenBudget, :model_context_size, 1}
  ]

  test "compiled Agent consumers do not call these Memory internals" do
    for {consumer, implementation, function, arity} <- @forbidden_imports do
      Code.ensure_loaded!(consumer)
      beam_path = :code.which(consumer)
      assert is_list(beam_path), "no BEAM for #{inspect(consumer)}"

      assert {:ok, {^consumer, [{:imports, imports}]}} =
               :beam_lib.chunks(beam_path, [:imports])

      assert imports != [], "empty import table for #{inspect(consumer)}"

      refute {implementation, function, arity} in imports,
             "#{inspect(consumer)} imports #{inspect(implementation)}.#{function}/#{arity}"
    end
  end
end
