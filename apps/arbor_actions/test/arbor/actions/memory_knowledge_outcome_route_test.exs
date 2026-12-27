defmodule Arbor.Actions.MemoryKnowledgeOutcomeRouteTest do
  use ExUnit.Case, async: true

  @moduletag :fast

  test "compiled Remember action calls only the authorized outcome route" do
    consumer = Arbor.Actions.Memory.Remember
    Code.ensure_loaded!(consumer)
    beam = :code.which(consumer)
    assert is_list(beam), "no BEAM for #{inspect(consumer)}"

    assert {:ok, {^consumer, [imports: imports]}} = :beam_lib.chunks(beam, [:imports])

    assert {Arbor.Memory, :authorize_add_knowledge_with_outcome, 4} in imports
    refute {Arbor.Memory, :add_knowledge_with_outcome, 2} in imports
    refute {Arbor.Memory.KnowledgeOps, :add_knowledge_with_outcome, 2} in imports
  end

  test "the root authorizes before calling the named KnowledgeOps route" do
    root = Arbor.Memory
    owner = Arbor.Memory.KnowledgeOps
    Code.ensure_loaded!(root)
    Code.ensure_loaded!(owner)

    beam = :code.which(root)
    assert is_list(beam), "no BEAM for #{inspect(root)}"
    assert {:ok, {^root, [imports: imports]}} = :beam_lib.chunks(beam, [:imports])

    assert function_exported?(root, :authorize_add_knowledge_with_outcome, 3)
    assert function_exported?(root, :authorize_add_knowledge_with_outcome, 4)
    assert function_exported?(owner, :add_knowledge_with_outcome, 2)
    refute function_exported?(root, :add_knowledge_with_outcome, 2)
    assert {owner, :add_knowledge_with_outcome, 2} in imports
  end
end
