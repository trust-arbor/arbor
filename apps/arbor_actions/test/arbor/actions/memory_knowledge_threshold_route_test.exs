defmodule Arbor.Actions.MemoryKnowledgeThresholdRouteTest do
  use ExUnit.Case, async: false

  alias Arbor.Actions.MemoryIdentity.IntrospectMemory
  alias Arbor.Memory
  alias Arbor.Memory.KnowledgeOps

  @moduletag :fast

  test "compiled introspection imports the named KnowledgeOps route" do
    Code.ensure_loaded!(IntrospectMemory)
    Code.ensure_loaded!(KnowledgeOps)
    Code.ensure_loaded!(Memory)

    beam = :code.which(IntrospectMemory)
    assert is_list(beam)
    assert {:ok, {IntrospectMemory, [imports: imports]}} = :beam_lib.chunks(beam, [:imports])

    assert {KnowledgeOps, :near_threshold_nodes, 2} in imports
    refute {Memory, :near_threshold_nodes, 2} in imports
    refute function_exported?(Memory, :near_threshold_nodes, 1)
    refute function_exported?(Memory, :near_threshold_nodes, 2)
  end

  test "introspection still returns the low-relevance graph node" do
    agent_id = "knowledge_threshold_action_#{System.unique_integer([:positive])}"

    assert {:ok, _pid} = Memory.init_for_agent(agent_id)
    on_exit(fn -> Memory.cleanup_for_agent(agent_id) end)

    assert {:ok, _node} =
             Arbor.Memory.KnowledgeOps.add_knowledge(agent_id, %{
               type: :fact,
               content: "Threshold route fixture",
               relevance: 0.1
             })

    assert {:ok, %{near_threshold: nodes}} =
             IntrospectMemory.run(%{}, %{agent_id: agent_id})

    assert Enum.any?(nodes, fn node ->
             node.content == "Threshold route fixture" and node.type == :fact and
               node.relevance == 0.1
           end)
  end
end
