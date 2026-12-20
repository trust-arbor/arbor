defmodule Arbor.Agent.MemorySelfKnowledgeSummarySurfaceTest do
  use ExUnit.Case, async: true

  @moduletag :fast

  @consumers [Arbor.Agent.AgentSeed, Arbor.Agent.HeartbeatPrompt]

  test "compiled Agent prompt consumers use the Memory self-knowledge owner" do
    for consumer <- @consumers do
      Code.ensure_loaded!(consumer)
      beam_path = :code.which(consumer)
      assert is_list(beam_path), "no BEAM for #{inspect(consumer)}"

      assert {:ok, {^consumer, [{:imports, imports}]}} =
               :beam_lib.chunks(beam_path, [:imports])

      refute {Arbor.Memory, :summarize_self_knowledge, 1} in imports,
             "#{inspect(consumer)} still imports the verbose root summary"

      assert {Arbor.Memory.SelfKnowledge, :summarize, 1} in imports,
             "#{inspect(consumer)} does not import the self-knowledge owner"
    end
  end
end
