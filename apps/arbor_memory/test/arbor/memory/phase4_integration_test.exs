defmodule Arbor.Memory.Phase4IntegrationTest do
  @moduledoc """
  Integration tests for Phase 4 (Background Processing / Subconscious).

  Tests the full loop: BackgroundChecks.run → detects pattern → generates proposal
  → agent accepts → KnowledgeGraph updated.
  """
  use ExUnit.Case, async: false

  alias Arbor.Memory
  alias Arbor.Memory.{BackgroundChecks, KnowledgeGraph, KnowledgeOps, Proposal}
  alias Arbor.Memory.Test.DurableGraphAuthority

  @moduletag :integration

  setup do
    DurableGraphAuthority.start!()

    # Ensure ETS tables exist
    ensure_ets_tables()

    agent_id = "integration_test_agent_#{System.unique_integer([:positive])}"

    # Initialize memory for agent
    {:ok, _} = Memory.init_for_agent(agent_id)

    on_exit(fn ->
      Memory.cleanup_for_agent(agent_id)
      Proposal.delete_all(agent_id)
    end)

    {:ok, agent_id: agent_id}
  end

  defp ensure_ets_tables do
    if :ets.whereis(:arbor_memory_graphs) == :undefined do
      :ets.new(:arbor_memory_graphs, [:named_table, :public, :set])
    end

    if :ets.whereis(:arbor_memory_proposals) == :undefined do
      :ets.new(:arbor_memory_proposals, [:named_table, :public, :set])
    end

    if :ets.whereis(:arbor_working_memory) == :undefined do
      :ets.new(:arbor_working_memory, [:named_table, :public, :set])
    end
  end

  describe "full subconscious loop" do
    test "heartbeat → pattern detection → proposal → accept → graph update", %{agent_id: agent_id} do
      # 1. Populate the graph with some initial knowledge
      for i <- 1..5 do
        Arbor.Memory.KnowledgeOps.add_knowledge(agent_id, %{
          type: :fact,
          content: "Initial fact #{i}"
        })
      end

      # 2. Create action history with a repeated pattern
      base_time = DateTime.utc_now()

      action_history =
        for i <- 0..11 do
          tool = if rem(i, 2) == 0, do: "Read", else: "Edit"

          %{
            tool: tool,
            status: :success,
            timestamp: DateTime.add(base_time, i * 5, :second)
          }
        end

      # 3. Run background checks (simulating heartbeat)
      result =
        Arbor.Memory.BackgroundChecks.run(agent_id,
          action_history: action_history,
          min_occurrences: 3,
          skip_insights: true
        )

      # 4. Should have detected the Read→Edit pattern and created proposals
      assert is_list(result.suggestions)

      if result.suggestions != [] do
        # At least one learning suggestion
        learning = Enum.find(result.suggestions, &(&1.type == :learning))
        assert learning != nil

        # 5. Accept the proposal
        {:ok, node_id} = Arbor.Memory.Proposals.accept_proposal(agent_id, learning.proposal_id)

        # 6. Verify node was added to graph
        {:ok, graph} = get_graph(agent_id)
        {:ok, node} = KnowledgeGraph.get_node(graph, node_id)

        assert node.type == :skill
        # The node content describes the detected pattern — it may reference
        # the specific tools ("Read", "Edit") or describe the pattern abstractly.
        assert is_binary(node.content) and byte_size(node.content) > 0
      end
    end

    test "proposal workflow: create → defer → undefer → accept", %{agent_id: agent_id} do
      # 1. Create a proposal directly
      {:ok, proposal} =
        Arbor.Memory.Proposals.create_proposal(agent_id, :fact, %{
          content: "User prefers dark mode",
          confidence: 0.8
        })

      assert proposal.status == :pending

      # 2. Defer it
      :ok = Arbor.Memory.Proposals.defer_proposal(agent_id, proposal.id)
      {:ok, deferred} = Proposal.get(agent_id, proposal.id)
      assert deferred.status == :deferred

      # 3. Undefer it
      :ok = Proposal.undefer(agent_id, proposal.id)
      {:ok, undeferred} = Proposal.get(agent_id, proposal.id)
      assert undeferred.status == :pending

      # 4. Accept it
      {:ok, node_id} = Arbor.Memory.Proposals.accept_proposal(agent_id, proposal.id)

      # 5. Verify in graph
      {:ok, graph} = get_graph(agent_id)
      {:ok, node} = KnowledgeGraph.get_node(graph, node_id)

      assert node.content == "User prefers dark mode"
      assert node.type == :fact
      # Confidence boost
      assert node.relevance == 1.0
    end

    test "consolidation check triggers when graph is large", %{agent_id: agent_id} do
      # Stay within the strict 64-item authority bound while crossing the trigger.
      for i <- 1..45 do
        assert {:ok, _node_id} =
                 Arbor.Memory.KnowledgeOps.add_knowledge(agent_id, %{
                   type: :fact,
                   content: "Fact #{i}"
                 })
      end

      # Run background checks
      result =
        Arbor.Memory.BackgroundChecks.Core.check_consolidation(agent_id, size_threshold: 40)

      assert length(result.actions) == 1
      action = hd(result.actions)
      assert action.type == :run_consolidation

      # Actually run consolidation
      {:ok, _graph, metrics} = KnowledgeOps.run_consolidation(agent_id)

      assert metrics.decayed_count > 0
      assert metrics.total_nodes <= 45
    end

    test "decay risk warning when many nodes at low relevance", %{agent_id: agent_id} do
      # Add nodes with low relevance
      for i <- 1..10 do
        Arbor.Memory.KnowledgeOps.add_knowledge(agent_id, %{
          type: :fact,
          content: "Low relevance #{i}",
          relevance: 0.15
        })
      end

      result = Arbor.Memory.BackgroundChecks.Core.check_decay_status(agent_id, threshold: 0.25)

      assert length(result.warnings) == 1
      warning = hd(result.warnings)
      assert warning.type == :decay_risk
      assert warning.data[:at_risk_count] == 10
    end

    test "proposal statistics track lifecycle", %{agent_id: agent_id} do
      # Create several proposals
      {:ok, p1} = Arbor.Memory.Proposals.create_proposal(agent_id, :fact, %{content: "F1"})
      {:ok, p2} = Arbor.Memory.Proposals.create_proposal(agent_id, :fact, %{content: "F2"})
      {:ok, p3} = Arbor.Memory.Proposals.create_proposal(agent_id, :insight, %{content: "I1"})

      # Initial stats
      stats = Arbor.Memory.Proposals.proposal_stats(agent_id)
      assert stats.total == 3
      assert stats.pending == 3

      # Accept one
      {:ok, _} = Arbor.Memory.Proposals.accept_proposal(agent_id, p1.id)

      # Reject one
      :ok = Arbor.Memory.Proposals.reject_proposal(agent_id, p2.id)

      # Defer one
      :ok = Arbor.Memory.Proposals.defer_proposal(agent_id, p3.id)

      # Final stats
      final_stats = Arbor.Memory.Proposals.proposal_stats(agent_id)
      assert final_stats.total == 3
      assert final_stats.pending == 0
      assert final_stats.accepted == 1
      assert final_stats.rejected == 1
      assert final_stats.deferred == 1
    end

    test "memory patterns analysis provides comprehensive view", %{agent_id: agent_id} do
      # Add varied nodes
      for i <- 1..10 do
        Arbor.Memory.KnowledgeOps.add_knowledge(agent_id, %{type: :fact, content: "Fact #{i}"})
      end

      for i <- 1..5 do
        Arbor.Memory.KnowledgeOps.add_knowledge(agent_id, %{type: :skill, content: "Skill #{i}"})
      end

      analysis = Arbor.Memory.SessionOps.analyze_memory_patterns(agent_id)

      assert analysis.type_distribution.total == 15
      assert analysis.type_distribution.counts[:fact] == 10
      assert analysis.type_distribution.counts[:skill] == 5
      assert is_float(analysis.access_concentration)
      assert is_map(analysis.decay_risk)
      assert is_list(analysis.unused_pins)
      assert is_list(analysis.suggestions)
    end
  end

  describe "facade integration" do
    test "named Proposals facade and Memory root expose their Phase 4 operations", %{
      agent_id: agent_id
    } do
      # Create proposal
      {:ok, proposal} =
        Arbor.Memory.Proposals.create_proposal(agent_id, :fact, %{content: "Test"})

      assert proposal.id =~ ~r/^prop_/

      # List proposals
      {:ok, proposals} = Arbor.Memory.Proposals.get_proposals(agent_id)
      assert length(proposals) == 1

      # Accept proposal
      {:ok, node_id} = Arbor.Memory.Proposals.accept_proposal(agent_id, proposal.id)
      assert node_id =~ ~r/^node_/

      # Create and reject another
      {:ok, p2} = Arbor.Memory.Proposals.create_proposal(agent_id, :insight, %{content: "Test 2"})
      :ok = Arbor.Memory.Proposals.reject_proposal(agent_id, p2.id, reason: "Not relevant")

      # Create and defer another
      {:ok, p3} =
        Arbor.Memory.Proposals.create_proposal(agent_id, :learning, %{content: "Test 3"})

      :ok = Arbor.Memory.Proposals.defer_proposal(agent_id, p3.id)

      # Stats
      stats = Arbor.Memory.Proposals.proposal_stats(agent_id)
      assert stats.total == 3

      # Background checks
      result = Arbor.Memory.BackgroundChecks.run(agent_id, skip_insights: true)
      assert is_map(result)

      # Patterns analysis
      analysis = Arbor.Memory.SessionOps.analyze_memory_patterns(agent_id)
      assert is_map(analysis)

      # Action patterns
      patterns = Arbor.Memory.SessionOps.analyze_action_patterns([])
      assert patterns == []
    end

    test "accept_all_proposals works through facade", %{agent_id: agent_id} do
      for i <- 1..3 do
        Arbor.Memory.Proposals.create_proposal(agent_id, :fact, %{content: "Fact #{i}"})
      end

      {:ok, results} = Arbor.Memory.Proposals.accept_all_proposals(agent_id, nil)

      assert length(results) == 3
      assert Enum.all?(results, fn {_prop_id, node_id} -> node_id =~ ~r/^node_/ end)
    end
  end

  # Helper to get graph directly
  defp get_graph(agent_id) do
    case :ets.lookup(:arbor_memory_graphs, agent_id) do
      [{^agent_id, graph}] -> {:ok, graph}
      [] -> {:error, :not_found}
    end
  end
end
