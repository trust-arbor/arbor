defmodule Arbor.Actions.SessionMemoryTest do
  use ExUnit.Case, async: true

  alias Arbor.Actions.SessionMemory
  alias Arbor.Contracts.Memory.Goal

  @moduletag :fast

  # ============================================================================
  # Recall
  # ============================================================================

  describe "Recall — schema" do
    test "action metadata" do
      assert SessionMemory.Recall.name() == "session_memory_recall"
    end

    test "requires agent_id" do
      assert {:error, _} = SessionMemory.Recall.validate_params(%{})
    end

    test "accepts valid params" do
      assert {:ok, _} =
               SessionMemory.Recall.validate_params(%{
                 agent_id: "agent_1",
                 recall_type: "goals"
               })
    end
  end

  describe "Recall — run" do
    test "recall goals returns the bound principal's active goal" do
      agent_id = "recall_goals_#{System.unique_integer([:positive])}"
      on_exit(fn -> Arbor.Memory.GoalStore.clear_goals(agent_id) end)

      goal = Goal.new("Finish the memory facade route", type: :achieve)
      assert {:ok, ^goal} = Arbor.Memory.Goals.add_goal(agent_id, goal)

      assert {:ok, %{goals: goals}} =
               SessionMemory.Recall.run(
                 %{agent_id: agent_id, recall_type: "goals"},
                 %{agent_id: agent_id}
               )

      assert Enum.any?(goals, &(&1.id == goal.id))
    end

    test "recall goals returns empty list when facade unavailable" do
      assert {:ok, %{goals: result}} =
               SessionMemory.Recall.run(%{agent_id: "test", recall_type: "goals"}, %{})

      assert is_list(result)
    end

    test "recall intents returns empty list when facade unavailable" do
      assert {:ok, %{active_intents: result}} =
               SessionMemory.Recall.run(%{agent_id: "test", recall_type: "intents"}, %{})

      assert is_list(result)
    end

    test "recall beliefs returns map when facade unavailable" do
      assert {:ok, %{beliefs: result}} =
               SessionMemory.Recall.run(%{agent_id: "test", recall_type: "beliefs"}, %{})

      assert is_map(result)
    end

    test "default recall type returns recalled_memories or index error" do
      case SessionMemory.Recall.run(%{agent_id: "test"}, %{}) do
        {:ok, %{recalled_memories: _}} -> :ok
        # In umbrella context, memory index may not be initialized
        {:error, "memory_recall: :index_not_initialized"} -> :ok
      end
    end

    test "raises without agent_id" do
      assert_raise ArgumentError, ~r/agent_id/, fn ->
        SessionMemory.Recall.run(%{}, %{})
      end
    end
  end

  # ============================================================================
  # Update
  # ============================================================================

  describe "Update — schema" do
    test "action metadata" do
      assert SessionMemory.Update.name() == "session_memory_update"
    end

    test "requires agent_id" do
      assert {:error, _} = SessionMemory.Update.validate_params(%{})
    end
  end

  describe "Update — run" do
    test "unrecognized note fields are an explicit no-op" do
      assert {:ok, %{memory_updated: false, memory_notes_result: %{applied_count: 0}}} =
               SessionMemory.Update.run(
                 %{agent_id: "test", turn_data: %{"notes" => ["test"]}},
                 %{}
               )
    end

    test "raises without agent_id" do
      assert_raise ArgumentError, ~r/agent_id/, fn ->
        SessionMemory.Update.run(%{}, %{})
      end
    end
  end

  # ============================================================================
  # Checkpoint
  # ============================================================================

  describe "Checkpoint — schema" do
    test "action metadata" do
      assert SessionMemory.Checkpoint.name() == "session_memory_checkpoint"
    end

    test "requires session_id" do
      assert {:error, _} = SessionMemory.Checkpoint.validate_params(%{})
    end
  end

  describe "Checkpoint — run" do
    test "checkpoint retirement regression: public dispatch cannot claim a successful checkpoint" do
      params = %{session_id: "sess_1", turn_count: 5, snapshot: %{}}

      assert {:error, :invalid_authorization_principal} =
               Arbor.Actions.execute_action(SessionMemory.Checkpoint, params, %{})

      # Even an authorized, pipeline-pinned dispatch reaches only the retired action.
      agent_id = "agent_session_checkpoint_#{System.unique_integer([:positive])}"
      on_exit(fn -> Arbor.Security.TestCapabilityMutation.revoke_all(agent_id) end)

      assert {:ok, _capability} =
               Arbor.Security.grant_fixture(
                 principal: agent_id,
                 resource: "arbor://orchestrator/execute"
               )

      assert {:error, :session_checkpoint_retired} =
               Arbor.Actions.execute_action(SessionMemory.Checkpoint, params, %{
                 agent_id: agent_id,
                 allow_pipeline_internal: true
               })
    end

    test "retired direct action fails explicitly even without legacy parameters" do
      assert {:error, :session_checkpoint_retired} = SessionMemory.Checkpoint.run(%{}, %{})
    end
  end

  # ============================================================================
  # Consolidate
  # ============================================================================

  describe "Consolidate — schema" do
    test "action metadata" do
      assert SessionMemory.Consolidate.name() == "session_memory_consolidate"
    end

    test "requires agent_id" do
      assert {:error, _} = SessionMemory.Consolidate.validate_params(%{})
    end
  end

  describe "Consolidate — run" do
    test "returns consolidated result" do
      assert {:ok, result} = SessionMemory.Consolidate.run(%{agent_id: "test"}, %{})
      assert result.consolidated == true
    end

    test "returns knowledge graph metrics for a prepared agent" do
      agent_id = "session_consolidate_bridge_#{System.unique_integer([:positive])}"
      assert {:ok, _pid} = Arbor.Memory.init_for_agent(agent_id)
      on_exit(fn -> Arbor.Memory.cleanup_for_agent(agent_id) end)

      assert {:ok, _node_id} =
               Arbor.Memory.KnowledgeOps.add_knowledge(agent_id, %{
                 type: :fact,
                 content: "Consolidation bridge fixture"
               })

      assert {:ok, %{consolidated: true, consolidation_kg: metrics}} =
               SessionMemory.Consolidate.run(%{agent_id: agent_id}, %{agent_id: agent_id})

      assert is_integer(metrics.decayed_count)
      assert is_integer(metrics.pruned_count)
      assert is_integer(metrics.duration_ms)
    end

    test "raises without agent_id" do
      assert_raise ArgumentError, ~r/agent_id/, fn ->
        SessionMemory.Consolidate.run(%{}, %{})
      end
    end
  end

  # ============================================================================
  # UpdateWorkingMemory
  # ============================================================================

  describe "UpdateWorkingMemory — schema" do
    test "action metadata" do
      assert SessionMemory.UpdateWorkingMemory.name() == "session_memory_update_wm"
    end

    test "requires agent_id" do
      assert {:error, _} = SessionMemory.UpdateWorkingMemory.validate_params(%{})
    end
  end

  describe "UpdateWorkingMemory — run" do
    test "returns wm_updated on success" do
      assert {:ok, %{wm_updated: true}} =
               SessionMemory.UpdateWorkingMemory.run(
                 %{agent_id: "test", concerns: ["c1"], curiosity: ["q1"]},
                 %{}
               )
    end

    test "raises without agent_id" do
      assert_raise ArgumentError, ~r/agent_id/, fn ->
        SessionMemory.UpdateWorkingMemory.run(%{}, %{})
      end
    end
  end

  # ============================================================================
  # Bridge helper
  # ============================================================================

  describe "bridge/4" do
    test "returns default for non-existent module" do
      assert :fallback ==
               SessionMemory.bridge(NonExistentModule, :foo, [], :fallback)
    end

    test "returns default for missing function" do
      assert :fallback ==
               SessionMemory.bridge(Kernel, :nonexistent_function, [1, 2, 3], :fallback)
    end

    test "calls real function when available" do
      assert 3 == SessionMemory.bridge(Kernel, :+, [1, 2], nil)
    end
  end
end
