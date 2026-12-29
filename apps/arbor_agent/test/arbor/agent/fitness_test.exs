defmodule Arbor.Agent.FitnessTest do
  use ExUnit.Case, async: false

  alias Arbor.Agent.Fitness
  alias Arbor.Contracts.Memory.Goal
  alias Arbor.Memory
  alias Arbor.Memory.GoalStore
  alias Arbor.Memory.Goals
  alias Arbor.Signals
  alias Arbor.Signals.TestSupport.Runtime, as: SignalsRuntime

  @moduletag :fast

  setup do
    :ok = SignalsRuntime.restore_runtime_fixture()
    :ok
  end

  test "current metrics read a bus snapshot through Signals" do
    before = Signals.bus_stats()
    metrics = Fitness.current_metrics("fitness_bus_stats_#{System.unique_integer([:positive])}")
    after_stats = Signals.bus_stats()

    assert %{total_published: published} = metrics.signal_stats
    assert before.total_published <= published
    assert published <= after_stats.total_published
    assert is_float(metrics.signal_volume) and metrics.signal_volume >= 0.0
  end

  test "current metrics count completed goals from the public Memory view" do
    agent_id = "fitness_goal_rate_#{System.unique_integer([:positive, :monotonic])}"
    on_exit(fn -> assert :ok = GoalStore.clear_goals(agent_id) end)

    completed = Goal.new("Complete the first task")
    pending = Goal.new("Keep the second task active")

    assert {:ok, ^completed} = Goals.add_goal(agent_id, completed)
    assert {:ok, ^pending} = Goals.add_goal(agent_id, pending)

    assert {:ok, %{status: :achieved}} =
             Arbor.Memory.GoalIntentOps.achieve_goal(agent_id, completed.id)

    assert length(Memory.Goals.get_all_goals(agent_id)) == 2

    assert %{goal_completion_rate: 0.5} = Fitness.current_metrics(agent_id)
  end

  test "compiled Fitness imports the facade instead of Bus.stats/0" do
    {:ok, {_module, chunks}} =
      Fitness
      |> :code.which()
      |> :beam_lib.chunks([:imports])

    imports = Keyword.fetch!(chunks, :imports)

    assert {Signals, :bus_stats, 0} in imports
    refute {Arbor.Signals.Bus, :stats, 0} in imports
  end

  test "goal completion rate reads the authoritative GoalStore result through Memory" do
    agent_id = "fitness_goals_#{System.unique_integer([:positive])}"
    on_exit(fn -> GoalStore.clear_goals(agent_id) end)

    assert Fitness.current_metrics(agent_id).goal_completion_rate == 0.0

    assert {:ok, achieved} = Goals.add_goal(agent_id, "Finished goal")
    assert {:ok, _} = Goals.add_goal(agent_id, "Active goal")
    assert {:ok, failed} = Goals.add_goal(agent_id, "Failed goal")
    assert {:ok, _} = GoalStore.achieve_goal(agent_id, achieved.id)
    assert {:ok, _} = GoalStore.fail_goal(agent_id, failed.id, "Cannot complete")

    assert Fitness.current_metrics(agent_id).goal_completion_rate == 0.3333
  end

  test "compiled Fitness uses Memory's availability-gated goals view" do
    {:ok, {_module, chunks}} =
      Fitness
      |> :code.which()
      |> :beam_lib.chunks([:imports])

    imports = Keyword.fetch!(chunks, :imports)

    assert {Arbor.Memory.Views, :get_all_goals_if_available, 1} in imports
    refute {GoalStore, :get_all_goals, 1} in imports
  end
end
