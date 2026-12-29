defmodule Arbor.Memory.SelfKnowledgeSnapshotFacadeTest do
  use ExUnit.Case, async: false

  @moduletag :fast

  alias Arbor.Memory.{IdentityOps, MemoryStore, MutationAdmission, SelfKnowledge}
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
    assert nil == IdentityOps.persist_self_knowledge_snapshot(agent_id)
    assert {:error, :not_found} = MemoryStore.load("self_knowledge", agent_id)
  end

  test "writes the current serialized self-knowledge under the same namespace and key", %{
    agent_id: agent_id
  } do
    sk =
      agent_id
      |> SelfKnowledge.Core.new()
      |> SelfKnowledge.Core.add_trait(:curious, 0.8)
      |> SelfKnowledge.Core.add_value(:accuracy, 0.9)

    :ets.insert(:arbor_self_knowledge, {agent_id, sk})

    assert :ok == IdentityOps.persist_self_knowledge_snapshot(agent_id)
    assert {:ok, SelfKnowledge.Core.serialize(sk)} == MemoryStore.load("self_knowledge", agent_id)
  end

  test "deduplication leaves missing self-knowledge absent", %{agent_id: agent_id} do
    assert 0 == IdentityOps.deduplicate_self_knowledge(agent_id, threshold: 0.9)
    assert nil == Arbor.Memory.IdentityOps.get_self_knowledge(agent_id)
  end

  test "deduplication counts removed traits and saves the stronger trait", %{agent_id: agent_id} do
    now = DateTime.utc_now()
    weaker = %{trait: :curious, strength: 0.8, evidence: nil, added_at: now}
    stronger = %{weaker | strength: 0.9}
    sk = SelfKnowledge.Core.new(agent_id, personality_traits: [weaker, stronger])
    :ets.insert(:arbor_self_knowledge, {agent_id, sk})

    assert 1 == IdentityOps.deduplicate_self_knowledge(agent_id, threshold: 0.9)

    assert [%{trait: :curious, strength: 0.9}] =
             Arbor.Memory.IdentityOps.get_self_knowledge(agent_id).personality_traits
  end

  test "deduplication reports candidate removals when save admission is closed", %{
    agent_id: agent_id
  } do
    now = DateTime.utc_now()
    trait = %{trait: :curious, strength: 0.8, evidence: nil, added_at: now}
    sk = SelfKnowledge.Core.new(agent_id, personality_traits: [trait, trait])
    :ets.insert(:arbor_self_knowledge, {agent_id, sk})
    assert {:ok, _fence} = MutationAdmission.drain(agent_id)

    assert 1 == IdentityOps.deduplicate_self_knowledge(agent_id, threshold: 0.9)
    assert length(Arbor.Memory.IdentityOps.get_self_knowledge(agent_id).personality_traits) == 2
  end
end
