defmodule Arbor.Memory.Host.AIProviderTest do
  use ExUnit.Case, async: false

  alias Arbor.AI.{MemoryPort, SystemPromptBuilder}

  alias Arbor.Memory.{
    GoalStore,
    Host.AIProvider,
    KnowledgeGraph,
    SelfKnowledge,
    Thinking,
    ThinkingOps,
    TokenBudget,
    WorkingMemory,
    WorkingMemoryStore
  }

  alias Arbor.Persistence.BufferedStore

  @moduletag :fast
  @graph_table :arbor_memory_graphs
  @knowledge_table :arbor_self_knowledge

  setup do
    start_supervised!(
      {BufferedStore, name: :arbor_memory_durable, backend: nil, write_mode: :sync}
    )

    agent_id = "ai-memory-provider-#{System.unique_integer([:positive])}"

    on_exit(fn ->
      GoalStore.clear_goals(agent_id)
      WorkingMemoryStore.delete_working_memory(agent_id)
      Thinking.clear(agent_id)

      for table <- [@graph_table, @knowledge_table] do
        if :ets.whereis(table) != :undefined, do: :ets.delete(table, agent_id)
      end
    end)

    {:ok, agent_id: agent_id}
  end

  test "product config binds the host adapter and its live read and Thinking routes", %{
    agent_id: agent_id
  } do
    assert Application.get_env(:arbor_ai, :memory_provider_module) == AIProvider

    assert {:ok, AIProvider} =
             MemoryPort.provider_for(:goals, [{:get_active_goals, 1}])

    assert {:ok, AIProvider} =
             MemoryPort.provider_for(:thinking, [{:thinking_running?, 0}, {:record_thinking, 3}])

    budgets = %{goals: {:fixed, 123}, knowledge_graph: {:min_max, 20, 100, 0.1}}
    assert AIProvider.allocate(budgets, 1_000) == TokenBudget.allocate(budgets, 1_000)

    assert {:ok, goal} = GoalStore.add_goal(agent_id, "host adapter goal")
    assert Enum.any?(AIProvider.get_active_goals(agent_id), &(&1.id == goal.id))

    wm =
      agent_id
      |> WorkingMemory.new(rebuild_from_signals: false)
      |> WorkingMemory.add_thought("host adapter thought")

    assert :ok = WorkingMemoryStore.save_working_memory(agent_id, wm)
    assert %WorkingMemory{} = loaded = AIProvider.get_working_memory(agent_id)
    assert Enum.any?(loaded.recent_thoughts, &(&1.content == "host adapter thought"))
    assert AIProvider.working_memory_prompt_text(loaded) == WorkingMemory.to_prompt_text(loaded)

    graph = KnowledgeGraph.new(agent_id, auto_embed: false)

    assert {:ok, graph, _node_id} =
             KnowledgeGraph.add_node(graph, %{
               type: :fact,
               content: "host adapter graph",
               skip_dedup: true
             })

    :ets.insert(@graph_table, {agent_id, graph})

    assert AIProvider.cached_graph_prompt(agent_id, max_nodes: 20) ==
             KnowledgeGraph.to_prompt_text(graph, max_nodes: 20)

    ensure_knowledge_table!()
    knowledge = SelfKnowledge.Core.new(agent_id) |> SelfKnowledge.Core.add_trait(:curious, 0.8)
    :ets.insert(@knowledge_table, {agent_id, knowledge})
    assert AIProvider.get_self_knowledge(agent_id) == knowledge
    assert AIProvider.summarize_self_knowledge(knowledge) == SelfKnowledge.summarize(knowledge)

    prompt = SystemPromptBuilder.build_volatile_context(agent_id, nonce: "host_adapter_nonce")
    assert prompt =~ "host adapter goal"
    assert prompt =~ "host adapter thought"
    assert prompt =~ "host adapter graph"

    assert AIProvider.thinking_running?()
    assert AIProvider.thinking_running?() == ThinkingOps.thinking_running?()

    assert {:ok, [%{text: "host adapter reasoning"}]} =
             Arbor.AI.record_thinking(agent_id, %{thinking: [%{text: "host adapter reasoning"}]})
  end

  defp ensure_knowledge_table! do
    if :ets.whereis(@knowledge_table) == :undefined do
      :ets.new(@knowledge_table, [:named_table, :public, :set])
    end
  end
end
