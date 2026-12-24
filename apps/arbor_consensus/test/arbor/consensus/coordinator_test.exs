defmodule Arbor.Consensus.CoordinatorTest do
  # Recovery fixtures publish process-owned ETS tables through global config.
  use ExUnit.Case, async: false

  alias Arbor.Consensus.Coordinator
  alias Arbor.Consensus.Coordinator.Voting
  alias Arbor.Consensus.Evaluator.{RuleBased, RuntimeFix}
  alias Arbor.Consensus.TestHelpers
  alias Arbor.Consensus.TopicRegistry

  setup do
    # Start a test event store
    {_es_pid, es_name} = TestHelpers.start_test_event_store()
    # Start coordinator with test backend and short timeout
    {_pid, name} =
      TestHelpers.start_test_coordinator(
        evaluator_backend: TestHelpers.AlwaysApproveBackend,
        config: [evaluation_timeout_ms: 5_000]
      )

    %{coordinator: name, event_store: es_name}
  end

  describe "submit/2" do
    test "submits a proposal and returns its ID", %{coordinator: coord} do
      {:ok, id} =
        Coordinator.submit(
          %{
            proposer: "agent_1",
            change_type: :code_modification,
            description: "Test change"
          },
          server: coord
        )

      assert is_binary(id)
      assert String.starts_with?(id, "prop_")
    end

    test "accepts a Proposal struct", %{coordinator: coord} do
      proposal = TestHelpers.build_proposal()
      {:ok, id} = Coordinator.submit(proposal, server: coord)
      assert id == proposal.id
    end

    test "rejects proposals that violate invariants", %{coordinator: coord} do
      proposal = TestHelpers.build_invariant_violating_proposal()
      result = Coordinator.submit(proposal, server: coord)
      assert {:error, {:violates_invariants, _}} = result
    end

    test "rejects duplicate proposals", %{coordinator: coord} do
      proposal = TestHelpers.build_proposal()
      {:ok, _id} = Coordinator.submit(proposal, server: coord)

      # Same proposal again
      proposal2 =
        TestHelpers.build_proposal(%{
          topic: proposal.topic,
          context: %{
            target_module: Map.get(proposal.context, :target_module),
            code_diff: Map.get(proposal.context, :code_diff)
          },
          description: proposal.description
        })

      result = Coordinator.submit(proposal2, server: coord)
      assert result == {:error, :duplicate_proposal}
    end

    test "still counts a proposal as a duplicate once the council has decided" do
      {_pid, coord} =
        TestHelpers.start_test_coordinator(evaluator_backend: TestHelpers.AlwaysApproveBackend)

      proposal = %{
        proposer: unique_id("agent_decided"),
        topic: :code_modification,
        description: "the same change"
      }

      {:ok, id} = Coordinator.submit(proposal, server: coord)
      {:ok, _status} = TestHelpers.wait_for_decision(coord, id)
      assert {:error, :duplicate_proposal} = Coordinator.submit(proposal, server: coord)
    end

    test "respects capacity limits" do
      {_pid, coord} =
        TestHelpers.start_test_coordinator(
          evaluator_backend: TestHelpers.SlowBackend,
          config: [max_concurrent_proposals: 1, evaluation_timeout_ms: 60_000]
        )

      # First should succeed
      {:ok, _} =
        Coordinator.submit(
          %{proposer: "a1", change_type: :code_modification, description: "first"},
          server: coord
        )

      # Second should fail (at capacity)
      result =
        Coordinator.submit(
          %{proposer: "a2", change_type: :test_change, description: "second"},
          server: coord
        )

      assert result == {:error, :at_capacity}
    end

    test "rejects when authorizer denies" do
      {_pid, coord} =
        TestHelpers.start_test_coordinator(authorizer: TestHelpers.DenyAllAuthorizer)

      result =
        Coordinator.submit(
          %{proposer: "a1", change_type: :code_modification, description: "denied"},
          server: coord
        )

      assert result == {:error, :unauthorized}
    end
  end

  describe "get_status/2" do
    test "returns status of existing proposal", %{coordinator: coord} do
      proposal = TestHelpers.build_proposal()
      {:ok, id} = Coordinator.submit(proposal, server: coord)

      {:ok, status} = Coordinator.get_status(id, coord)
      assert status in [:evaluating, :approved, :rejected, :deadlock]
    end

    test "returns not_found for unknown proposal", %{coordinator: coord} do
      assert {:error, :not_found} = Coordinator.get_status("nonexistent", coord)
    end
  end

  describe "get_decision/2" do
    test "returns decision after evaluation completes", %{coordinator: coord} do
      proposal = TestHelpers.build_proposal()
      {:ok, id} = Coordinator.submit(proposal, server: coord)

      # Wait for decision
      {:ok, _status} = TestHelpers.wait_for_decision(coord, id, 10_000)

      {:ok, decision} = Coordinator.get_decision(id, coord)
      assert decision.proposal_id == id
      assert decision.decision in [:approved, :rejected, :deadlock]
    end

    test "returns not_decided for still-evaluating proposal" do
      {_pid, coord} =
        TestHelpers.start_test_coordinator(
          evaluator_backend: TestHelpers.SlowBackend,
          config: [evaluation_timeout_ms: 60_000]
        )

      proposal = TestHelpers.build_proposal()
      {:ok, id} = Coordinator.submit(proposal, server: coord)

      # Immediately check — should not be decided yet
      assert {:error, :not_decided} = Coordinator.get_decision(id, coord)
    end

    test "returns not_found for unknown proposal", %{coordinator: coord} do
      assert {:error, :not_found} = Coordinator.get_decision("nonexistent", coord)
    end
  end

  describe "get_proposal/2" do
    test "returns proposal by ID", %{coordinator: coord} do
      proposal = TestHelpers.build_proposal()
      {:ok, id} = Coordinator.submit(proposal, server: coord)

      {:ok, retrieved} = Coordinator.get_proposal(id, coord)
      assert retrieved.id == id
      assert retrieved.proposer == proposal.proposer
    end

    test "returns not_found for unknown", %{coordinator: coord} do
      assert {:error, :not_found} = Coordinator.get_proposal("nope", coord)
    end
  end

  describe "list_pending/1" do
    test "lists pending proposals" do
      {_pid, coord} =
        TestHelpers.start_test_coordinator(
          evaluator_backend: TestHelpers.SlowBackend,
          config: [evaluation_timeout_ms: 60_000]
        )

      Coordinator.submit(
        %{proposer: "a1", change_type: :code_modification, description: "p1"},
        server: coord
      )

      pending = Coordinator.list_pending(coord)
      assert length(pending) == 1
    end
  end

  describe "list_proposals/1" do
    test "lists all proposals", %{coordinator: coord} do
      Coordinator.submit(
        %{proposer: "a1", change_type: :code_modification, description: "proposal 1"},
        server: coord
      )

      Coordinator.submit(
        %{proposer: "a2", change_type: :test_change, description: "proposal 2"},
        server: coord
      )

      proposals = Coordinator.list_proposals(coord)
      assert length(proposals) == 2
    end
  end

  describe "cancel/2" do
    test "cancels a pending proposal" do
      {_pid, coord} =
        TestHelpers.start_test_coordinator(
          evaluator_backend: TestHelpers.SlowBackend,
          config: [evaluation_timeout_ms: 60_000]
        )

      {:ok, id} =
        Coordinator.submit(
          %{proposer: "a1", change_type: :code_modification, description: "to cancel"},
          server: coord
        )

      assert :ok = Coordinator.cancel(id, coord)
      {:ok, status} = Coordinator.get_status(id, coord)
      assert status == :vetoed
    end

    test "returns not_found for unknown proposal", %{coordinator: coord} do
      assert {:error, :not_found} = Coordinator.cancel("nope", coord)
    end
  end

  describe "force_approve/4" do
    test "force-approves a proposal" do
      {_pid, coord} =
        TestHelpers.start_test_coordinator(
          evaluator_backend: TestHelpers.SlowBackend,
          config: [evaluation_timeout_ms: 60_000]
        )

      {:ok, id} =
        Coordinator.submit(
          %{proposer: "a1", change_type: :code_modification, description: "force approve"},
          server: coord
        )

      admin = TestHelpers.override_admin!()
      proof = TestHelpers.override_proof(admin, :approve, id)

      assert :ok = Coordinator.force_approve(id, admin.agent_id, proof, coord)
      assert {:ok, :approved} = Coordinator.get_status(id, coord)
    end

    test "returns not_found for unknown", %{coordinator: coord} do
      admin = TestHelpers.override_admin!()
      proof = TestHelpers.override_proof(admin, :approve, "nope")

      assert {:error, :not_found} =
               Coordinator.force_approve("nope", admin.agent_id, proof, coord)
    end
  end

  describe "force_reject/4" do
    test "force-rejects a proposal" do
      {_pid, coord} =
        TestHelpers.start_test_coordinator(
          evaluator_backend: TestHelpers.SlowBackend,
          config: [evaluation_timeout_ms: 60_000]
        )

      {:ok, id} =
        Coordinator.submit(
          %{proposer: "a1", change_type: :code_modification, description: "force reject"},
          server: coord
        )

      admin = TestHelpers.override_admin!()
      proof = TestHelpers.override_proof(admin, :reject, id)

      assert :ok = Coordinator.force_reject(id, admin.agent_id, proof, coord)
      assert {:ok, :rejected} = Coordinator.get_status(id, coord)
    end
  end

  describe "answer_authorization_request/5" do
    setup do
      ensure_authorization_request_topic!()
      :ok
    end

    test "answers authorization requests with the scoped approval-answer capability" do
      {_pid, coord} =
        TestHelpers.start_test_coordinator(
          evaluator_backend: TestHelpers.SlowBackend,
          config: [evaluation_timeout_ms: 60_000]
        )

      agent_id = unique_id("agent_approval")
      actor_id = unique_id("human_approval")
      grant_capability(actor_id, "arbor://approval/answer/#{agent_id}")

      {:ok, id} =
        Coordinator.submit(
          %{
            proposer: agent_id,
            topic: :authorization_request,
            description: "Authorization request for arbor://fs/read/repo",
            metadata: %{
              principal_id: agent_id,
              resource_uri: "arbor://fs/read/repo"
            }
          },
          server: coord
        )

      assert :ok =
               Coordinator.answer_authorization_request(
                 id,
                 :approve,
                 actor_id,
                 [note: "bounded"],
                 coord
               )

      assert {:ok, :approved} = Coordinator.get_status(id, coord)
      assert {:ok, decision} = Coordinator.get_decision(id, coord)
      assert decision.decision == :approved
      assert decision.requested_decision == :approve
      assert decision.note == "bounded"
    end

    test "does not approve authorization requests marked as blocked" do
      {_pid, coord} =
        TestHelpers.start_test_coordinator(
          evaluator_backend: TestHelpers.SlowBackend,
          config: [evaluation_timeout_ms: 60_000]
        )

      agent_id = unique_id("agent_blocked_approval")
      actor_id = unique_id("human_blocked_approval")
      grant_capability(actor_id, "arbor://approval/answer/#{agent_id}")

      {:ok, id} =
        Coordinator.submit(
          %{
            proposer: agent_id,
            topic: :authorization_request,
            description: "Authorization request for arbor://fs/write/repo",
            metadata: %{
              principal_id: agent_id,
              resource_uri: "arbor://fs/write/repo",
              policy_mode: :block
            }
          },
          server: coord
        )

      assert {:error, :blocked_approval_cannot_be_approved} =
               Coordinator.answer_authorization_request(id, :approve, actor_id, [], coord)

      assert :ok = Coordinator.answer_authorization_request(id, :deny, actor_id, [], coord)
      assert {:ok, :rejected} = Coordinator.get_status(id, coord)
    end

    test "asks again once a person has answered, and only then" do
      {_pid, coord} = TestHelpers.start_test_coordinator()

      for decision <- [:approve, :deny, :rework] do
        agent_id = unique_id("agent_asks_again")
        actor_id = unique_id("human_asked_again")
        grant_capability(actor_id, "arbor://approval/answer/#{agent_id}")

        assert {:ok, id} = ask(coord, agent_id, %{message: "report"})
        assert {:error, :duplicate_proposal} = ask(coord, agent_id, %{message: "report"})

        assert :ok = Coordinator.answer_authorization_request(id, decision, actor_id, [], coord)
        assert {:ok, other_id} = ask(coord, agent_id, %{message: "report"})
        assert other_id != id
        assert {:error, :duplicate_proposal} = ask(coord, agent_id, %{message: "report"})
      end
    end

    test "tells questions apart by who asks and for which call" do
      {_pid, coord} = TestHelpers.start_test_coordinator()
      agent_id = unique_id("agent_asks")

      assert {:ok, _id} = ask(coord, agent_id, %{message: "report 1"})
      assert {:ok, _id} = ask(coord, agent_id, %{message: "report 2"})
      assert {:ok, _id} = ask(coord, unique_id("agent_asks_too"), %{message: "report 1"})
    end

    test "refuses to answer non-authorization proposals" do
      {_pid, coord} =
        TestHelpers.start_test_coordinator(
          evaluator_backend: TestHelpers.SlowBackend,
          config: [evaluation_timeout_ms: 60_000]
        )

      agent_id = unique_id("agent_non_auth")
      actor_id = unique_id("human_non_auth")
      grant_capability(actor_id, "arbor://approval/answer/#{agent_id}")

      {:ok, id} =
        Coordinator.submit(
          %{proposer: agent_id, topic: :code_modification, description: "not an auth request"},
          server: coord
        )

      assert {:error, :not_authorization_request} =
               Coordinator.answer_authorization_request(id, :approve, actor_id, [], coord)
    end
  end

  describe "stats/1" do
    test "returns coordinator statistics", %{coordinator: coord} do
      stats = Coordinator.stats(coord)

      assert is_map(stats)
      assert Map.has_key?(stats, :total_proposals)
      assert Map.has_key?(stats, :total_decisions)
      assert Map.has_key?(stats, :active_councils)
      assert Map.has_key?(stats, :evaluator_backend)
      assert Map.has_key?(stats, :config)
    end

    test "tracks proposal counts", %{coordinator: coord} do
      Coordinator.submit(
        %{proposer: "a1", change_type: :code_modification, description: "stat test"},
        server: coord
      )

      Process.sleep(100)
      stats = Coordinator.stats(coord)
      assert stats.total_proposals >= 1
    end
  end

  describe "full lifecycle" do
    test "proposal goes through complete lifecycle with approval", %{coordinator: coord} do
      proposal = TestHelpers.build_proposal()
      {:ok, id} = Coordinator.submit(proposal, server: coord)

      # Wait for decision
      {:ok, status} = TestHelpers.wait_for_decision(coord, id)
      assert status == :approved

      # Check decision
      {:ok, decision} = Coordinator.get_decision(id, coord)
      assert decision.decision == :approved
      assert decision.quorum_met == true
    end

    test "proposal gets rejected with rejecting backend" do
      {_pid, coord} =
        TestHelpers.start_test_coordinator(evaluator_backend: TestHelpers.AlwaysRejectBackend)

      proposal = TestHelpers.build_proposal()
      {:ok, id} = Coordinator.submit(proposal, server: coord)

      {:ok, status} = TestHelpers.wait_for_decision(coord, id)
      assert status == :rejected

      {:ok, decision} = Coordinator.get_decision(id, coord)
      assert decision.decision == :rejected
    end

    test "auto-executes approved proposal when configured" do
      Process.register(self(), :test_executor_receiver)

      {_pid, coord} =
        TestHelpers.start_test_coordinator(
          evaluator_backend: TestHelpers.AlwaysApproveBackend,
          executor: TestHelpers.TestExecutor,
          config: [auto_execute_approved: true, evaluation_timeout_ms: 5_000]
        )

      proposal = TestHelpers.build_proposal()
      {:ok, id} = Coordinator.submit(proposal, server: coord)

      {:ok, :approved} = TestHelpers.wait_for_decision(coord, id)

      # Should receive execution message
      assert_receive :executed, 5_000

      Process.unregister(:test_executor_receiver)
    end
  end

  describe "evaluator_backend override" do
    test "per-proposal backend override works" do
      {_pid, coord} =
        TestHelpers.start_test_coordinator(evaluator_backend: TestHelpers.AlwaysRejectBackend)

      # Default would reject, but we override with approve
      proposal = TestHelpers.build_proposal()

      {:ok, id} =
        Coordinator.submit(proposal,
          server: coord,
          evaluator_backend: TestHelpers.AlwaysApproveBackend
        )

      {:ok, status} = TestHelpers.wait_for_decision(coord, id)
      assert status == :approved
    end
  end

  # ===========================================================================
  # Phase 7: Per-agent proposal quota enforcement
  # ===========================================================================

  describe "submit/2 per-agent quota enforcement" do
    # These tests modify global Application config, so they cannot run async
    # with other tests that also modify quota settings
    @describetag :quota_config

    setup do
      original_max = Application.fetch_env(:arbor_consensus, :max_proposals_per_agent)
      original_enabled = Application.fetch_env(:arbor_consensus, :proposal_quota_enabled)

      on_exit(fn ->
        restore_config(:max_proposals_per_agent, original_max)
        restore_config(:proposal_quota_enabled, original_enabled)
      end)

      :ok
    end

    test "succeeds within per-agent proposal limit" do
      Application.put_env(:arbor_consensus, :max_proposals_per_agent, 3)
      Application.put_env(:arbor_consensus, :proposal_quota_enabled, true)

      {_pid, coord} =
        TestHelpers.start_test_coordinator(
          evaluator_backend: TestHelpers.SlowBackend,
          config: [evaluation_timeout_ms: 60_000]
        )

      agent_id = "agent_quota_test_#{:erlang.unique_integer([:positive])}"

      for i <- 1..3 do
        {:ok, _} =
          Coordinator.submit(
            %{proposer: agent_id, change_type: :code_modification, description: "p#{i}"},
            server: coord
          )
      end

      # All 3 should succeed
      stats = Coordinator.stats(coord)
      assert stats.total_proposals == 3
    end

    test "fails when per-agent limit exceeded" do
      Application.put_env(:arbor_consensus, :max_proposals_per_agent, 2)
      Application.put_env(:arbor_consensus, :proposal_quota_enabled, true)

      {_pid, coord} =
        TestHelpers.start_test_coordinator(
          evaluator_backend: TestHelpers.SlowBackend,
          config: [evaluation_timeout_ms: 60_000]
        )

      agent_id = "agent_quota_fail_#{:erlang.unique_integer([:positive])}"

      {:ok, _} =
        Coordinator.submit(
          %{proposer: agent_id, change_type: :code_modification, description: "p1"},
          server: coord
        )

      {:ok, _} =
        Coordinator.submit(
          %{proposer: agent_id, change_type: :test_change, description: "p2"},
          server: coord
        )

      # 3rd should fail
      result =
        Coordinator.submit(
          %{proposer: agent_id, change_type: :documentation_change, description: "p3"},
          server: coord
        )

      assert result == {:error, :agent_proposal_quota_exceeded}
    end

    test "decision reached frees quota space" do
      Application.put_env(:arbor_consensus, :max_proposals_per_agent, 1)
      Application.put_env(:arbor_consensus, :proposal_quota_enabled, true)

      {_pid, coord} =
        TestHelpers.start_test_coordinator(
          evaluator_backend: TestHelpers.AlwaysApproveBackend,
          config: [evaluation_timeout_ms: 5_000]
        )

      agent_id = "agent_quota_free_#{:erlang.unique_integer([:positive])}"

      {:ok, id1} =
        Coordinator.submit(
          %{proposer: agent_id, change_type: :code_modification, description: "first"},
          server: coord
        )

      # Wait for decision
      {:ok, :approved} = TestHelpers.wait_for_decision(coord, id1)

      # Now should be able to submit another
      {:ok, _id2} =
        Coordinator.submit(
          %{proposer: agent_id, change_type: :test_change, description: "second"},
          server: coord
        )
    end

    test "cancel frees quota space" do
      Application.put_env(:arbor_consensus, :max_proposals_per_agent, 1)
      Application.put_env(:arbor_consensus, :proposal_quota_enabled, true)

      {_pid, coord} =
        TestHelpers.start_test_coordinator(
          evaluator_backend: TestHelpers.SlowBackend,
          config: [evaluation_timeout_ms: 60_000]
        )

      agent_id = "agent_quota_cancel_#{:erlang.unique_integer([:positive])}"

      {:ok, id1} =
        Coordinator.submit(
          %{proposer: agent_id, change_type: :code_modification, description: "cancel me"},
          server: coord
        )

      # At limit
      result =
        Coordinator.submit(
          %{proposer: agent_id, change_type: :test_change, description: "blocked"},
          server: coord
        )

      assert result == {:error, :agent_proposal_quota_exceeded}

      # Cancel the first
      :ok = Coordinator.cancel(id1, coord)

      # Now should succeed
      {:ok, _} =
        Coordinator.submit(
          %{proposer: agent_id, change_type: :test_change, description: "after cancel"},
          server: coord
        )
    end

    test "multiple agents can each have max proposals" do
      Application.put_env(:arbor_consensus, :max_proposals_per_agent, 2)
      Application.put_env(:arbor_consensus, :proposal_quota_enabled, true)

      {_pid, coord} =
        TestHelpers.start_test_coordinator(
          evaluator_backend: TestHelpers.SlowBackend,
          config: [evaluation_timeout_ms: 60_000, max_concurrent_proposals: 10]
        )

      agent1 = "multi_agent_1_#{:erlang.unique_integer([:positive])}"
      agent2 = "multi_agent_2_#{:erlang.unique_integer([:positive])}"

      # Agent 1: 2 proposals
      {:ok, _} =
        Coordinator.submit(
          %{proposer: agent1, change_type: :code_modification, description: "a1p1"},
          server: coord
        )

      {:ok, _} =
        Coordinator.submit(
          %{proposer: agent1, change_type: :test_change, description: "a1p2"},
          server: coord
        )

      # Agent 2: 2 proposals
      {:ok, _} =
        Coordinator.submit(
          %{proposer: agent2, change_type: :code_modification, description: "a2p1"},
          server: coord
        )

      {:ok, _} =
        Coordinator.submit(
          %{proposer: agent2, change_type: :test_change, description: "a2p2"},
          server: coord
        )

      # Agent 1 at limit
      result =
        Coordinator.submit(
          %{proposer: agent1, change_type: :documentation_change, description: "a1p3"},
          server: coord
        )

      assert result == {:error, :agent_proposal_quota_exceeded}

      # Agent 2 also at limit
      result =
        Coordinator.submit(
          %{proposer: agent2, change_type: :documentation_change, description: "a2p3"},
          server: coord
        )

      assert result == {:error, :agent_proposal_quota_exceeded}
    end

    test "quota disabled allows unlimited proposals" do
      # Pass quota config directly to coordinator to avoid race conditions
      # with other async tests modifying Application env
      {_pid, coord} =
        TestHelpers.start_test_coordinator(
          evaluator_backend: TestHelpers.SlowBackend,
          config: [
            evaluation_timeout_ms: 60_000,
            max_concurrent_proposals: 10,
            max_proposals_per_agent: 1,
            proposal_quota_enabled: false
          ]
        )

      agent_id = "agent_no_quota_#{:erlang.unique_integer([:positive])}"

      # Should be able to submit more than the limit since quota is disabled
      for i <- 1..5 do
        {:ok, _} =
          Coordinator.submit(
            %{proposer: agent_id, change_type: :code_modification, description: "p#{i}"},
            server: coord
          )
      end
    end
  end

  describe "stats/1 quota information" do
    test "includes quota stats", %{coordinator: coord} do
      stats = Coordinator.stats(coord)

      assert Map.has_key?(stats, :max_proposals_per_agent)
      assert Map.has_key?(stats, :agents_with_proposals)
      assert Map.has_key?(stats, :proposal_quota_enabled)

      assert is_integer(stats.max_proposals_per_agent)
      assert is_integer(stats.agents_with_proposals)
      assert is_boolean(stats.proposal_quota_enabled)
    end
  end

  describe "list_decisions/1" do
    test "returns decisions after evaluation", %{coordinator: coord} do
      proposal = TestHelpers.build_proposal()
      {:ok, id} = Coordinator.submit(proposal, server: coord)
      {:ok, _} = TestHelpers.wait_for_decision(coord, id)

      decisions = Coordinator.list_decisions(coord)
      assert decisions != []
      assert Enum.any?(decisions, &(&1.proposal_id == id))
    end

    test "returns empty when no decisions", %{coordinator: coord} do
      decisions = Coordinator.list_decisions(coord)
      assert decisions == []
    end
  end

  describe "recent_decisions/2" do
    test "returns decisions ordered by most recent first", %{coordinator: coord} do
      _ids =
        for i <- 1..3 do
          {:ok, id} =
            Coordinator.submit(
              %{proposer: "recent_a#{i}", change_type: :code_modification, description: "p#{i}"},
              server: coord
            )

          {:ok, _} = TestHelpers.wait_for_decision(coord, id)
          id
        end

      recent = Coordinator.recent_decisions(2, coord)
      assert length(recent) == 2

      # Most recent first
      [first, second] = recent
      assert DateTime.compare(first.decided_at, second.decided_at) in [:gt, :eq]
    end
  end

  describe "cancel/2 edge cases" do
    test "returns already_decided error for approved proposal", %{coordinator: coord} do
      proposal = TestHelpers.build_proposal()
      {:ok, id} = Coordinator.submit(proposal, server: coord)
      {:ok, :approved} = TestHelpers.wait_for_decision(coord, id)

      assert {:error, :already_decided} = Coordinator.cancel(id, coord)
    end

    test "returns already_decided error for rejected proposal" do
      {_pid, coord} =
        TestHelpers.start_test_coordinator(evaluator_backend: TestHelpers.AlwaysRejectBackend)

      proposal = TestHelpers.build_proposal()
      {:ok, id} = Coordinator.submit(proposal, server: coord)
      {:ok, :rejected} = TestHelpers.wait_for_decision(coord, id)

      assert {:error, :already_decided} = Coordinator.cancel(id, coord)
    end
  end

  describe "handle_info with failing council" do
    test "marks proposal as deadlocked on council failure" do
      {_pid, coord} =
        TestHelpers.start_test_coordinator(
          evaluator_backend: TestHelpers.FailingBackend,
          config: [evaluation_timeout_ms: 5_000]
        )

      {:ok, id} =
        Coordinator.submit(
          %{proposer: "fail_agent", change_type: :code_modification, description: "fail test"},
          server: coord
        )

      {:ok, status} = TestHelpers.wait_for_decision(coord, id)
      assert status == :deadlock
    end
  end

  describe "a council that crashes" do
    @tag :capture_log
    test "ends its own proposal, and neither the coordinator nor another question", ctx do
      coord = ctx.coordinator
      pid = Process.whereis(coord)

      open = TestHelpers.build_proposal(%{description: "waits for a person"})
      {:ok, open_id} = Coordinator.submit(open, server: coord, human_approval: true)

      {:ok, id} =
        Coordinator.submit(TestHelpers.build_proposal(),
          server: coord,
          evaluator_backend: TestHelpers.CrashingBackend
        )

      assert {:ok, :deadlock} = TestHelpers.wait_for_decision(coord, id)
      assert Process.whereis(coord) == pid
      assert {:ok, :pending} = Coordinator.get_status(open_id, coord)
      assert Coordinator.stats(coord).active_councils == 0
    end

    @tag :capture_log
    test "does not take the coordinator with it if a vote has the wrong form", ctx do
      coord = ctx.coordinator
      pid = Process.whereis(coord)

      open = TestHelpers.build_proposal(%{description: "waits for a person"})
      {:ok, open_id} = Coordinator.submit(open, server: coord, human_approval: true)

      {:ok, id} =
        Coordinator.submit(TestHelpers.build_proposal(),
          server: coord,
          evaluator_backend: TestHelpers.OddVoteBackend
        )

      assert {:ok, :deadlock} = TestHelpers.wait_for_decision(coord, id)
      assert Process.whereis(coord) == pid
      assert {:ok, :pending} = Coordinator.get_status(open_id, coord)
    end

    test "ends with the coordinator", ctx do
      {:ok, _id} =
        Coordinator.submit(TestHelpers.build_proposal(),
          server: ctx.coordinator,
          evaluator_backend: TestHelpers.SlowBackend
        )

      [%Task{pid: council}] = Map.values(:sys.get_state(ctx.coordinator).active_councils)
      monitor = Process.monitor(council)

      Process.unlink(Process.whereis(ctx.coordinator))
      GenServer.stop(ctx.coordinator, :shutdown)
      assert_receive {:DOWN, ^monitor, :process, ^council, :shutdown}, 1_000
    end
  end

  describe "a proposal for a runtime fix" do
    setup do
      previous = Application.fetch_env(:arbor_consensus, :llm_evaluator_ai_module)
      Application.put_env(:arbor_consensus, :llm_evaluator_ai_module, TestHelpers.EchoAI)

      on_exit(fn ->
        case previous do
          {:ok, module} ->
            Application.put_env(:arbor_consensus, :llm_evaluator_ai_module, module)

          :error ->
            Application.delete_env(:arbor_consensus, :llm_evaluator_ai_module)
        end
      end)

      # Not `:runtime_fix`, which would also draw the proposals of other tests.
      TopicRegistry.register_topic(%{
        topic: :runtime_fix_in_test,
        required_evaluators: [RuntimeFix],
        min_quorum: :majority,
        match_patterns: ["runtime_fix_in_test"]
      })

      :ok
    end

    test "is decided, also if a model writes its concerns as one text" do
      {_pid, coord} = TestHelpers.start_test_coordinator(evaluator_backend: RuleBased)
      vote = ~s({"vote": "approve", "reasoning": "Looks safe", "concerns": "None"})
      proposal = TestHelpers.build_proposal(%{topic: :runtime_fix_in_test, description: vote})

      {:ok, id} = Coordinator.submit(proposal, server: coord)

      assert {:ok, :approved} = TestHelpers.wait_for_decision(coord, id)
      assert {:ok, decision} = Coordinator.get_decision(id, coord)
      assert %{required_quorum: 2, primary_concerns: ["None"]} = decision
    end

    test "goes to the perspectives of its evaluator, also as the first one after a start" do
      # A development node loads a module only when it is used.
      :code.purge(RuntimeFix)
      :code.delete(RuntimeFix)

      assert [:security, :stability, :resource] =
               Voting.resolve_perspectives_from_evaluators([RuntimeFix])
    end
  end

  describe "event_sink integration" do
    # This test uses a fixed receiver name that TestEventSink.record/1 expects
    # Run synchronously to avoid conflicts with other tests using the same name
    @tag :event_sink_test
    test "forwards events to configured event sink" do
      # Ensure no stale registration from previous test runs
      # (can happen with async tests using the same fixed name)
      case Process.whereis(:test_event_sink_receiver) do
        nil -> :ok
        pid when pid != self() -> Process.unregister(:test_event_sink_receiver)
        _self -> :ok
      end

      # Use the fixed name that TestEventSink.record/1 expects
      # (TestEventSink has :test_event_sink_receiver hardcoded)
      Process.register(self(), :test_event_sink_receiver)

      {_pid, coord} =
        TestHelpers.start_test_coordinator(event_sink: TestHelpers.TestEventSink)

      {:ok, id} =
        Coordinator.submit(
          %{proposer: "sink_agent", change_type: :code_modification, description: "sink test"},
          server: coord
        )

      {:ok, _} = TestHelpers.wait_for_decision(coord, id)

      # Should receive at least one event via the sink
      assert_receive {:event_sink, _event}, 5_000

      Process.unregister(:test_event_sink_receiver)
    end
  end

  describe "authorizer integration" do
    test "authorizer allows submission and execution" do
      Process.register(self(), :test_executor_receiver)

      {_pid, coord} =
        TestHelpers.start_test_coordinator(
          authorizer: TestHelpers.AllowAllAuthorizer,
          executor: TestHelpers.TestExecutor,
          config: [auto_execute_approved: true, evaluation_timeout_ms: 5_000]
        )

      {:ok, id} =
        Coordinator.submit(
          %{proposer: "auth_agent", change_type: :code_modification, description: "auth test"},
          server: coord
        )

      {:ok, :approved} = TestHelpers.wait_for_decision(coord, id)
      assert_receive :executed, 5_000

      Process.unregister(:test_executor_receiver)
    end
  end

  # ===========================================================================
  # Execution failure handling
  # ===========================================================================

  describe "execution failure handling" do
    test "handles executor failure gracefully" do
      {_pid, coord} =
        TestHelpers.start_test_coordinator(
          evaluator_backend: TestHelpers.AlwaysApproveBackend,
          executor: TestHelpers.FailingExecutor,
          config: [auto_execute_approved: true, evaluation_timeout_ms: 5_000]
        )

      proposal = TestHelpers.build_proposal()
      {:ok, id} = Coordinator.submit(proposal, server: coord)

      {:ok, :approved} = TestHelpers.wait_for_decision(coord, id)

      # Proposal should still be approved even though execution failed
      {:ok, status} = Coordinator.get_status(id, coord)
      assert status == :approved

      # Give time for execution attempt
      Process.sleep(200)

      # Stats should still be accessible (coordinator didn't crash)
      stats = Coordinator.stats(coord)
      assert stats.total_proposals >= 1
    end
  end

  # ===========================================================================
  # force_approve execution paths
  # ===========================================================================

  describe "force_approve execution" do
    test "force_approve triggers auto-execution when configured" do
      Process.register(self(), :test_executor_receiver)

      {_pid, coord} =
        TestHelpers.start_test_coordinator(
          evaluator_backend: TestHelpers.SlowBackend,
          executor: TestHelpers.TestExecutor,
          config: [auto_execute_approved: true, evaluation_timeout_ms: 60_000]
        )

      {:ok, id} =
        Coordinator.submit(
          %{proposer: "exec_agent", change_type: :code_modification, description: "exec test"},
          server: coord
        )

      admin = TestHelpers.override_admin!()
      proof = TestHelpers.override_proof(admin, :approve, id)

      assert :ok = Coordinator.force_approve(id, admin.agent_id, proof, coord)
      # Should receive execution message (covers maybe_authorize_execution(nil, _, nil) path)
      assert_receive :executed, 5_000

      Process.unregister(:test_executor_receiver)
    end

    test "force_approve with failing executor doesn't crash" do
      {_pid, coord} =
        TestHelpers.start_test_coordinator(
          evaluator_backend: TestHelpers.SlowBackend,
          executor: TestHelpers.FailingExecutor,
          config: [auto_execute_approved: true, evaluation_timeout_ms: 60_000]
        )

      {:ok, id} =
        Coordinator.submit(
          %{proposer: "fail_exec", change_type: :code_modification, description: "fail exec"},
          server: coord
        )

      admin = TestHelpers.override_admin!()
      proof = TestHelpers.override_proof(admin, :approve, id)

      assert :ok = Coordinator.force_approve(id, admin.agent_id, proof, coord)
      # Give time for execution attempt
      Process.sleep(200)
      # Coordinator should still be alive
      assert {:ok, :approved} = Coordinator.get_status(id, coord)
    end
  end

  # ===========================================================================
  # Event sourcing recovery
  # ===========================================================================

  describe "event sourcing recovery" do
    # These tests modify global Application config
    @describetag :recovery_config

    setup do
      original_event_log = Application.fetch_env(:arbor_consensus, :event_log)
      original_recovery_strategy = Application.fetch_env(:arbor_consensus, :recovery_strategy)
      original_emit_recovery = Application.fetch_env(:arbor_consensus, :emit_recovery_events)

      on_exit(fn ->
        restore_config(:event_log, original_event_log)
        restore_config(:recovery_strategy, original_recovery_strategy)
        restore_config(:emit_recovery_events, original_emit_recovery)
      end)

      :ok
    end

    test "recovers proposals and decisions from event log" do
      now = DateTime.utc_now()
      proposal_id = "prop_recovery_#{:erlang.unique_integer([:positive])}"

      events = [
        %{
          type: "proposal.submitted",
          data: %{
            proposal_id: proposal_id,
            proposer: "agent_recovery",
            change_type: "code_modification",
            description: "recovered proposal",
            target_layer: 4,
            metadata: %{}
          },
          timestamp: now,
          global_position: 1
        },
        %{
          type: "evaluation.started",
          data: %{
            proposal_id: proposal_id,
            perspectives: [:security, :stability, :capability, :adversarial, :resource],
            council_size: 5,
            required_quorum: 3
          },
          timestamp: now,
          global_position: 2
        },
        %{
          type: "evaluation.completed",
          data: %{
            proposal_id: proposal_id,
            evaluation_id: "eval_security_1",
            perspective: "security",
            vote: "approve",
            confidence: 0.8
          },
          timestamp: now,
          global_position: 3
        },
        %{
          type: "evaluation.completed",
          data: %{
            proposal_id: proposal_id,
            evaluation_id: "eval_stability_1",
            perspective: "stability",
            vote: "approve",
            confidence: 0.85
          },
          timestamp: now,
          global_position: 4
        },
        %{
          type: "evaluation.completed",
          data: %{
            proposal_id: proposal_id,
            evaluation_id: "eval_capability_1",
            perspective: "capability",
            vote: "approve",
            confidence: 0.9
          },
          timestamp: now,
          global_position: 5
        },
        %{
          type: "evaluation.completed",
          data: %{
            proposal_id: proposal_id,
            evaluation_id: "eval_adversarial_1",
            perspective: "adversarial",
            vote: "approve",
            confidence: 0.75
          },
          timestamp: now,
          global_position: 6
        },
        %{
          type: "evaluation.completed",
          data: %{
            proposal_id: proposal_id,
            evaluation_id: "eval_resource_1",
            perspective: "resource",
            vote: "approve",
            confidence: 0.7
          },
          timestamp: now,
          global_position: 7
        },
        %{
          type: "decision.rendered",
          data: %{
            proposal_id: proposal_id,
            decision_id: "dec_#{proposal_id}",
            decision: "approved",
            approve_count: 5,
            reject_count: 0,
            abstain_count: 0,
            required_quorum: 3,
            quorum_met: true,
            primary_concerns: [],
            average_confidence: 0.8
          },
          timestamp: now,
          global_position: 8
        }
      ]

      table = TestHelpers.TestEventLog.start(events)

      Application.put_env(
        :arbor_consensus,
        :event_log,
        {TestHelpers.TestEventLog, [name: :consensus_test_event_log, table: table]}
      )

      {_pid, coord} =
        TestHelpers.start_test_coordinator(
          evaluator_backend: TestHelpers.SlowBackend,
          config: [evaluation_timeout_ms: 60_000]
        )

      # Verify recovered proposal
      {:ok, proposal} = Coordinator.get_proposal(proposal_id, coord)
      assert proposal.proposer == "agent_recovery"
      assert proposal.status == :decided

      # Verify recovered decision
      {:ok, decision} = Coordinator.get_decision(proposal_id, coord)
      assert decision.decision == :approved
      assert decision.approve_count == 5

      # Verify stats reflect recovered state
      stats = Coordinator.stats(coord)
      assert stats.total_proposals == 1
      assert stats.total_decisions == 1
    end

    test "handles interrupted evaluations with deadlock strategy" do
      now = DateTime.utc_now()
      proposal_id = "prop_interrupted_#{:erlang.unique_integer([:positive])}"

      # Proposal submitted and evaluation started but NO decision rendered.
      # Only one evaluation completed - two are missing.
      events = [
        %{
          type: "proposal.submitted",
          data: %{
            proposal_id: proposal_id,
            proposer: "agent_interrupted",
            change_type: "code_modification",
            description: "interrupted proposal",
            target_layer: 4,
            metadata: %{}
          },
          timestamp: now,
          global_position: 1
        },
        %{
          type: "evaluation.started",
          data: %{
            proposal_id: proposal_id,
            perspectives: [:security, :stability, :capability],
            council_size: 3,
            required_quorum: 2
          },
          timestamp: now,
          global_position: 2
        },
        %{
          type: "evaluation.completed",
          data: %{
            proposal_id: proposal_id,
            evaluation_id: "eval_security_1",
            perspective: "security",
            vote: "approve",
            confidence: 0.8
          },
          timestamp: now,
          global_position: 3
        }
      ]

      table = TestHelpers.TestEventLog.start(events)

      Application.put_env(
        :arbor_consensus,
        :event_log,
        {TestHelpers.TestEventLog, [name: :consensus_test_event_log, table: table]}
      )

      Application.put_env(:arbor_consensus, :recovery_strategy, :deadlock)
      Application.put_env(:arbor_consensus, :emit_recovery_events, false)

      {_pid, coord} =
        TestHelpers.start_test_coordinator(
          evaluator_backend: TestHelpers.SlowBackend,
          config: [evaluation_timeout_ms: 60_000]
        )

      # Interrupted proposal should be marked as deadlock
      {:ok, status} = Coordinator.get_status(proposal_id, coord)
      assert status == :deadlock
    end

    test "handles interrupted evaluations with resume strategy" do
      now = DateTime.utc_now()
      proposal_id = "prop_resume_#{:erlang.unique_integer([:positive])}"

      events = [
        %{
          type: "proposal.submitted",
          data: %{
            proposal_id: proposal_id,
            proposer: "agent_resume",
            change_type: "code_modification",
            description: "resume proposal",
            target_layer: 4,
            metadata: %{}
          },
          timestamp: now,
          global_position: 1
        },
        %{
          type: "evaluation.started",
          data: %{
            proposal_id: proposal_id,
            perspectives: [:security, :stability, :capability],
            council_size: 3,
            required_quorum: 2
          },
          timestamp: now,
          global_position: 2
        },
        %{
          type: "evaluation.completed",
          data: %{
            proposal_id: proposal_id,
            evaluation_id: "eval_security_1",
            perspective: "security",
            vote: "approve",
            confidence: 0.8
          },
          timestamp: now,
          global_position: 3
        }
      ]

      table = TestHelpers.TestEventLog.start(events)

      Application.put_env(
        :arbor_consensus,
        :event_log,
        {TestHelpers.TestEventLog, [name: :consensus_test_event_log, table: table]}
      )

      Application.put_env(:arbor_consensus, :recovery_strategy, :resume)
      Application.put_env(:arbor_consensus, :emit_recovery_events, false)

      {_pid, coord} =
        TestHelpers.start_test_coordinator(
          evaluator_backend: TestHelpers.AlwaysApproveBackend,
          config: [evaluation_timeout_ms: 5_000]
        )

      # With resume strategy, missing perspectives should be re-evaluated.
      # Wait for the resumed evaluation to complete.
      {:ok, status} = TestHelpers.wait_for_decision(coord, proposal_id)
      assert status in [:approved, :rejected, :deadlock]

      # Stats should show the recovered proposal
      stats = Coordinator.stats(coord)
      assert stats.total_proposals >= 1
    end

    test "handles interrupted evaluations with restart strategy" do
      now = DateTime.utc_now()
      proposal_id = "prop_restart_#{:erlang.unique_integer([:positive])}"

      events = [
        %{
          type: "proposal.submitted",
          data: %{
            proposal_id: proposal_id,
            proposer: "agent_restart",
            change_type: "code_modification",
            description: "restart proposal",
            target_layer: 4,
            metadata: %{}
          },
          timestamp: now,
          global_position: 1
        },
        %{
          type: "evaluation.started",
          data: %{
            proposal_id: proposal_id,
            perspectives: [:security, :stability, :capability],
            council_size: 3,
            required_quorum: 2
          },
          timestamp: now,
          global_position: 2
        },
        %{
          type: "evaluation.completed",
          data: %{
            proposal_id: proposal_id,
            evaluation_id: "eval_security_1",
            perspective: "security",
            vote: "approve",
            confidence: 0.8
          },
          timestamp: now,
          global_position: 3
        }
      ]

      table = TestHelpers.TestEventLog.start(events)

      Application.put_env(
        :arbor_consensus,
        :event_log,
        {TestHelpers.TestEventLog, [name: :consensus_test_event_log, table: table]}
      )

      Application.put_env(:arbor_consensus, :recovery_strategy, :restart)
      Application.put_env(:arbor_consensus, :emit_recovery_events, false)

      {_pid, coord} =
        TestHelpers.start_test_coordinator(
          evaluator_backend: TestHelpers.AlwaysApproveBackend,
          config: [evaluation_timeout_ms: 5_000]
        )

      # With restart strategy, the full council is re-spawned
      {:ok, status} = TestHelpers.wait_for_decision(coord, proposal_id)
      assert status in [:approved, :rejected, :deadlock]
    end

    test "handles recovery error gracefully" do
      # Create an empty ETS table - read_stream will return {:error, :stream_not_found}
      table = :ets.new(:empty_event_log, [:set, :public])

      Application.put_env(
        :arbor_consensus,
        :event_log,
        {TestHelpers.TestEventLog, [name: :consensus_test_event_log, table: table]}
      )

      Application.put_env(:arbor_consensus, :emit_recovery_events, false)

      {_pid, coord} = TestHelpers.start_test_coordinator()

      # Coordinator should start fresh despite recovery finding no stream
      stats = Coordinator.stats(coord)
      assert stats.total_proposals == 0
    end

    test "starts fresh when no event_log configured" do
      Application.delete_env(:arbor_consensus, :event_log)
      Application.put_env(:arbor_consensus, :emit_recovery_events, false)

      {_pid, coord} = TestHelpers.start_test_coordinator()

      stats = Coordinator.stats(coord)
      assert stats.total_proposals == 0
    end
  end

  defp restore_config(key, :error), do: Application.delete_env(:arbor_consensus, key)

  defp restore_config(key, {:ok, value}),
    do: Application.put_env(:arbor_consensus, key, value)

  defp unique_id(prefix) do
    "#{prefix}_#{System.unique_integer([:positive])}"
  end

  defp ask(coord, agent_id, params) do
    Coordinator.submit(
      %{
        proposer: agent_id,
        topic: :authorization_request,
        description: "Authorization request for arbor://comms/send -> somebody@example.com",
        context: %{params: params},
        metadata: %{principal_id: agent_id, resource_uri: "arbor://comms/send"}
      },
      server: coord,
      human_approval: true
    )
  end

  defp grant_capability(principal_id, resource_uri) do
    cap = %Arbor.Contracts.Security.Capability{
      id: "cap_" <> Base.encode16(:crypto.strong_rand_bytes(16), case: :lower),
      resource_uri: resource_uri,
      principal_id: principal_id,
      granted_at: DateTime.utc_now(),
      expires_at: nil,
      constraints: %{},
      delegation_depth: 0,
      metadata: %{"test" => true}
    }

    {:ok, :stored} = Arbor.Security.TestCapabilityMutation.put_capability(cap)
  end

  defp ensure_authorization_request_topic! do
    attrs = %{
      topic: :authorization_request,
      min_quorum: :majority,
      match_patterns: ["authorization", "approval", "request"]
    }

    case TopicRegistry.register_topic(attrs) do
      {:ok, _rule} -> :ok
      {:error, :already_exists} -> :ok
    end
  end

  describe "evaluate_force_authorization/2 (H12 regression)" do
    test "security regression (H12): human_ actors do NOT bypass :requires_approval" do
      # H12: the Coordinator previously contained a hardcoded bypass that returned
      # :ok when actor_id started with "human_" and the AuthDecision result was
      # :requires_approval. Combined with H11 (auto-grant of arbor://consensus/admin
      # to every OIDC user), this let any authenticated dashboard user force-approve
      # or force-reject any proposal regardless of trust gating.
      fake_decision = {:requires_approval, %{id: "cap_fake"}}

      result = Coordinator.evaluate_force_authorization(fake_decision, "human_attacker_123")

      assert {:error, {:unauthorized, :pending_approval}} = result,
             "H12 regression: human_ actors must not bypass the :requires_approval gate"
    end

    test "agent_ actors are denied on :requires_approval (parity with humans)" do
      fake_decision = {:requires_approval, %{id: "cap_fake"}}

      result = Coordinator.evaluate_force_authorization(fake_decision, "agent_bob")

      assert {:error, {:unauthorized, :pending_approval}} = result
    end

    test ":authorized passes through for any actor" do
      assert :ok = Coordinator.evaluate_force_authorization(:authorized, "human_alice")
      assert :ok = Coordinator.evaluate_force_authorization(:authorized, "agent_carol")
    end

    test ":error denies with consensus_admin_required" do
      result = Coordinator.evaluate_force_authorization({:error, :no_capability}, "human_dave")
      assert {:error, {:unauthorized, :consensus_admin_required}} = result
    end
  end

  describe "require_authorizer config (M6 regression)" do
    test "security regression (M6): submit with nil authorizer denies when require_authorizer is true" do
      # M6: Coordinator previously treated nil authorizer as "permit every
      # proposal." Combined with H11/H12 (now closed) that made any OIDC
      # user a root-equivalent. In strict mode the Coordinator must refuse
      # to authorize proposals when no authorizer module is wired in.
      original = Application.fetch_env(:arbor_consensus, :require_authorizer)
      on_exit(fn -> restore_config(:require_authorizer, original) end)
      Application.put_env(:arbor_consensus, :require_authorizer, true)

      {_pid, coord} =
        TestHelpers.start_test_coordinator(
          evaluator_backend: TestHelpers.AlwaysApproveBackend,
          # explicitly omit :authorizer
          authorizer: nil
        )

      result =
        Coordinator.submit(
          %{
            proposer: "any_agent",
            change_type: :code_modification,
            description: "should be denied"
          },
          server: coord
        )

      assert {:error, :no_authorizer_configured} = result,
             "M6 regression: nil authorizer in strict mode must deny — got #{inspect(result)}"
    end

    test "submit with nil authorizer continues to permit when require_authorizer is false" do
      # Inverse: dev/test default (require_authorizer: false) keeps the
      # existing permissive shape so test setups that don't wire an
      # authorizer continue to work.
      original = Application.fetch_env(:arbor_consensus, :require_authorizer)
      on_exit(fn -> restore_config(:require_authorizer, original) end)
      Application.put_env(:arbor_consensus, :require_authorizer, false)

      {_pid, coord} =
        TestHelpers.start_test_coordinator(
          evaluator_backend: TestHelpers.AlwaysApproveBackend,
          authorizer: nil
        )

      result =
        Coordinator.submit(
          %{
            proposer: "any_agent",
            change_type: :code_modification,
            description: "should be permitted"
          },
          server: coord
        )

      assert {:ok, _proposal_id} = result
    end
  end

  describe "advisory dedup + quota (M7 regression)" do
    test "security regression (M7): advisory proposals are subject to duplicate detection" do
      # M7: advisory mode used to skip check_duplicate entirely. Each
      # advisory proposal triggers 13 LLM calls for council evaluation, so
      # an agent could exhaust the daily LLM API budget by spamming
      # identical advisory queries. Duplicates must now be rejected just
      # like decision proposals.
      {_pid, coord} =
        TestHelpers.start_test_coordinator(
          evaluator_backend: TestHelpers.AlwaysApproveBackend,
          config: [evaluation_timeout_ms: 5_000]
        )

      proposal_attrs = %{
        proposer: "agent_advisory_m7",
        topic: :code_modification,
        description: "advisory M7 duplicate test",
        context: %{target_module: "Foo", code_diff: "+ bar"},
        mode: :advisory
      }

      {:ok, _first_id} = Coordinator.submit(proposal_attrs, server: coord)

      result = Coordinator.submit(proposal_attrs, server: coord)

      assert {:error, :duplicate_proposal} = result,
             "M7 regression: duplicate advisory proposal must be rejected — got #{inspect(result)}"
    end
  end
end
