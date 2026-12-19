defmodule Arbor.Memory.SelfKnowledgeSnapshotFacadeTest do
  use ExUnit.Case, async: false

  @moduletag :fast

  alias Arbor.Memory
  alias Arbor.Memory.{MemoryStore, SelfKnowledge}
  alias Arbor.Memory.Test.DurableGraphAuthority

  setup do
    DurableGraphAuthority.start!()

    if :ets.whereis(:arbor_self_knowledge) == :undefined do
      :ets.new(:arbor_self_knowledge, [:named_table, :public, :set])
    end

    agent_id = "snapshot_#{System.unique_integer([:positive])}"

    on_exit(fn ->
      if :ets.whereis(:arbor_self_knowledge) != :undefined do
        :ets.delete(:arbor_self_knowledge, agent_id)
      end
    end)

    %{agent_id: agent_id}
  end

  test "an absent self-knowledge row does not create a durable record", %{agent_id: agent_id} do
    assert nil == Memory.persist_self_knowledge_snapshot(agent_id)
    assert {:error, :not_found} = MemoryStore.load("self_knowledge", agent_id)
  end

  test "writes the current serialized self-knowledge under the same namespace and key", %{
    agent_id: agent_id
  } do
    sk =
      agent_id
      |> SelfKnowledge.new()
      |> SelfKnowledge.add_trait(:curious, 0.8)
      |> SelfKnowledge.add_value(:accuracy, 0.9)

    :ets.insert(:arbor_self_knowledge, {agent_id, sk})

    assert :ok == Memory.persist_self_knowledge_snapshot(agent_id)
    assert {:ok, SelfKnowledge.serialize(sk)} == MemoryStore.load("self_knowledge", agent_id)
  end
end
