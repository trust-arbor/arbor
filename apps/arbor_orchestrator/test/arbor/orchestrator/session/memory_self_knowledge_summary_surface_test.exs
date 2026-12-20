defmodule Arbor.Orchestrator.Session.MemorySelfKnowledgeSummarySurfaceTest do
  use ExUnit.Case, async: true

  @moduletag :fast

  test "compiled context builder calls the Memory self-knowledge owner" do
    consumer = Arbor.Orchestrator.Session.ContextBuilder
    Code.ensure_loaded!(consumer)
    beam_path = :code.which(consumer)
    assert is_list(beam_path), "no BEAM for #{inspect(consumer)}"

    assert {:ok, {^consumer, [{:imports, imports}]}} =
             :beam_lib.chunks(beam_path, [:imports])

    refute {Arbor.Memory, :summarize_self_knowledge, 1} in imports
    assert {Arbor.Memory.SelfKnowledge, :summarize, 1} in imports
  end

  test "the verbose root and intermediate summary aliases are retired" do
    Code.ensure_loaded!(Arbor.Memory)
    Code.ensure_loaded!(Arbor.Memory.IdentityOps)

    refute function_exported?(Arbor.Memory, :summarize_self_knowledge, 1)
    refute function_exported?(Arbor.Memory.IdentityOps, :summarize_self_knowledge, 1)
  end
end
