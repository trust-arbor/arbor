defmodule Arbor.Orchestrator.CodingSecurityRegressionPipelineTest do
  use ExUnit.Case, async: false

  alias Arbor.Contracts.Coding.Plan
  alias Arbor.Orchestrator.CodingPlan.{ActionCatalog, BudgetPolicy, Compiler}
  alias Arbor.Orchestrator.CodingPlanTestActionCatalog

  @moduletag :fast
  @moduletag :coding_change_pipeline
  @fixture_run_deadline_unix_ms 4_102_444_800_000

  defmodule FakeActionsExecutor do
    @moduledoc false

    def execute(name, args, _workdir, _opts) do
      state = Process.get(:coding_security_pipeline_state)
      args = stringify_keys(args)

      Agent.update(state, fn current ->
        %{current | calls: current.calls ++ [{name, args}]}
      end)

      scenario = Agent.get(state, & &1.scenario)

      case dispatch(name, args, scenario, state) do
        {:ok, result} when is_map(result) -> {:ok, Jason.encode!(result)}
        other -> other
      end
    end

    defp dispatch("coding_workspace_acquire", args, _scenario, _state) do
      {:ok,
       %{
         workspace_id: "ws_security_fixture",
         repo_path: args["repo_path"],
         worktree_path: "/tmp/ws_security_fixture",
         branch: "arbor/security-fixture",
         base_commit: "base-commit",
         ownership: "owned",
         active: true
       }}
    end

    defp dispatch("coding_dependency_baseline_check", _args, _scenario, _state) do
      {:ok, %{matched: true}}
    end

    defp dispatch("acp_start_session", _args, _scenario, _state) do
      {:ok,
       %{
         worker_session_id: "worker-security-fixture",
         session_id: "session-security-fixture",
         provider: "codex",
         model: "default",
         status: "ready",
         pooled: false
       }}
    end

    defp dispatch("acp_send_message", _args, _scenario, state) do
      bump(state, :implement)

      {:ok,
       %{
         text: Jason.encode!(%{status: "implemented", summary: "fixture edit"}),
         stop_reason: "end_turn",
         session_id: "session-security-fixture",
         usage: %{}
       }}
    end

    defp dispatch("coding_worker_terminal_parse", args, _scenario, _state) do
      text = to_string(args["text"] || "")

      case Jason.decode(String.trim(text)) do
        {:ok, %{"status" => status} = decoded}
        when status in ["implemented", "declined"] and map_size(decoded) <= 2 ->
          summary = Map.get(decoded, "summary")

          if is_nil(summary) or is_binary(summary) do
            {:ok,
             %{
               valid: true,
               status: status,
               summary: summary,
               protocol_error: nil,
               text_byte_size: byte_size(text),
               text_sha256: "sha256:" <> String.duplicate("f", 64)
             }}
          else
            {:error, "unexpected terminal summary shape"}
          end

        _other ->
          {:error, "unexpected invalid terminal fixture"}
      end
    end

    defp dispatch("coding_workspace_inspect", args, scenario, state) do
      baseline = args["baseline_fingerprint"] || args[:baseline_fingerprint]
      post_turn? = is_binary(baseline) and baseline != ""
      include_committable_tree? = args["include_committable_tree"] == true

      Agent.get_and_update(state, fn current ->
        inspect_index = Map.get(current.counters, :inspect, 0) + 1
        implement_count = Map.get(current.counters, :implement, 0)

        {dirty, head_commit, fingerprint} =
          security_inspect_view(scenario, implement_count, post_turn?, inspect_index)

        turn_progressed =
          if post_turn?, do: fingerprint != baseline, else: true

        response =
          %{
            workspace_id: "ws_security_fixture",
            worktree_path: "/tmp/ws_security_fixture",
            branch: "arbor/security-fixture",
            base_commit: "base-commit",
            ownership: "owned",
            active: true,
            exists: true,
            dirty: dirty,
            head_commit: head_commit,
            changed_from_base: head_commit != "base-commit" or dirty,
            fingerprint: fingerprint,
            turn_progressed: turn_progressed
          }
          |> maybe_add_committable_tree(
            include_committable_tree?,
            length(current.validation_captures) + 1
          )

        updated = %{
          current
          | counters: Map.put(current.counters, :inspect, inspect_index),
            validation_captures:
              if(include_committable_tree?,
                do: current.validation_captures ++ [response],
                else: current.validation_captures
              )
        }

        {{:ok, response}, updated}
      end)
    end

    defp maybe_add_committable_tree(view, false, _attempt), do: view

    defp maybe_add_committable_tree(view, true, attempt) do
      Map.merge(view, %{
        committable_tree_oid: String.pad_leading(Integer.to_string(attempt, 16), 40, "b"),
        committable_tree_observed_at:
          "2026-07-25T13:00:#{String.pad_leading(Integer.to_string(attempt), 2, "0")}Z"
      })
    end

    # implement_count is the number of completed ACP sends when this inspect runs.
    defp security_inspect_view(scenario, implement_count, post_turn?, _inspect_index) do
      case scenario do
        s when s in [:validation_rework_noop, :review_rework_noop] ->
          cond do
            implement_count == 0 and not post_turn? ->
              {false, "base-commit", "fp-base"}

            # After first implement, candidate is commit-1; rework leaves it unchanged.
            true ->
              {false, "commit-1", "fp-commit-1"}
          end

        s when s in [:validation_rework_self_commit, :review_rework_self_commit] ->
          cond do
            implement_count == 0 and not post_turn? ->
              {false, "base-commit", "fp-base"}

            implement_count == 1 and not post_turn? ->
              {true, "commit-1", "fp-commit-1"}

            implement_count == 1 ->
              {true, "commit-1", "fp-commit-1"}

            implement_count >= 2 and not post_turn? ->
              {false, "commit-1", "fp-commit-1"}

            true ->
              {false, "commit-2", "fp-commit-2"}
          end

        s
        when s in [
               :validation_rework_dirty,
               :validation_approval_rework,
               :review_rework_dirty
             ] ->
          cond do
            implement_count == 0 and not post_turn? ->
              {false, "base-commit", "fp-base"}

            implement_count <= 1 ->
              {true, "commit-1", "fp-commit-1"}

            not post_turn? ->
              {true, "commit-1", "fp-commit-1"}

            true ->
              {true, "commit-1", "fp-commit-1-rework"}
          end

        _other ->
          cond do
            implement_count == 0 and not post_turn? ->
              {false, "base-commit", "fp-base"}

            true ->
              {true, "commit-1", "fp-commit-1"}
          end
      end
    end

    defp dispatch("coding_reviewed_commit", args, scenario, state) do
      commit_index = bump(state, :commit)
      dirty? = args["workspace_dirty"] in [true, "true", "1", 1]

      commit_hash =
        cond do
          # Clean adopt of the same HEAD after rework (freshness fails).
          scenario in [:validation_rework_noop, :review_rework_noop] and not dirty? ->
            "commit-1"

          # Clean self-commit after rework produces a new HEAD (fresh).
          scenario in [:validation_rework_self_commit, :review_rework_self_commit] and not dirty? ->
            "commit-2"

          true ->
            "commit-#{commit_index}"
        end

      {:ok,
       %{
         interaction_outcome: "",
         request_id: "",
         note: "",
         path: "/tmp/ws_security_fixture",
         commit_hash: commit_hash,
         message: args["message"],
         output: "committed",
         adopted: not dirty?
       }}
    end

    defp dispatch("coding_workspace_committed_change", args, scenario, state) do
      material_index = bump(state, :material)

      if scenario == :post_validation_changed_head and material_index == 2 do
        {:error, "reviewed material changed"}
      else
        commit = args["commit"]

        result = %{
          workspace_id: "ws_security_fixture",
          commit_hash: commit,
          diff: "diff for #{commit}",
          files: ["test/security_regression_test.exs", "lib/security.ex"],
          base_ref: "base-commit",
          branch: "arbor/security-fixture",
          worktree_path: "/tmp/ws_security_fixture"
        }

        result =
          case args["prior_commit"] do
            prior when is_binary(prior) and prior != "" ->
              Map.merge(result, %{
                prior_candidate_commit: prior,
                delta_diff: "security delta for #{commit}",
                delta_files: ["lib/security.ex"],
                delta_ranges: %{"lib/security.ex" => [[1, 4]]}
              })

            _other ->
              result
          end

        {:ok, result}
      end
    end

    defp dispatch("council_review_change", args, scenario, state) do
      case Arbor.Actions.Council.build_code_review_request(args) do
        {:ok, _request} -> review_response(args, scenario, state)
        {:error, reason} -> {:error, "invalid real review request: #{inspect(reason)}"}
      end
    end

    # Graph invokes the reviewed wrapper; nested pin is immutable evidence only.
    defp dispatch("coding_reviewed_validation", args, scenario, state) do
      validation_index = bump(state, :validation)

      pinned = args["pinned_action"] || args[:pinned_action]

      if pinned != "coding_security_regression_validate" do
        {:error, "unexpected pinned_action: #{inspect(pinned)}"}
      else
        security_reviewed_validation_result(args, scenario, validation_index)
      end
    end

    defp security_reviewed_validation_result(args, scenario, validation_index) do
      cond do
        scenario == :validation_approval_rework and validation_index == 1 ->
          # Operator rework at the validation approval gate: zero nested
          # evidence; graph must record prior_reviewed_commit before budget path.
          {:ok,
           %{
             interaction_outcome: "rework",
             request_id: "irq_security_validation_rework_1",
             note: "fix the failing security assertion"
           }}

        scenario == :validation_capacity ->
          {:ok,
           %{
             interaction_outcome: "",
             request_id: "",
             note: "",
             passed: false,
             reason: "validation_capacity_exceeded",
             evidence_type: "reviewed_regression_evidence",
             termination: %{
               "timed_out" => true,
               "killed" => false,
               "output_limit_exceeded" => false,
               "cancelled" => false
             },
             review_attestation_id: args["review_attestation_id"] || args[:review_attestation_id]
           }}

        scenario in [
          :validation_rework_dirty,
          :validation_rework_self_commit,
          :validation_rework_noop
        ] and validation_index == 1 ->
          {:ok,
           %{
             interaction_outcome: "",
             request_id: "",
             note: "",
             passed: false,
             reason: "candidate_tests_failed",
             evidence_type: "reviewed_regression_evidence",
             termination: nil
           }}

        true ->
          {:ok,
           %{
             interaction_outcome: "",
             request_id: "",
             note: "",
             passed: true,
             reason: "security_regression_validated",
             evidence_type: "reviewed_regression_evidence",
             termination: nil
           }}
      end
    end

    defp dispatch("acp_close_session", _args, _scenario, _state) do
      {:ok, %{worker_session_id: "worker-security-fixture", status: "closed"}}
    end

    defp dispatch("coding_workspace_release", args, _scenario, _state) do
      {:ok,
       %{
         workspace_id: "ws_security_fixture",
         status: "retained",
         mode: args["mode"],
         active: false
       }}
    end

    defp dispatch("git_pr", _args, _scenario, _state) do
      {:ok, %{url: "https://example.test/pr/1", number: 1, draft: true}}
    end

    defp dispatch(name, _args, _scenario, _state), do: {:error, "unexpected action: #{name}"}

    defp review_response(args, scenario, state) do
      review_index = bump(state, :review)

      case scenario do
        :unattested_human_review_deadlock ->
          # Live dogfood shape: security veto + quorum failure forces human_review
          # without issuing a review_attestation_id.
          feedback = %{
            "recommendation" => "revise",
            "tier" => %{"decision" => "human_review"},
            "verdict" => %{"weaknesses" => ["security_veto"]}
          }

          result = %{
            status: "reviewed",
            tier_decision: "human_review",
            recommendation: "revise",
            decision: "deadlock",
            approve_count: 0,
            reject_count: 0,
            abstain_count: 0,
            quorum_met: false,
            human_required: true,
            security_veto: true,
            authority_widening: false,
            blast_radius: "high",
            tier_reasons: ["security_veto", "quorum_not_met"],
            persistence: %{"status" => "recorded"},
            feedback: feedback,
            feedback_json: Jason.encode!(feedback)
          }

          {:ok, Map.merge(result, review_decision_fields("human_review", args))}

        _other ->
          tier =
            cond do
              scenario == :human_success ->
                "human_review"

              scenario in [:review_rework_dirty, :review_rework_self_commit, :review_rework_noop] and
                  review_index == 1 ->
                "rework"

              true ->
                "auto_proceed"
            end

          result = review_payload(tier, args)

          if tier in ["auto_proceed", "human_review"] do
            {:ok, Map.put(result, :review_attestation_id, "attestation-#{review_index}")}
          else
            {:ok, result}
          end
      end
    end

    defp review_payload(tier, args) do
      feedback = %{
        "recommendation" => if(tier == "rework", do: "revise", else: "keep"),
        "tier" => %{"decision" => tier},
        "verdict" => %{"weaknesses" => []}
      }

      Map.merge(
        %{
          status: "reviewed",
          tier_decision: tier,
          recommendation: if(tier == "rework", do: "revise", else: "keep"),
          decision: "approved",
          approve_count: 1,
          reject_count: 0,
          abstain_count: 0,
          quorum_met: true,
          human_required: tier == "human_review",
          security_veto: false,
          authority_widening: false,
          blast_radius: "low",
          tier_reasons: ["fixture"],
          persistence: %{"status" => "recorded"},
          feedback: feedback,
          feedback_json: Jason.encode!(feedback)
        },
        review_decision_fields(tier, args)
      )
    end

    defp review_decision_fields(tier, args) do
      cycle = parse_cycle(args["review_cycle"])
      ledger = args["finding_ledger"] || %{}
      findings = Map.get(ledger, "findings", %{})

      updates =
        if tier == "rework" do
          []
        else
          Enum.map(findings, fn {id, _finding} -> %{"id" => id, "state" => "fixed"} end)
        end

      new_findings =
        if tier == "rework" and cycle == 1 do
          [
            %{
              "severity" => "blocking",
              "title" => "security fixture blocker",
              "required_action" => "fix the security fixture blocker",
              "anchor" => %{"path" => "lib/security.ex", "side" => "new", "line" => 1},
              "evidence" => "fixture evidence"
            }
          ]
        else
          []
        end

      report = %{
        "vote" => if(tier == "rework", do: "reject", else: "approve"),
        "finding_updates" => updates,
        "new_findings" => new_findings
      }

      branch = %{
        "id" => "security",
        "status" => "success",
        "context_updates" => %{"last_response" => Jason.encode!(report)}
      }

      {:ok, decision} =
        Arbor.Actions.Consensus.DecideReview.run(
          %{
            results: [branch],
            review_cycle: cycle,
            finding_ledger: ledger,
            delta_ranges: args["delta_ranges"] || %{}
          },
          %{}
        )

      %{
        review_cycle: decision["review_cycle"],
        finding_ledger: decision["finding_ledger"],
        review_disposition: decision["review_disposition"]
      }
    end

    defp parse_cycle(cycle) when is_integer(cycle), do: cycle
    defp parse_cycle(cycle) when is_binary(cycle), do: String.to_integer(cycle)

    defp bump(state, key) do
      Agent.get_and_update(state, fn current ->
        next = Map.get(current.counters, key, 0) + 1
        {next, %{current | counters: Map.put(current.counters, key, next)}}
      end)
    end

    defp stringify_keys(map) do
      Map.new(map, fn
        {key, value} when is_atom(key) -> {Atom.to_string(key), value}
        pair -> pair
      end)
    end
  end

  setup_all do
    template_path =
      Application.app_dir(:arbor_orchestrator, "priv/pipelines/coding-change-v1.dot")

    {:ok, action_catalog} =
      ActionCatalog.snapshot(modules: CodingPlanTestActionCatalog.modules())

    %{
      template_source: File.read!(template_path),
      action_catalog: action_catalog
    }
  end

  test "compiled security-attested route uses action-owned validation evidence", ctx do
    assert {{:ok, result}, calls} =
             run_fixture(:auto_success, ctx, "binding", %{
               "validation_candidate_tree_oid" => "synthetic-final-tree",
               "validation_observed_at" => "synthetic-final-time"
             })

    assert result.context["status"] == "change_committed"
    assert "route_security_attested_auto" in result.completed_nodes
    assert "capture_validation_workspace" in result.completed_nodes
    assert called?(calls, "coding_workspace_inspect")

    assert [capture] = validation_captures()
    assert capture[:committable_tree_oid] == String.duplicate("b", 39) <> "1"
    assert capture[:committable_tree_observed_at] == "2026-07-25T13:00:01Z"
    assert result.context["validation_candidate_tree_oid"] == capture[:committable_tree_oid]
    assert result.context["validation_observed_at"] == capture[:committable_tree_observed_at]
    refute result.context["validation_candidate_tree_oid"] == "synthetic-final-tree"
    refute result.context["validation_observed_at"] == "synthetic-final-time"
  end

  test "default plan budget pins the intensive validator timeout", ctx do
    assert {{:ok, result}, calls} = run_fixture(:auto_success, ctx)

    assert result.context["status"] == "change_committed",
           "pipeline stopped without success: #{inspect(current: result.context["current_node"], completed: result.completed_nodes, calls: calls)}"

    assert [{"coding_reviewed_validation", validator_args}] =
             calls_for(calls, "coding_reviewed_validation")

    assert validator_args["review_attestation_id"] == "attestation-1"
    assert validator_args["pinned_action"] == "coding_security_regression_validate"
    assert validator_args["pinned_profile_id"] == "security_regression"
    assert {:ok, pinned} = Jason.decode(validator_args["pinned_params_json"])
    assert pinned["timeout"] == 900_000
    # Whole-stage budget is min(2 × intensive child, wall_clock); wall is 900_000.
    assert pinned["stage_timeout"] == 900_000
    assert validator_args["stage_timeout"] == 900_000

    assert [{"council_review_change", review_args}] =
             calls_for(calls, "council_review_change")

    assert review_args["workspace_id"] == "ws_security_fixture"
    assert review_args["commit_hash"] == "commit-1"
    assert review_args["validation_profile"] == "security_regression"
    assert review_args["review_cycle"] == 1
    assert review_args["finding_ledger"] == %{}
    assert review_args["delta_diff"] == ""
    assert review_args["delta_files"] == []
    assert review_args["delta_ranges"] == %{}
    refute Map.has_key?(review_args, "prior_candidate_commit")

    assert review_args["test_paths"] == [
             "apps/arbor_security/test/a_security_test.exs",
             "apps/arbor_security/test/z_security_test.exs"
           ]

    assert [first_material, final_material] =
             Enum.map(calls_for(calls, "coding_workspace_committed_change"), &elem(&1, 1))

    assert first_material["commit"] == "commit-1"
    assert final_material["commit"] == "commit-1"
    assert "post_validation_committed_change" in result.completed_nodes
  end

  test "eligible human review validates and rechecks before the human terminal", ctx do
    assert {{:ok, result}, calls} = run_fixture(:human_success, ctx, "human_required")
    assert result.context["status"] == "human_review_required"
    assert called?(calls, "coding_reviewed_validation")
    assert called?(calls, "coding_workspace_committed_change", 2)
    assert "post_validation_committed_change" in result.completed_nodes
  end

  test "trusted security validation capacity reaches capacity terminal without worker rework",
       ctx do
    assert {{:ok, result}, calls} = run_fixture(:validation_capacity, ctx)

    assert result.context["status"] == "validation_capacity_exceeded",
           "expected capacity terminal, got: #{inspect(current: result.context["current_node"], status: result.context["status"], completed: result.completed_nodes, calls: calls)}"

    assert "status_validation_capacity_exceeded" in result.completed_nodes
    assert "prep_release_mode_retain" in result.completed_nodes
    assert "release_workspace" in result.completed_nodes
    assert called?(calls, "coding_reviewed_validation", 1)
    # Capacity retains workspace and must not open ACP worker rework.
    refute called?(calls, "acp_send_message", 2)
    refute "build_validation_rework_prompt" in result.completed_nodes
    refute "check_validation_category_budget" in result.completed_nodes
    assert called?(calls, "coding_workspace_release", 1)

    assert [{"coding_workspace_release", release_args}] =
             calls_for(calls, "coding_workspace_release")

    assert release_args["mode"] == "retain"
  end

  test "unattested human_review deadlock fails closed before security validator", ctx do
    assert {{:ok, result}, calls} =
             run_fixture(:unattested_human_review_deadlock, ctx, "binding")

    assert result.context["status"] == "human_review_required",
           "expected human_review_required terminal, got: #{inspect(current: result.context["current_node"], status: result.context["status"], completed: result.completed_nodes, calls: calls)}"

    refute called?(calls, "coding_reviewed_validation")
    refute "validate" in result.completed_nodes
    refute "hoist_review_attestation_id" in result.completed_nodes
    refute "post_validation_committed_change" in result.completed_nodes
    assert "route_security_attested_human" in result.completed_nodes
    assert "status_human_review_required" in result.completed_nodes
    assert called?(calls, "council_review_change", 1)
  end

  test "validation approval rework records prior_reviewed_commit before rework budget path",
       ctx do
    assert {{:ok, result}, calls} = run_fixture(:validation_approval_rework, ctx)
    assert result.context["status"] == "change_committed"
    assert "hoist_validation_approval_note" in result.completed_nodes
    assert "remember_validation_reviewed_commit" in result.completed_nodes
    assert "check_validation_category_budget" in result.completed_nodes

    remember_idx =
      Enum.find_index(result.completed_nodes, &(&1 == "remember_validation_reviewed_commit"))

    budget_idx =
      Enum.find_index(result.completed_nodes, &(&1 == "check_validation_category_budget"))

    assert is_integer(remember_idx) and is_integer(budget_idx)
    assert remember_idx < budget_idx

    assert result.context["prior_reviewed_commit"] in ["commit-1", "commit-2"]
    assert result.context["approval_request_id"] == "irq_security_validation_rework_1"
    assert result.context["approval_note"] == "fix the failing security assertion"

    assert [{"acp_send_message", _initial}, {"acp_send_message", rework}] =
             calls_for(calls, "acp_send_message")

    assert rework["prompt"] =~
             "Operator approval note (when present): fix the failing security assertion"

    assert rework["prompt"] =~
             "Approval request id (when present): irq_security_validation_rework_1"

    # First call is approval-rework (control only); second is post-rework approve.
    assert called?(calls, "coding_reviewed_validation", 2)
    assert_single_worker(calls, 2)
  end

  for {scenario, source} <- [
        {:validation_rework_dirty, :validation},
        {:review_rework_dirty, :review}
      ] do
    test "#{source} rework with dirty changes creates a fresh commit, review, and token", ctx do
      assert {{:ok, result}, calls} = run_fixture(unquote(scenario), ctx)
      assert result.context["status"] == "change_committed"
      assert called?(calls, "coding_reviewed_commit", 2)
      assert called?(calls, "council_review_change", 2)
      assert_single_worker(calls, 2)
      assert "compare_security_rework_commit" in result.completed_nodes
      assert "check_security_rework_fresh" in result.completed_nodes

      reviews = calls_for(calls, "council_review_change")

      assert Enum.map(reviews, fn {_name, args} -> args["diff"] end) == [
               "diff for commit-1",
               "diff for commit-2"
             ]

      [first_review, second_review] = Enum.map(reviews, &elem(&1, 1))
      assert first_review["review_cycle"] == 1
      assert second_review["review_cycle"] == 2
      assert second_review["prior_candidate_commit"] == "commit-1"
      assert second_review["finding_ledger"]["review_cycle"] == 1
      assert second_review["delta_diff"] == "security delta for commit-2"
      assert second_review["delta_files"] == ["lib/security.ex"]
      assert second_review["delta_ranges"] == %{"lib/security.ex" => [[1, 4]]}

      assert Enum.any?(calls_for(calls, "coding_workspace_committed_change"), fn {_name, args} ->
               args["prior_commit"] == "commit-1" and args["commit"] == "commit-2"
             end)

      assert "route_review_material" in result.completed_nodes
      assert "prep_review_delta_diff" in result.completed_nodes
      assert "prep_review_delta_files" in result.completed_nodes
      assert "prep_review_delta_ranges" in result.completed_nodes

      if unquote(source) == :validation do
        assert "snapshot_validation_prior_commit" in result.completed_nodes
        assert "snapshot_validation_prior_candidate_commit" in result.completed_nodes
        assert "inc_validation_review_cycle" in result.completed_nodes
      else
        assert "snapshot_review_prior_commit" in result.completed_nodes
        assert "snapshot_review_prior_candidate_commit" in result.completed_nodes
        assert "inc_review_cycle" in result.completed_nodes
      end

      validator_ids =
        calls
        |> calls_for("coding_reviewed_validation")
        |> Enum.map(fn {_name, args} -> args["review_attestation_id"] end)

      if unquote(source) == :validation do
        assert validator_ids == ["attestation-1", "attestation-2"]
      else
        assert validator_ids == ["attestation-2"]
      end
    end
  end

  for scenario <- [:validation_rework_self_commit, :review_rework_self_commit] do
    test "#{scenario} accepts a clean self-committed fresh HEAD", ctx do
      assert {{:ok, result}, calls} = run_fixture(unquote(scenario), ctx)
      assert result.context["status"] == "change_committed"
      # First dirty commit + second clean adopt both pass through the reviewed gate
      # so self-commit cannot skip operator approval.
      assert called?(calls, "coding_reviewed_commit", 2)
      assert called?(calls, "council_review_change", 2)
      assert_single_worker(calls, 2)
      assert result.context["prior_reviewed_commit"] == "commit-1"
      assert result.context["commit_hash"] == "commit-2"
      assert result.context["fresh_rework_commit"] == true
    end
  end

  for scenario <- [:validation_rework_noop, :review_rework_noop] do
    test "#{scenario} rejects rework no-op before re-presenting the prior candidate", ctx do
      assert {{:ok, result}, calls} = run_fixture(unquote(scenario), ctx)
      # Owner-observed per-turn fingerprint is authoritative: a rework turn that
      # makes no workspace progress fails closed without re-committing/re-reviewing
      # the previous candidate.
      assert result.context["status"] == "pipeline_error"
      assert result.context["error"] == "worker_turn_no_progress"
      assert "error_worker_turn_no_progress" in result.completed_nodes
      assert_single_worker(calls, 2)
      refute "error_security_rework_not_fresh" in result.completed_nodes
      # Only the first turn commits/reviews; rework no-op never re-presents it.
      assert called?(calls, "coding_reviewed_commit", 1)
      assert called?(calls, "council_review_change", 1)
    end
  end

  test "changed HEAD after validation fails closed before publication", ctx do
    assert {{:ok, result}, calls} = run_fixture(:post_validation_changed_head, ctx)
    assert result.context["status"] == "validation_failed"
    assert called?(calls, "coding_reviewed_validation", 1)
    assert called?(calls, "coding_workspace_committed_change", 2)
    assert "error_post_validation_committed_change" in result.completed_nodes
    refute "status_change_committed" in result.completed_nodes
  end

  defp run_fixture(scenario, ctx, review_profile \\ "binding", initial_overrides \\ %{}) do
    {:ok, state} =
      Agent.start(fn ->
        %{scenario: scenario, calls: [], counters: %{}, validation_captures: []}
      end)

    on_exit(fn ->
      Process.delete(:coding_security_pipeline_state)
      Process.delete(:coding_security_validation_captures)
      stop_agent(state)
    end)

    Process.put(:coding_security_pipeline_state, state)

    {:ok, plan} =
      Plan.new(%{
        "version" => 1,
        "task" => "Prove a reviewed security regression",
        "repo_root" => "/tmp/security-profile-repo",
        "worker" => %{"provider" => "codex"},
        "validation_profile" => "security_regression",
        "review_profile" => review_profile,
        "requested_paths" => [
          "apps/arbor_security/test/z_security_test.exs",
          "apps/arbor_security/test/a_security_test.exs"
        ]
      })

    assert plan.budgets["wall_clock_ms"] == 900_000

    assert {:ok, compilation} =
             Compiler.compile(plan,
               template_source: ctx.template_source,
               action_catalog: ctx.action_catalog
             )

    initial_values =
      Map.merge(compilation.initial_values, %{
        "session.agent_id" => "agent-security-fixture",
        "session.task_id" => "task-security-fixture",
        "session.run_deadline_unix_ms" => @fixture_run_deadline_unix_ms
      })
      |> Map.merge(fixture_budget_values(plan.budgets["wall_clock_ms"]))
      |> Map.merge(initial_overrides)

    result =
      Arbor.Orchestrator.run(compilation.dot_source,
        authorization: false,
        actions_executor: FakeActionsExecutor,
        initial_values: initial_values,
        max_steps: 300,
        sleep_fn: fn _milliseconds -> :ok end
      )

    snapshot = Agent.get(state, & &1)
    Process.put(:coding_security_validation_captures, snapshot.validation_captures)
    calls = snapshot.calls
    {result, calls}
  end

  defp fixture_budget_values(wall_clock_ms) do
    {:ok, allocation} = BudgetPolicy.allocate(wall_clock_ms, wall_clock_ms)

    allocation
    |> Map.new(fn {key, value} ->
      {"coding_budget.#{key}", value}
    end)
    |> Map.put("coding_budget.interaction_wait_ms", wall_clock_ms)
  end

  defp calls_for(calls, action), do: Enum.filter(calls, fn {name, _args} -> name == action end)

  defp validation_captures do
    Process.get(:coding_security_validation_captures, [])
  end

  defp called?(calls, action, count \\ nil) do
    actual = length(calls_for(calls, action))
    if is_nil(count), do: actual > 0, else: actual == count
  end

  defp assert_single_worker(calls, send_count) do
    assert called?(calls, "acp_start_session", 1)
    assert called?(calls, "acp_send_message", send_count)

    assert Enum.all?(calls_for(calls, "acp_send_message"), fn {_name, args} ->
             args["worker_session_id"] == "worker-security-fixture"
           end)
  end

  defp stop_agent(pid) do
    Agent.stop(pid)
  catch
    :exit, {:noproc, _} -> :ok
    :exit, {:shutdown, _} -> :ok
  end
end
