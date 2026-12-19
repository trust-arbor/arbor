defmodule Arbor.Agent.MemoryReadViewsPromptTest do
  use ExUnit.Case, async: false

  alias Arbor.AI.SystemPromptBuilder
  alias Arbor.Memory.KnowledgeGraph

  @moduletag :fast
  @graph_table :arbor_memory_graphs
  @nonce "memory_read_views_fixture"

  setup do
    agent_id = "memory_read_views_prompt_#{System.unique_integer([:positive])}"
    assert :ets.whereis(@graph_table) != :undefined

    on_exit(fn ->
      if :ets.whereis(@graph_table) != :undefined, do: :ets.delete(@graph_table, agent_id)
    end)

    {:ok, agent_id: agent_id}
  end

  test "projected graph text keeps the AI heading and nonce wrapper", %{agent_id: agent_id} do
    graph = graph_with_fact(agent_id, "projected memory sentinel")
    :ets.insert(@graph_table, {agent_id, graph})

    graph_text = KnowledgeGraph.to_prompt_text(graph, max_nodes: 20)
    assert graph_text =~ "projected memory sentinel"

    prompt = SystemPromptBuilder.build_volatile_context(agent_id, nonce: @nonce)

    assert prompt =~ "<data_#{@nonce}>## Knowledge\n#{graph_text}</data_#{@nonce}>"

    :ets.delete(@graph_table, agent_id)
    missing_prompt = SystemPromptBuilder.build_volatile_context(agent_id, nonce: @nonce)
    refute missing_prompt =~ "## Knowledge\n"

    :ets.insert(@graph_table, {agent_id, KnowledgeGraph.new(agent_id, auto_embed: false)})
    empty_prompt = SystemPromptBuilder.build_volatile_context(agent_id, nonce: @nonce)
    refute empty_prompt =~ "## Knowledge\n"
  end

  test "the existing AI section budget still truncates long projected text", %{
    agent_id: agent_id
  } do
    graph = graph_with_fact(agent_id, "long projected memory " <> String.duplicate("q", 2_000))
    :ets.insert(@graph_table, {agent_id, graph})

    prompt =
      SystemPromptBuilder.build_volatile_context(agent_id,
        nonce: @nonce,
        context_size: 100
      )

    assert prompt =~ "<data_#{@nonce}>## Knowledge\n"
    assert prompt =~ "[...truncated to 200 token budget]"
    refute prompt =~ String.duplicate("q", 2_000)
  end

  defp graph_with_fact(agent_id, content) do
    graph = KnowledgeGraph.new(agent_id, auto_embed: false)
    {:ok, graph, _node_id} = KnowledgeGraph.add_node(graph, %{type: :fact, content: content})
    graph
  end
end
