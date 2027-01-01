defmodule Arbor.Actions.SessionGoalsTest do
  alias Arbor.Actions.Catalog, as: ActionCatalog

  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Arbor.Actions.SessionGoals
  alias Arbor.Contracts.Memory.Intent
  alias Arbor.Memory
  alias Arbor.Memory.Goals

  @moduletag :fast

  # ============================================================================
  # UpdateGoals
  # ============================================================================

  describe "pipeline_internal classification" do
    test "session_goals_* are graph syscalls, not ordinary tools" do
      for module <- [
            SessionGoals.UpdateGoals,
            SessionGoals.StoreDecompositions,
            SessionGoals.ProcessProposalDecisions,
            SessionGoals.StoreIdentity,
            SessionGoals.PruneStaleIntents
          ] do
        assert "pipeline_internal" in Enum.map(module.tags(), &to_string/1)
        assert ActionCatalog.pipeline_internal_action?(module)
        refute module in ActionCatalog.exposed_actions()
      end
    end
  end

  describe "UpdateGoals — schema" do
    test "action metadata" do
      assert SessionGoals.UpdateGoals.name() == "session_goals_update"
    end

    test "requires agent_id" do
      assert {:error, _} = SessionGoals.UpdateGoals.validate_params(%{})
    end

    test "accepts valid params" do
      assert {:ok, _} =
               SessionGoals.UpdateGoals.validate_params(%{
                 agent_id: "agent_1",
                 goal_updates: [%{id: "g1", progress: 0.5}],
                 new_goals: [%{description: "test"}]
               })
    end
  end

  describe "UpdateGoals — run" do
    test "persists a progress update through Goals" do
      ensure_goal_store()
      agent_id = "test_goal_progress_#{System.unique_integer([:positive])}"
      goal_store = Arbor.Memory.GoalStore
      on_exit(fn -> goal_store.clear_goals(agent_id) end)
      assert {:ok, goal} = Goals.add_goal(agent_id, "Progress through action")

      assert {:ok, %{goals_updated: true}} =
               SessionGoals.UpdateGoals.run(
                 %{agent_id: agent_id, goal_updates: [%{id: goal.id, progress: 0.5}]},
                 %{}
               )

      assert {:ok, stored} = goal_store.get_goal(agent_id, goal.id)
      assert stored.progress == 0.5
    end

    test "returns success even when facades unavailable" do
      assert {:ok, %{goals_updated: true}} =
               SessionGoals.UpdateGoals.run(
                 %{
                   agent_id: "test",
                   goal_updates: [%{"id" => "g1", "progress" => 0.5}],
                   new_goals: [%{"description" => "test goal"}]
                 },
                 %{}
               )
    end

    test "handles empty lists" do
      assert {:ok, %{goals_updated: true}} =
               SessionGoals.UpdateGoals.run(
                 %{agent_id: "test", goal_updates: [], new_goals: []},
                 %{}
               )
    end

    test "raises without agent_id" do
      assert_raise ArgumentError, ~r/agent_id/, fn ->
        SessionGoals.UpdateGoals.run(%{}, %{})
      end
    end

    test "accepts context key format" do
      assert {:ok, %{goals_updated: true}} =
               SessionGoals.UpdateGoals.run(
                 %{"session.agent_id" => "test", "session.new_goals" => []},
                 %{}
               )
    end

    test "dedupes duplicate descriptions WITHIN a single new_goals batch (regression)" do
      # Regression for the diagnostician runaway loop. The older Enum.each
      # implementation used a snapshot of existing descriptions,
      # so identical descriptions in the same `new_goals` list all passed the
      # dedup check. Now uses Enum.reduce threading the seen-set, so within-
      # batch duplicates are caught.
      ensure_goal_store()
      agent_id = "test_dedup_within_batch_#{System.unique_integer([:positive])}"
      goal_store = Arbor.Memory.GoalStore

      on_exit(fn ->
        try do
          goal_store.clear_goals(agent_id)
        rescue
          _ -> :ok
        end
      end)

      # Sanity: agent starts with no goals
      assert goal_store.get_active_goals(agent_id) == []

      # Send a batch with three duplicates of the same description and one unique
      duplicate = "Set up automated alerting for threshold breaches"

      assert {:ok, _} =
               SessionGoals.UpdateGoals.run(
                 %{
                   agent_id: agent_id,
                   new_goals: [
                     %{"description" => duplicate},
                     %{"description" => duplicate},
                     %{"description" => duplicate},
                     %{"description" => "Different goal"}
                   ]
                 },
                 %{}
               )

      goals = goal_store.get_active_goals(agent_id)
      assert length(goals) == 2

      descriptions = goals |> Enum.map(& &1.description) |> Enum.sort()
      assert descriptions == ["Different goal", duplicate]
    end

    test "dedupes new_goals against existing goals (case-insensitive, trimmed)" do
      ensure_goal_store()
      agent_id = "test_dedup_existing_#{System.unique_integer([:positive])}"
      goal_store = Arbor.Memory.GoalStore

      on_exit(fn ->
        try do
          goal_store.clear_goals(agent_id)
        rescue
          _ -> :ok
        end
      end)

      # Pre-existing goal
      {:ok, _} = Goals.add_goal(agent_id, "Diagnose system state")

      # Send "duplicates" with different casing/whitespace
      assert {:ok, _} =
               SessionGoals.UpdateGoals.run(
                 %{
                   agent_id: agent_id,
                   new_goals: [
                     %{"description" => "DIAGNOSE SYSTEM STATE"},
                     %{"description" => "  diagnose system state  "},
                     %{"description" => "Diagnose system state"}
                   ]
                 },
                 %{}
               )

      goals = goal_store.get_active_goals(agent_id)
      assert length(goals) == 1
    end
  end

  # Start the GoalStore GenServer if it's not already running. arbor_actions
  # tests don't start the arbor_memory application by default, so we need to
  # bring it up manually for the dedup tests that depend on the real store.
  defp ensure_goal_store do
    case Process.whereis(Arbor.Memory.GoalStore) do
      nil ->
        # Start unlinked so it survives the test process that first spawned it
        # (other async tests may still need it).
        spawn(fn ->
          {:ok, _} = Arbor.Memory.GoalStore.start_link([])
          Process.sleep(:infinity)
        end)

        wait_for_goal_store()

      _pid ->
        :ok
    end
  end

  defp wait_for_goal_store(retries \\ 50) do
    cond do
      Process.whereis(Arbor.Memory.GoalStore) != nil ->
        :ok

      retries == 0 ->
        raise "GoalStore failed to start"

      true ->
        Process.sleep(10)
        wait_for_goal_store(retries - 1)
    end
  end

  # ============================================================================
  # StoreDecompositions
  # ============================================================================

  describe "StoreDecompositions — schema" do
    test "action metadata" do
      assert SessionGoals.StoreDecompositions.name() == "session_goals_store_decomps"
    end

    test "requires agent_id" do
      assert {:error, _} = SessionGoals.StoreDecompositions.validate_params(%{})
    end
  end

  describe "StoreDecompositions — run" do
    test "does not duplicate a pending action already stored for the same goal" do
      agent_id = "decomposition_intents_#{System.unique_integer([:positive, :monotonic])}"
      goal_id = "goal_#{System.unique_integer([:positive, :monotonic])}"
      on_exit(fn -> Memory.IntentStore.clear(agent_id) end)

      decomposition = %{
        goal_id: goal_id,
        intentions: [%{action: :file_read, params: %{path: "/tmp"}, description: "Read file"}]
      }

      assert {:ok, %{decompositions_stored: true}} =
               SessionGoals.StoreDecompositions.run(
                 %{agent_id: agent_id, decompositions: [decomposition]},
                 %{}
               )

      assert [%Intent{action: :file_read} = first] =
               Arbor.Memory.Intents.pending_intents_for_goal(agent_id, goal_id)

      assert {:ok, %{decompositions_stored: true}} =
               SessionGoals.StoreDecompositions.run(
                 %{agent_id: agent_id, decompositions: [decomposition]},
                 %{}
               )

      assert [%Intent{id: id}] = Arbor.Memory.Intents.pending_intents_for_goal(agent_id, goal_id)
      assert id == first.id
    end

    test "returns success even when facades unavailable" do
      decomps = [
        %{
          "goal_id" => "g1",
          "intentions" => [
            %{"action" => "file.read", "description" => "Read the config"}
          ]
        }
      ]

      assert {:ok, %{decompositions_stored: true}} =
               SessionGoals.StoreDecompositions.run(
                 %{agent_id: "test", decompositions: decomps},
                 %{}
               )
    end

    test "security regression: an odd answer of the model does not block all later commands" do
      agent_id = "agent_odd_answer_#{System.unique_integer([:positive])}"
      on_exit(fn -> Memory.IntentStore.clear(agent_id) end)

      odd = %{"action" => "file_read", "target" => %{"path" => "/x"}, "reasoning" => ["a", 1]}
      too_long = %{"action" => "file_write", "reasoning" => String.duplicate("x", 70_000)}
      later = %{"action" => "file_list", "target" => "/x"}

      log =
        capture_log(fn ->
          for intention <- [odd, too_long, later] do
            decomps = [%{"goal_id" => "g1", "intentions" => [intention]}]
            params = %{agent_id: agent_id, decompositions: decomps}
            assert {:ok, _} = SessionGoals.StoreDecompositions.run(params, %{})
          end
        end)

      assert [%{target: "/x"}, %{target: ~s(%{"path" => "/x"}), reasoning: ~s(["a", 1])}] =
               Arbor.Memory.Intents.pending_intents_for_goal(agent_id, "g1")

      assert log =~ ~s(cannot store the command "file_write" for #{agent_id}: :invalid_payload)
    end

    test "security regression: a plan of another form does not end the heartbeat" do
      agent_id = "agent_odd_plan_#{System.unique_integer([:positive])}"
      on_exit(fn -> Memory.IntentStore.clear(agent_id) end)

      odd = ["read the file", %{"action" => %{"name" => "file_read"}}, %{"action" => ["a"]}, nil]
      good = %{"action" => "file_list"}
      decomps = [%{"goal_id" => 7, "intentions" => odd ++ [good]}]
      params = %{agent_id: agent_id, decompositions: decomps}

      log =
        capture_log(fn ->
          # The second time, the good one is already there.
          for _n <- 1..2, do: assert({:ok, _} = SessionGoals.StoreDecompositions.run(params, %{}))
        end)

      assert [%{action: action, goal_id: "7"}] = Arbor.Memory.Intents.recent_intents(agent_id, [])
      assert to_string(action) == "file_list"
      assert log =~ ~s(a planned step of #{agent_id} names no action: :no_map)
    end

    test "regression: a step that names no action does not become a command" do
      agent_id = "agent_no_action_#{System.unique_integer([:positive])}"
      on_exit(fn -> Memory.IntentStore.clear(agent_id) end)

      steps =
        [%{"type" => "comms_send_message", "params" => %{"to" => "+15550100"}}] ++
          for(action <- [nil, "", " ", true, false], do: %{"action" => action})

      params = %{
        agent_id: agent_id,
        decompositions: [%{"goal_id" => "g1", "intentions" => steps}]
      }

      log =
        capture_log(fn -> assert {:ok, _} = SessionGoals.StoreDecompositions.run(params, %{}) end)

      assert [] = Arbor.Memory.Intents.recent_intents(agent_id, [])
      assert log =~ ~s(of #{agent_id} names no action: ["params", "type"])
      refute log =~ "+15550100"
      assert length(String.split(log, "names no action")) == length(steps) + 1
    end

    test "handles empty decompositions" do
      assert {:ok, %{decompositions_stored: true}} =
               SessionGoals.StoreDecompositions.run(
                 %{agent_id: "test", decompositions: []},
                 %{}
               )
    end

    test "raises without agent_id" do
      assert_raise ArgumentError, ~r/agent_id/, fn ->
        SessionGoals.StoreDecompositions.run(%{}, %{})
      end
    end
  end

  # ============================================================================
  # ProcessProposalDecisions
  # ============================================================================

  describe "ProcessProposalDecisions — schema" do
    test "action metadata" do
      assert SessionGoals.ProcessProposalDecisions.name() == "session_goals_process_proposals"
    end

    test "requires agent_id" do
      assert {:error, _} = SessionGoals.ProcessProposalDecisions.validate_params(%{})
    end
  end

  describe "ProcessProposalDecisions — run" do
    test "applies real accept and reject decisions through Memory, continuing after a missing proposal" do
      agent_id = "test_session_proposals_#{System.unique_integer([:positive])}"
      assert {:ok, _pid} = Arbor.Memory.init_for_agent(agent_id)

      on_exit(fn ->
        assert :ok = Arbor.Memory.Proposal.delete_all(agent_id)
        assert :ok = Arbor.Memory.cleanup_for_agent(agent_id)
      end)

      assert {:ok, accepted} =
               Arbor.Memory.Proposals.create_proposal(agent_id, :fact, %{
                 content: "Accept #{agent_id}"
               })

      assert {:ok, rejected} =
               Arbor.Memory.Proposals.create_proposal(agent_id, :insight, %{
                 content: "Reject #{agent_id}"
               })

      assert {:ok, rejected_without_reason} =
               Arbor.Memory.Proposals.create_proposal(agent_id, :pattern, %{
                 content: "Reject without reason #{agent_id}"
               })

      assert {:ok, %{proposals_processed: true}} =
               SessionGoals.ProcessProposalDecisions.run(
                 %{
                   agent_id: agent_id,
                   decisions: [
                     %{"proposal_id" => "prop_missing_#{agent_id}", "decision" => "accept"},
                     %{"proposal_id" => accepted.id, "decision" => "accept"},
                     %{
                       "proposal_id" => rejected.id,
                       "decision" => "reject",
                       "reason" => "insufficient evidence"
                     },
                     %{"proposal_id" => rejected_without_reason.id, "decision" => "reject"}
                   ]
                 },
                 %{}
               )

      assert {:ok, %{status: :accepted}} = Arbor.Memory.Proposal.get(agent_id, accepted.id)

      assert {:ok, %{status: :rejected, metadata: metadata}} =
               Arbor.Memory.Proposal.get(agent_id, rejected.id)

      assert metadata[:rejection_reason] == "insufficient evidence"

      assert {:ok, %{status: :rejected, metadata: metadata_without_reason}} =
               Arbor.Memory.Proposal.get(agent_id, rejected_without_reason.id)

      refute Map.has_key?(metadata_without_reason, :rejection_reason)
    end

    test "returns success even when facades unavailable" do
      decisions = [
        %{"proposal_id" => "p1", "decision" => "accept"},
        %{"proposal_id" => "p2", "decision" => "reject", "reason" => "too risky"}
      ]

      assert {:ok, %{proposals_processed: true}} =
               SessionGoals.ProcessProposalDecisions.run(
                 %{agent_id: "test", decisions: decisions},
                 %{}
               )
    end

    test "handles defer decision (no-op)" do
      decisions = [%{"proposal_id" => "p1", "decision" => "defer"}]

      assert {:ok, %{proposals_processed: true}} =
               SessionGoals.ProcessProposalDecisions.run(
                 %{agent_id: "test", decisions: decisions},
                 %{}
               )
    end

    test "skips decisions without proposal_id" do
      decisions = [%{"decision" => "accept"}]

      assert {:ok, %{proposals_processed: true}} =
               SessionGoals.ProcessProposalDecisions.run(
                 %{agent_id: "test", decisions: decisions},
                 %{}
               )
    end

    test "raises without agent_id" do
      assert_raise ArgumentError, ~r/agent_id/, fn ->
        SessionGoals.ProcessProposalDecisions.run(%{}, %{})
      end
    end
  end

  # ============================================================================
  # StoreIdentity
  # ============================================================================

  describe "StoreIdentity — schema" do
    test "action metadata" do
      assert SessionGoals.StoreIdentity.name() == "session_goals_store_identity"
    end

    test "requires agent_id" do
      assert {:error, _} = SessionGoals.StoreIdentity.validate_params(%{})
    end
  end

  describe "StoreIdentity — run" do
    test "reports admitted identity work without claiming persistence completion" do
      insights = [
        %{"category" => "trait", "content" => "curious", "confidence" => 0.8}
      ]

      assert {:ok, %{identity_admitted_count: 1, identity_persistence: "unconfirmed"}} =
               SessionGoals.StoreIdentity.run(
                 %{agent_id: "test", insights: insights},
                 %{}
               )
    end

    test "handles empty insights" do
      assert {:ok, %{identity_admitted_count: 0, identity_skipped_count: 0}} =
               SessionGoals.StoreIdentity.run(
                 %{agent_id: "test", insights: []},
                 %{}
               )
    end

    test "skips insights missing category or content" do
      insights = [%{"category" => "trait"}, %{"content" => "curious"}]

      assert {:ok, %{identity_admitted_count: 0, identity_skipped_count: 2}} =
               SessionGoals.StoreIdentity.run(
                 %{agent_id: "test", insights: insights},
                 %{}
               )
    end

    test "raises without agent_id" do
      assert_raise ArgumentError, ~r/agent_id/, fn ->
        SessionGoals.StoreIdentity.run(%{}, %{})
      end
    end
  end

  describe "PruneStaleIntents — registry" do
    test "resolves the heartbeat action through canonical and Jido names" do
      action = SessionGoals.PruneStaleIntents

      assert action in ActionCatalog.all_actions()

      assert {:ok, ^action} =
               ActionCatalog.name_to_module("session_goals.prune_stale_intents")

      assert {:ok, ^action} =
               ActionCatalog.name_to_module("session_goals_prune_stale_intents")

      assert "arbor://action/session_goals/prune_stale_intents" in Arbor.Actions.capability_uri_prefixes()
    end
  end

  describe "PruneStaleIntents — run" do
    test "uses the 30-minute default to prune only old pending intents" do
      agent_id = "prune_intents_#{System.unique_integer([:positive, :monotonic])}"
      goal_id = "goal_#{System.unique_integer([:positive, :monotonic])}"
      on_exit(fn -> Memory.IntentStore.clear(agent_id) end)

      stale =
        Intent.action(:file_read, %{},
          goal_id: goal_id,
          created_at: DateTime.add(DateTime.utc_now(), -31 * 60, :second)
        )

      fresh = Intent.action(:file_write, %{}, goal_id: goal_id)

      assert {:ok, %Intent{id: stale_id}} = Arbor.Memory.Intents.record_intent(agent_id, stale)
      assert {:ok, %Intent{id: fresh_id}} = Arbor.Memory.Intents.record_intent(agent_id, fresh)
      assert stale_id == stale.id
      assert fresh_id == fresh.id

      assert {:ok, %{intents_pruned: 1}} =
               SessionGoals.PruneStaleIntents.run(%{agent_id: agent_id}, %{})

      assert {:error, :not_found} = Arbor.Memory.Intents.get_intent(agent_id, stale_id)

      assert {:ok, %Intent{id: ^fresh_id}, _status} =
               Arbor.Memory.Intents.get_intent(agent_id, fresh_id)
    end
  end
end
