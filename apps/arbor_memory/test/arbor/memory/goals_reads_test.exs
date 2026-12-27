defmodule Arbor.Memory.GoalsReadsTest do
  use ExUnit.Case, async: false

  alias Arbor.Memory.{GoalStore, Goals}
  alias Arbor.Persistence.BufferedStore

  @moduletag :fast

  setup do
    start_supervised!({BufferedStore, name: :arbor_memory_durable, backend: nil})
    agent_id = "goals_reads_#{System.unique_integer([:positive])}"
    on_exit(fn -> GoalStore.clear_goals(agent_id) end)
    %{agent_id: agent_id}
  end

  test "named reads retain GoalStore's bare lists, ordering, lookup and tree", %{
    agent_id: agent_id
  } do
    assert {:ok, parent} = GoalStore.add_goal(agent_id, "Parent", priority: 80)

    assert {:ok, child} =
             GoalStore.add_goal(agent_id, "Child", priority: 20, parent_id: parent.id)

    assert {:ok, inactive} = GoalStore.add_goal(agent_id, "Completed", priority: 90)
    assert {:ok, completed} = GoalStore.achieve_goal(agent_id, inactive.id)

    assert Goals.get_active_goals(agent_id) == [parent, child]
    all_ids = Goals.get_all_goals(agent_id) |> Enum.map(& &1.id) |> MapSet.new()
    assert all_ids == MapSet.new([parent.id, child.id, completed.id])

    assert Goals.get_goal(agent_id, parent.id) == {:ok, parent}

    assert {:ok, %{goal: ^parent, children: [%{goal: ^child}]}} =
             Goals.get_goal_tree(agent_id, parent.id)

    assert Goals.get_goal(agent_id, "missing") == {:error, :not_found}
    assert Goals.get_goal_tree(agent_id, "missing") == {:error, :not_found}
    assert Goals.get_active_goals("invalid:agent") == []
    assert Goals.get_all_goals("invalid:agent") == []
  end
end
