defmodule Arbor.Agent.Eval.MemoryOwnerTest do
  @moduledoc """
  Evaluation consumers must call Memory's projection cleanup owner instead
  of carrying their own list of Memory ETS table names.
  """

  use ExUnit.Case, async: true
  @moduletag :fast

  @consumers [Arbor.Agent.Eval.TaskEval, Arbor.Agent.Eval.TrialRunner]

  test "both evaluation consumers import the Memory cleanup owner" do
    for module <- @consumers do
      beam = :code.which(module)
      assert {:ok, {^module, [imports: imports]}} = :beam_lib.chunks(beam, [:imports])
      assert {Arbor.Memory.EvalState, :clear_for_agent, 1} in imports
    end
  end
end
