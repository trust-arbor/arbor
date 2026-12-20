defmodule Arbor.Memory.ViewsTest do
  use ExUnit.Case, async: false

  alias Arbor.Memory.{GoalStore, KnowledgeGraph, Views}
  alias Arbor.Persistence.BufferedStore

  @moduletag :fast
  @graph_table :arbor_memory_graphs
  @working_table :arbor_working_memory

  test "cached graph prompt reads the projection and leaves it untouched" do
    agent_id = unique_agent_id()
    sentinel = "read-view-sentinel-#{agent_id}"

    {:ok, graph, _node_id} =
      agent_id
      |> KnowledgeGraph.new(auto_embed: false)
      |> KnowledgeGraph.add_node(%{type: :fact, content: sentinel, skip_dedup: true})

    put_fixture_row(@graph_table, agent_id, graph)

    expected = KnowledgeGraph.to_prompt_text(graph, max_nodes: 20)
    assert expected =~ sentinel

    # No durable graph record exists for this unique agent. The view must use
    # the projected graph even when the durable owner is unavailable.
    assert Process.whereis(:arbor_memory_durable) == nil
    assert Views.cached_graph_prompt(agent_id, max_nodes: 20) == expected
    assert [{^agent_id, ^graph}] = :ets.lookup(@graph_table, agent_id)
  end

  test "cached graph prompt is absent for missing, empty, or malformed projections" do
    missing_id = unique_agent_id()
    empty_id = unique_agent_id()
    malformed_id = unique_agent_id()

    put_fixture_row(@graph_table, empty_id, KnowledgeGraph.new(empty_id, auto_embed: false))
    put_fixture_row(@graph_table, malformed_id, :malformed_graph)

    assert Views.cached_graph_prompt(missing_id, max_nodes: 20) == nil
    assert Views.cached_graph_prompt(empty_id, max_nodes: 20) == nil
    assert Views.cached_graph_prompt(malformed_id, max_nodes: 20) == nil
  end

  test "cached agent IDs combine both projections, filter keys, and deduplicate" do
    graph_id = unique_agent_id()
    working_id = unique_agent_id()
    shared_id = unique_agent_id()
    nonbinary_key = System.unique_integer([:positive])

    for {table, key} <- [
          {@graph_table, graph_id},
          {@graph_table, shared_id},
          {@graph_table, nonbinary_key},
          {@working_table, working_id},
          {@working_table, shared_id},
          {@working_table, nonbinary_key}
        ] do
      put_fixture_row(table, key, :fixture_projection)
    end

    ids = Views.available_agent_ids()

    assert MapSet.subset?(MapSet.new([graph_id, working_id, shared_id]), MapSet.new(ids))
    assert Enum.count(ids, &(&1 == shared_id)) == 1
    assert Enum.all?(ids, &is_binary/1)
    refute nonbinary_key in ids
  end

  test "available goal read retains the authoritative GoalStore list" do
    start_supervised!({BufferedStore, name: :arbor_memory_durable, backend: nil})
    agent_id = unique_agent_id()
    on_exit(fn -> GoalStore.clear_goals(agent_id) end)

    assert {:ok, first} = GoalStore.add_goal(agent_id, "First read-view goal")
    assert {:ok, second} = GoalStore.add_goal(agent_id, "Second read-view goal")

    goal_ids =
      agent_id
      |> Views.get_all_goals_if_available()
      |> Enum.map(& &1.id)
      |> MapSet.new()

    assert goal_ids == MapSet.new([first.id, second.id])

    assert Views.get_all_goals_if_available(unique_agent_id()) == []
  end

  test "all three views tolerate missing named tables in an isolated VM" do
    ebin = KnowledgeGraph |> :code.which() |> List.to_string() |> Path.dirname()

    script = """
    for table <- [:arbor_memory_graphs, :arbor_working_memory, :arbor_memory_goals] do
      if :ets.whereis(table) != :undefined, do: raise("fixture table already exists")
    end

    unless Arbor.Memory.Views.cached_graph_prompt("absent", max_nodes: 20) == nil,
      do: raise("graph view should be absent")

    unless Arbor.Memory.Views.available_agent_ids() == [],
      do: raise("agent ID view should be empty")

    unless Arbor.Memory.Views.get_all_goals_if_available("absent") == [],
      do: raise("goal view should be empty")

    :ets.new(:arbor_memory_graphs, [:named_table, :public, :set])
    :ets.insert(:arbor_memory_graphs, {"graph_only", :fixture})

    unless Arbor.Memory.Views.available_agent_ids() == ["graph_only"],
      do: raise("graph cache should survive absent working-memory table")

    :ets.delete(:arbor_memory_graphs)
    :ets.new(:arbor_working_memory, [:named_table, :public, :set])
    :ets.insert(:arbor_working_memory, {"working_only", :fixture})

    unless Arbor.Memory.Views.available_agent_ids() == ["working_only"],
      do: raise("working-memory cache should survive absent graph table")

    :ets.new(:arbor_memory_goals, [:named_table, :public, :set])

    unless Arbor.Memory.Views.get_all_goals_if_available("owner_absent") == [],
      do: raise("goal view should be empty when the owner is unavailable")

    IO.puts("read views tolerated absent tables")
    """

    {output, status} =
      System.cmd(System.find_executable("elixir"), ["-pa", ebin, "-e", script],
        stderr_to_stdout: true
      )

    assert status == 0, output
    assert output =~ "read views tolerated absent tables"
  end

  defp unique_agent_id do
    "read_views_#{System.unique_integer([:positive, :monotonic])}"
  end

  defp put_fixture_row(table, key, value) do
    true = :ets.insert(table, {key, value})

    on_exit(fn ->
      if :ets.whereis(table) != :undefined, do: :ets.delete(table, key)
    end)
  end
end
