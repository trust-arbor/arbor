defmodule Arbor.Agent.MemoryReadFacadeImportsTest do
  @moduledoc """
  Agent's read-only Memory calls use the intended public Memory routes.

  Inspect compiled imports so aliases and formatting cannot hide a direct
  implementation call from this regression check.
  """

  use ExUnit.Case, async: true

  @moduletag :fast

  @forbidden_imports [
    {Arbor.Agent.Fitness, Arbor.Memory.GoalStore, :get_all_goals, 1},
    {Arbor.Agent.Lifecycle, Arbor.Memory.GoalStore, :get_active_goals, 1},
    {Arbor.Agent.MentalExecutor, Arbor.Memory.Thinking, :recent_thinking, 2}
  ]

  test "compiled Agent consumers do not call these Memory internals" do
    for {consumer, implementation, function, arity} <- @forbidden_imports do
      imports = compiled_imports(consumer)

      refute {implementation, function, arity} in imports,
             "#{inspect(consumer)} imports #{inspect(implementation)}.#{function}/#{arity}"
    end
  end

  test "EffectiveWindowEval imports the named TokenBudget context-size route" do
    imports = compiled_imports(Arbor.Agent.Eval.EffectiveWindowEval)

    assert {Arbor.Memory.TokenBudget, :model_context_size, 1} in imports
    refute {Arbor.Memory, :model_context_size, 1} in imports
    refute {Arbor.Memory.SessionOps, :model_context_size, 1} in imports
  end

  test "only TokenBudget exports model_context_size/1" do
    for module <- [Arbor.Memory, Arbor.Memory.SessionOps, Arbor.Memory.TokenBudget] do
      Code.ensure_loaded!(module)
    end

    assert function_exported?(Arbor.Memory.TokenBudget, :model_context_size, 1)
    refute function_exported?(Arbor.Memory, :model_context_size, 1)
    refute function_exported?(Arbor.Memory.SessionOps, :model_context_size, 1)
  end

  defp compiled_imports(consumer) do
    Code.ensure_loaded!(consumer)
    beam_path = :code.which(consumer)
    assert is_list(beam_path), "no BEAM for #{inspect(consumer)}"

    assert {:ok, {^consumer, [{:imports, imports}]}} =
             :beam_lib.chunks(beam_path, [:imports])

    assert imports != [], "empty import table for #{inspect(consumer)}"
    imports
  end
end
