defmodule Arbor.Orchestrator.CodingPlan.SemanticPreflightTest do
  alias Arbor.Actions.Host.CrossApp, as: HostCrossApp
  alias Arbor.Actions.Host.Review, as: HostReview

  use ExUnit.Case, async: true

  alias Arbor.Contracts.Coding.{CandidateMaterialization, Plan, WorkPacket}

  alias Arbor.Orchestrator.CodingPlan.{
    ActionCatalog,
    Compiler,
    Profiles,
    SemanticPreflight,
    ValidationProgram,
    WorkerPhaseCore
  }

  alias Arbor.Orchestrator.Dot.Parser
  alias Arbor.Orchestrator.IR.Compiler, as: IRCompiler
  alias Arbor.Orchestrator.CodingPlanTestActionCatalog

  @moduletag :fast

  setup_all do
    template_path =
      Application.app_dir(:arbor_orchestrator, "priv/pipelines/coding-change-v1.dot")

    {:ok, catalog} = ActionCatalog.snapshot(modules: CodingPlanTestActionCatalog.modules())

    %{template_source: File.read!(template_path), action_catalog: catalog}
  end

  test "default binding compilation passes semantic preflight deterministically", ctx do
    assert {:ok, compilation} = compile(plan!(), ctx)
    assert {:ok, second} = compile(plan!(), ctx)
    assert compilation.graph_hash == second.graph_hash

    graph = compiled_graph!(compilation.dot_source)
    assert {:ok, profile} = Profiles.fetch_executable("default")

    assert :ok =
             preflight(graph, profile["semantic_policy"], review_profile: "binding")

    expected_timeout = graph.nodes["validate"].attrs["param.timeout"]

    wrong_timeout =
      update_in(
        graph.nodes["validate"].attrs,
        &Map.put(&1, "param.timeout", expected_timeout - 1)
      )

    assert {:error, {:semantic_preflight_failed, timeout_errors}} =
             preflight(wrong_timeout, profile["semantic_policy"], review_profile: "binding")

    assert Enum.any?(timeout_errors, &(&1["code"] == "validation_parameter_violation"))

    # Structural: skip-review edge removed so review dominates publication.
    refute has_edge?(
             parse!(compilation.dot_source),
             "route_after_commit",
             "route_publish",
             "context.submit_review=false"
           )
  end

  test "worker phase derivation nodes are pinned on compiled graphs", ctx do
    assert {:ok, profile} = Profiles.fetch_executable("default")

    for checkpoint_policy <- ["direct", "design_required"] do
      plan = v2_plan!(checkpoint_policy)
      assert {:ok, packet_json} = WorkPacket.canonical_bytes(plan.work_packet)
      assert {:ok, compilation} = compile(plan, ctx)
      graph = compiled_graph!(compilation.dot_source)

      assert :ok =
               preflight(graph, profile["semantic_policy"],
                 review_profile: "binding",
                 checkpoint_policy: checkpoint_policy,
                 checkpoint_work_packet_json: packet_json,
                 design_checkpoint_timeout_ms: plan.budgets["inactivity_timeout_ms"]
               )

      for node_id <- WorkerPhaseCore.derivation_nodes() do
        assert Map.has_key?(graph.nodes, node_id),
               "missing derivation node #{node_id} for #{checkpoint_policy}"
      end

      dropped = %{
        graph
        | nodes: Map.delete(graph.nodes, "mark_implementation_phase"),
          edges:
            Enum.reject(graph.edges, fn edge ->
              edge.from == "mark_implementation_phase" or
                edge.to == "mark_implementation_phase"
            end),
          adjacency: %{},
          reverse_adjacency: %{}
      }

      assert {:error, {:semantic_preflight_failed, errors}} =
               preflight(dropped, profile["semantic_policy"],
                 review_profile: "binding",
                 checkpoint_policy: checkpoint_policy,
                 checkpoint_work_packet_json: packet_json,
                 design_checkpoint_timeout_ms: plan.budgets["inactivity_timeout_ms"]
               )

      assert Enum.any?(errors, fn error ->
               error["code"] == "worker_phase_derivation_nodes_missing" and
                 "mark_implementation_phase" in error["detail"]["missing_nodes"]
             end)
    end
  end

  test "cross_app loop pins fail closed on caller progress params and rewired edges", ctx do
    plan = plan!(%{"validation_profile" => "cross_app"})
    assert {:ok, compilation} = compile(plan, ctx)
    graph = compiled_graph!(compilation.dot_source)
    assert {:ok, profile} = Profiles.fetch_executable("cross_app")

    assert :ok = preflight(graph, profile["semantic_policy"], review_profile: "binding")

    caller_progress =
      update_in(
        graph.nodes["validate"].attrs,
        &Map.put(&1, "param.cross_app_progress", "{\"status\":\"completed\"}")
      )

    assert {:error, {:semantic_preflight_failed, caller_errors}} =
             preflight(caller_progress, profile["semantic_policy"], review_profile: "binding")

    assert Enum.any?(caller_errors, &(&1["code"] == "validation_parameter_violation"))

    missing_keys =
      update_in(
        graph.nodes["validate"].attrs,
        &Map.put(&1, "context_keys", "workspace_id")
      )

    assert {:error, {:semantic_preflight_failed, key_errors}} =
             preflight(missing_keys, profile["semantic_policy"], review_profile: "binding")

    assert Enum.any?(key_errors, &(&1["code"] == "validation_parameter_violation"))

    rewired =
      %{
        graph
        | edges:
            Enum.map(graph.edges, fn edge ->
              if edge.from == "route_cross_app_window" and edge.to == "hoist_cross_app_progress" do
                %{edge | to: "close_worker"}
              else
                edge
              end
            end),
          adjacency: %{},
          reverse_adjacency: %{}
      }

    assert {:error, {:semantic_preflight_failed, loop_errors}} =
             preflight(rewired, profile["semantic_policy"], review_profile: "binding")

    assert Enum.any?(loop_errors, &(&1["code"] == "cross_app_topology_mismatch"))

    default_plan = plan!()
    assert {:ok, default_compilation} = compile(default_plan, ctx)
    default_graph = compiled_graph!(default_compilation.dot_source)
    refute Map.has_key?(default_graph.nodes, "route_cross_app_window")
    refute Map.has_key?(default_graph.nodes, "hoist_cross_app_progress")
  end

  test "cross_app loop pins fail closed on tampered functional attributes", ctx do
    plan = plan!(%{"validation_profile" => "cross_app"})
    assert {:ok, compilation} = compile(plan, ctx)
    graph = compiled_graph!(compilation.dot_source)
    assert {:ok, profile} = Profiles.fetch_executable("cross_app")

    assert :ok = preflight(graph, profile["semantic_policy"], review_profile: "binding")

    mutations = [
      {"hoist_cross_app_progress", "source_key", "forged.progress"},
      {"hoist_cross_app_progress", "output_key", "forged_progress"},
      {"hoist_cross_app_progress_binding", "source_key", "forged.progress_binding"},
      {"hoist_cross_app_progress_binding", "output_key", "forged_progress_binding"},
      {"clear_cross_app_progress", "expression", "keep"},
      {"clear_cross_app_progress", "output_key", "forged_progress"},
      {"clear_cross_app_progress_binding", "expression", "keep"},
      {"clear_cross_app_progress_binding", "output_key", "forged_progress_binding"},
      {"route_cross_app_window", "type", "gate"},
      {"route_cross_app_window", "shape", "box"},
      {"route_cross_app_window", "fan_out", "true"},
      {"error_cross_app_window_invalid", "expression", "forged_error"},
      {"error_cross_app_window_invalid", "output_key", "forged_error"}
    ]

    for {node_id, attribute, value} <- mutations do
      mutated =
        update_in(graph.nodes[node_id].attrs, &Map.put(&1, attribute, value))

      assert {:error, {:semantic_preflight_failed, errors}} =
               preflight(mutated, profile["semantic_policy"], review_profile: "binding")

      assert Enum.any?(errors, fn err ->
               err["code"] == "cross_app_binding_mismatch" and err["node_id"] == node_id and
                 err["detail"]["attribute"] == attribute
             end),
             "expected cross_app_binding_mismatch for #{node_id}.#{attribute}"
    end
  end

  test "cross_app loop rejects noncompiler writers of continuation state", ctx do
    plan = plan!(%{"validation_profile" => "cross_app"})
    assert {:ok, compilation} = compile(plan, ctx)
    graph = compiled_graph!(compilation.dot_source)
    assert {:ok, profile} = Profiles.fetch_executable("cross_app")

    for context_key <- ~w(cross_app_progress cross_app_progress_binding) do
      forged_writer =
        update_in(
          graph.nodes["route_cross_app_window"].attrs,
          &Map.put(&1, "output_key", context_key)
        )

      assert {:error, {:semantic_preflight_failed, errors}} =
               preflight(forged_writer, profile["semantic_policy"], review_profile: "binding")

      assert Enum.any?(errors, fn error ->
               error["code"] == "review_convergence_writer_violation" and
                 error["detail"]["context_key"] == context_key
             end)
    end
  end

  test "contract_change binding and human_required graphs pass semantic preflight", ctx do
    assert {:ok, profile} = Profiles.fetch_executable("contract_change")

    for review_profile <- ~w[binding human_required] do
      plan = contract_change_v2_plan!(review_profile)
      assert {:ok, packet_json} = WorkPacket.canonical_bytes(plan.work_packet)
      assert {:ok, compilation} = compile(plan, ctx)
      graph = compiled_graph!(compilation.dot_source)

      assert :ok =
               preflight(graph, profile["semantic_policy"],
                 review_profile: review_profile,
                 checkpoint_policy: "design_required",
                 checkpoint_work_packet_json: packet_json,
                 design_checkpoint_timeout_ms: plan.budgets["inactivity_timeout_ms"]
               )

      refute has_edge?(
               parse!(compilation.dot_source),
               "route_after_commit",
               "route_publish",
               "context.submit_review=false"
             )
    end
  end

  test "direct preflight callers fail closed without the normalized plan rework threshold", ctx do
    assert {:ok, compilation} = compile(plan!(), ctx)
    graph = compiled_graph!(compilation.dot_source)
    assert {:ok, profile} = Profiles.fetch_executable("default")

    assert {:error, {:invalid_semantic_policy, :missing_rework_max_cycles}} =
             SemanticPreflight.validate(graph, profile["semantic_policy"],
               review_profile: "binding"
             )

    assert {:error, {:invalid_semantic_policy, {:invalid_rework_max_cycles, "2"}}} =
             SemanticPreflight.validate(graph, profile["semantic_policy"],
               review_profile: "binding",
               rework_max_cycles: "2"
             )

    assert {:error, {:invalid_semantic_policy, :missing_rework_stop_conditions}} =
             SemanticPreflight.validate(graph, profile["semantic_policy"],
               review_profile: "binding",
               rework_max_cycles: 2
             )

    assert {:error,
            {:invalid_semantic_policy, {:invalid_rework_stop_conditions, "validation_failed"}}} =
             SemanticPreflight.validate(graph, profile["semantic_policy"],
               review_profile: "binding",
               rework_max_cycles: 2,
               rework_stop_conditions: "validation_failed"
             )

    assert {:error,
            {:invalid_semantic_policy, {:invalid_rework_stop_conditions, ["run_arbitrary_dot"]}}} =
             SemanticPreflight.validate(graph, profile["semantic_policy"],
               review_profile: "binding",
               rework_max_cycles: 2,
               rework_stop_conditions: ["run_arbitrary_dot"]
             )

    assert {:error, {:invalid_semantic_policy, :missing_validation_timeout_ms}} =
             SemanticPreflight.validate(graph, profile["semantic_policy"],
               review_profile: "binding",
               rework_max_cycles: 2,
               rework_stop_conditions: []
             )
  end

  test "undeclared validation_failed terminal edge fails closed", ctx do
    assert {:ok, compilation} = compile(plan!(), ctx)
    graph = compiled_graph!(compilation.dot_source)
    assert {:ok, profile} = Profiles.fetch_executable("default")

    tampered =
      replace_edge_target(
        graph,
        "check_validation_passed",
        "check_validation_category_budget",
        "outcome=fail",
        "status_validation_failed"
      )

    assert {:error, {:semantic_preflight_failed, errors}} =
             preflight(tampered, profile["semantic_policy"], review_profile: "binding")

    assert Enum.any?(errors, fn error ->
             error["code"] == "validation_stop_topology_mismatch" and
               error["node_id"] == "check_validation_passed"
           end)
  end

  test "validate and operator-rework stop mismatches are not result-gate diagnostics", ctx do
    assert {:ok, compilation} = compile(plan!(), ctx)
    graph = compiled_graph!(compilation.dot_source)
    assert {:ok, profile} = Profiles.fetch_executable("default")

    validate_tamper =
      replace_edge_target(
        graph,
        "validate",
        "status_validation_failed",
        "outcome=fail",
        "check_validation_category_budget"
      )

    assert {:error, {:semantic_preflight_failed, validate_errors}} =
             preflight(validate_tamper, profile["semantic_policy"], review_profile: "binding")

    assert Enum.any?(validate_errors, fn error ->
             error["code"] == "validation_stop_topology_mismatch" and
               error["node_id"] == "validate"
           end)

    refute Enum.any?(validate_errors, fn error ->
             error["code"] == "validation_result_gate_topology_mismatch" and
               error["node_id"] == "validate"
           end)

    hoist_tamper =
      replace_edge_target(
        graph,
        "hoist_validation_approval_note",
        "check_validation_category_budget",
        nil,
        "status_validation_failed"
      )

    assert {:error, {:semantic_preflight_failed, hoist_errors}} =
             preflight(hoist_tamper, profile["semantic_policy"], review_profile: "binding")

    assert Enum.any?(hoist_errors, fn error ->
             error["code"] == "validation_stop_topology_mismatch" and
               error["node_id"] == "hoist_validation_approval_note"
           end)

    refute Enum.any?(hoist_errors, fn error ->
             error["code"] == "validation_result_gate_topology_mismatch" and
               error["node_id"] == "hoist_validation_approval_note"
           end)
  end

  test "declared validation_failed graph that still enters rework fails closed", ctx do
    plan = plan!(%{"rework" => %{"stop_conditions" => ["validation_failed"]}})
    assert {:ok, compilation} = compile(plan, ctx)
    graph = compiled_graph!(compilation.dot_source)
    assert {:ok, profile} = Profiles.fetch_executable("default")

    assert :ok =
             preflight(graph, profile["semantic_policy"],
               review_profile: "binding",
               rework_stop_conditions: ["validation_failed"]
             )

    tampered =
      replace_edge_target(
        graph,
        "check_validation_passed",
        "status_validation_failed",
        "outcome=fail",
        "check_validation_category_budget"
      )

    assert {:error, {:semantic_preflight_failed, errors}} =
             preflight(tampered, profile["semantic_policy"],
               review_profile: "binding",
               rework_stop_conditions: ["validation_failed"]
             )

    assert Enum.any?(errors, fn error ->
             error["code"] == "validation_stop_topology_mismatch" and
               error["node_id"] == "check_validation_passed"
           end)
  end

  test "security_regression stop topology distinguishes success and fail targets", ctx do
    assert {:ok, profile} = Profiles.fetch_executable("security_regression")

    undeclared_plan = security_plan!()
    assert {:ok, undeclared_compilation} = compile(undeclared_plan, ctx)
    undeclared_graph = compiled_graph!(undeclared_compilation.dot_source)

    assert :ok =
             preflight(undeclared_graph, profile["semantic_policy"], review_profile: "binding")

    undeclared_tamper =
      replace_edge_target(
        undeclared_graph,
        "check_validation_passed",
        "remember_validation_reviewed_commit",
        "outcome=fail",
        "status_validation_failed"
      )

    assert {:error, {:semantic_preflight_failed, undeclared_errors}} =
             preflight(undeclared_tamper, profile["semantic_policy"], review_profile: "binding")

    assert Enum.any?(undeclared_errors, fn error ->
             error["code"] in [
               "validation_stop_topology_mismatch",
               "security_topology_mismatch"
             ] and error["node_id"] == "check_validation_passed"
           end)

    success_tamper =
      replace_edge_target(
        undeclared_graph,
        "check_validation_passed",
        "post_validation_expected_commit",
        "outcome=success",
        "prep_commit_path"
      )

    assert {:error, {:semantic_preflight_failed, success_errors}} =
             preflight(success_tamper, profile["semantic_policy"], review_profile: "binding")

    assert Enum.any?(success_errors, fn error ->
             error["code"] in [
               "validation_stop_topology_mismatch",
               "security_topology_mismatch"
             ] and error["node_id"] == "check_validation_passed"
           end)

    declared_plan =
      security_plan!(%{"rework" => %{"stop_conditions" => ["validation_failed"]}})

    assert {:ok, declared_compilation} = compile(declared_plan, ctx)
    declared_graph = compiled_graph!(declared_compilation.dot_source)

    assert :ok =
             preflight(declared_graph, profile["semantic_policy"],
               review_profile: "binding",
               rework_stop_conditions: ["validation_failed"]
             )

    declared_tamper =
      replace_edge_target(
        declared_graph,
        "check_validation_passed",
        "status_validation_failed",
        "outcome=fail",
        "remember_validation_reviewed_commit"
      )

    assert {:error, {:semantic_preflight_failed, declared_errors}} =
             preflight(declared_tamper, profile["semantic_policy"],
               review_profile: "binding",
               rework_stop_conditions: ["validation_failed"]
             )

    assert Enum.any?(declared_errors, fn error ->
             error["code"] in [
               "validation_stop_topology_mismatch",
               "security_topology_mismatch"
             ] and error["node_id"] == "check_validation_passed"
           end)

    default_plan = plan!()
    assert {:ok, default_compilation} = compile(default_plan, ctx)
    default_graph = compiled_graph!(default_compilation.dot_source)
    assert {:ok, default_profile} = Profiles.fetch_executable("default")

    ordinary_success_tamper =
      replace_edge_target(
        default_graph,
        "check_validation_passed",
        "prep_commit_path",
        "outcome=success",
        "check_validation_category_budget"
      )

    assert {:error, {:semantic_preflight_failed, ordinary_errors}} =
             preflight(ordinary_success_tamper, default_profile["semantic_policy"],
               review_profile: "binding"
             )

    assert Enum.any?(ordinary_errors, fn error ->
             error["code"] == "validation_stop_topology_mismatch" and
               error["node_id"] == "check_validation_passed"
           end)
  end

  test "cross_app capacity continuation is not a validation_failed stop or rework", ctx do
    plan =
      plan!(%{
        "validation_profile" => "cross_app",
        "rework" => %{"stop_conditions" => ["validation_failed"]}
      })

    assert {:ok, compilation} = compile(plan, ctx)
    graph = compiled_graph!(compilation.dot_source)
    assert {:ok, profile} = Profiles.fetch_executable("cross_app")

    assert :ok =
             preflight(graph, profile["semantic_policy"],
               review_profile: "binding",
               rework_stop_conditions: ["validation_failed"]
             )

    capacity =
      "context.validation.interaction_outcome=\"\"&&context.validation.disposition_type=capacity_handoff&&context.validation.progress_status=in_progress"

    tampered =
      replace_edge_target(
        graph,
        "route_validation_interaction",
        "route_cross_app_window",
        capacity,
        "status_validation_failed"
      )

    assert {:error, {:semantic_preflight_failed, errors}} =
             preflight(tampered, profile["semantic_policy"],
               review_profile: "binding",
               rework_stop_conditions: ["validation_failed"]
             )

    assert Enum.any?(errors, &(&1["code"] == "cross_app_topology_mismatch"))
  end

  test "design-required graph passes exact checkpoint preflight", ctx do
    plan = v2_plan!()
    assert {:ok, packet_json} = WorkPacket.canonical_bytes(plan.work_packet)
    assert {:ok, compilation} = compile(plan, ctx)
    graph = compiled_graph!(compilation.dot_source)
    assert {:ok, profile} = Profiles.fetch_executable("default")

    refute Map.has_key?(
             graph.nodes["open_recovery_worker"].attrs,
             "param.fallback_to_fresh_on_resume_unavailable"
           )

    assert graph.nodes["open_design_checkpoint"].attrs["context_keys"] =~
             "session.run_deadline_unix_ms"

    assert graph.nodes["open_design_checkpoint"].attrs["context_keys"] =~ "design_artifact"
    refute graph.nodes["open_design_checkpoint"].attrs["context_keys"] =~ ",design,"
    refute graph.nodes["open_design_checkpoint"].attrs["context_keys"] =~ "design_attempt,design,"

    assert graph.nodes["open_design_checkpoint"].attrs["param.timeout"] ==
             HostReview.coding_design_checkpoint_max_timeout_ms()

    assert graph.nodes["open_design_checkpoint"].attrs["timeout_budget.cap_key"] ==
             "coding_budget.interaction_wait_ms"

    assert graph.nodes["await_design_checkpoint"].attrs["context_keys"] =~
             "design_checkpoint_open.operation_id,design_checkpoint_open.owner_deadline_unix_ms," <>
               "design_checkpoint_open.evidence"

    assert graph.nodes["capture_design_artifact"].attrs["action"] ==
             "coding_design_artifact_capture"

    assert graph.nodes["load_design_artifact"].attrs["action"] == "coding_design_artifact_load"

    assert :ok =
             preflight(graph, profile["semantic_policy"],
               review_profile: "binding",
               checkpoint_policy: "design_required",
               checkpoint_work_packet_json: packet_json,
               design_checkpoint_timeout_ms: plan.budgets["inactivity_timeout_ms"]
             )
  end

  test "security regression: design review context stays frozen through council review", ctx do
    plan = v2_plan!(%{"design_gate" => "council"})
    assert {:ok, packet_json} = WorkPacket.canonical_bytes(plan.work_packet)
    assert {:ok, compilation} = compile(plan, ctx)
    graph = compiled_graph!(compilation.dot_source)
    review_context_json = frozen_design_review_context_json(graph)
    assert {:ok, profile} = Profiles.fetch_executable("default")

    mutations = [
      update_in(
        graph.nodes["freeze_coding_plan_design_review_context_json"].attrs,
        &Map.put(&1, "expression", "{}")
      ),
      update_in(graph.nodes["council_review_design"].attrs, fn attrs ->
        Map.update!(attrs, "context_keys", fn keys ->
          String.replace(keys, "plan_review_context_json,", "", global: false)
        end)
      end)
    ]

    for mutated <- mutations do
      assert {:error, {:semantic_preflight_failed, errors}} =
               preflight(mutated, profile["semantic_policy"],
                 review_profile: "binding",
                 checkpoint_policy: "design_required",
                 design_gate: "council",
                 checkpoint_work_packet_json: packet_json,
                 checkpoint_design_review_context_json: review_context_json,
                 design_checkpoint_timeout_ms: plan.budgets["inactivity_timeout_ms"]
               )

      assert Enum.any?(errors, &(&1["code"] == "design_checkpoint_binding_mismatch"))
    end
  end

  test "security regression: v2 direct worker prompts retain the frozen work packet", ctx do
    plan = v2_plan!("direct")
    assert {:ok, packet_json} = WorkPacket.canonical_bytes(plan.work_packet)
    assert {:ok, compilation} = compile(plan, ctx)
    graph = compiled_graph!(compilation.dot_source)
    assert {:ok, profile} = Profiles.fetch_executable("default")

    for node_id <- ~w[
          build_implement_prompt
          build_validation_rework_prompt
          build_review_rework_prompt
          build_operator_rework_prompt
        ] do
      expression = graph.nodes[node_id].attrs["expression"]
      assert expression =~ "{ctx.coding_plan_work_packet_json}"

      mutated =
        update_in(
          graph.nodes[node_id].attrs,
          &Map.update!(
            &1,
            "expression",
            fn value ->
              String.replace(
                value,
                "{ctx.coding_plan_work_packet_json}",
                "[packet removed]",
                global: false
              )
            end
          )
        )

      assert {:error, {:semantic_preflight_failed, errors}} =
               preflight(mutated, profile["semantic_policy"],
                 review_profile: "binding",
                 checkpoint_policy: "direct",
                 checkpoint_work_packet_json: packet_json,
                 design_checkpoint_timeout_ms: plan.budgets["inactivity_timeout_ms"]
               )

      assert Enum.any?(errors, fn error ->
               error["code"] == "design_checkpoint_prompt_violation" and
                 error["node_id"] == node_id
             end)
    end
  end

  test "security regression: v2 validation rework prompts reject omitted approval context placeholders",
       ctx do
    for {checkpoint_policy, fragments} <- [
          {"direct", ["{ctx.approval_note}", "{ctx.approval_request_id}"]},
          {"design_required", ["{ctx.approval_note}", "{ctx.approval_request_id}"]}
        ] do
      plan = v2_plan!(checkpoint_policy)
      assert {:ok, packet_json} = WorkPacket.canonical_bytes(plan.work_packet)
      assert {:ok, compilation} = compile(plan, ctx)
      graph = compiled_graph!(compilation.dot_source)
      assert {:ok, profile} = Profiles.fetch_executable("default")

      expression = graph.nodes["build_validation_rework_prompt"].attrs["expression"]

      for fragment <- fragments do
        assert expression =~ fragment

        mutated =
          update_in(
            graph.nodes["build_validation_rework_prompt"].attrs,
            &Map.update!(
              &1,
              "expression",
              fn value ->
                String.replace(value, fragment, "[approval context removed]", global: false)
              end
            )
          )

        assert {:error, {:semantic_preflight_failed, errors}} =
                 preflight(mutated, profile["semantic_policy"],
                   review_profile: "binding",
                   checkpoint_policy: checkpoint_policy,
                   checkpoint_work_packet_json: packet_json,
                   design_checkpoint_timeout_ms: plan.budgets["inactivity_timeout_ms"]
                 )

        assert Enum.any?(errors, fn error ->
                 error["code"] == "design_checkpoint_prompt_violation" and
                   error["node_id"] == "build_validation_rework_prompt" and
                   fragment in error["detail"]["required_fragments"]
               end),
               "expected omission of #{fragment} to fail for #{checkpoint_policy}, got: #{inspect(errors)}"
      end
    end
  end

  test "reviewed profile independently rejects repair prompt executable attr drift", ctx do
    plan = v2_plan!()
    assert {:ok, packet_json} = WorkPacket.canonical_bytes(plan.work_packet)
    assert {:ok, compilation} = compile(plan, ctx)
    graph = compiled_graph!(compilation.dot_source)
    assert {:ok, profile} = Profiles.fetch_executable("default")

    mutated =
      update_in(
        graph.nodes["build_design_envelope_repair_prompt"].attrs,
        &Map.put(&1, "transform", "identity")
      )

    assert {:error, {:semantic_preflight_failed, errors}} =
             preflight(mutated, profile["semantic_policy"],
               review_profile: "binding",
               checkpoint_policy: "design_required",
               checkpoint_work_packet_json: packet_json,
               design_checkpoint_timeout_ms: plan.budgets["inactivity_timeout_ms"]
             )

    assert Enum.any?(errors, fn error ->
             error["code"] == "review_convergence_node_attr_subset_mismatch" and
               error["node_id"] == "build_design_envelope_repair_prompt" and
               error["detail"]["actual"]["transform"] == "identity" and
               error["detail"]["expected"]["transform"] == "template"
           end)
  end

  test "security regression: design error terminals cannot redirect during compilation", ctx do
    for {node_id, redirected_target} <- [
          {"error_design_modified_workspace", "parse_design_response"},
          {"error_design_response_invalid", "build_design_envelope_repair_prompt"}
        ] do
      original = "#{node_id} -> status_pipeline_error_then_close"
      redirect = "#{node_id} -> #{redirected_target}"
      mutated = String.replace(ctx.template_source, original, redirect, global: false)
      refute mutated == ctx.template_source

      assert {:error, {:semantic_preflight_failed, errors}} =
               compile(v2_plan!(), ctx, mutated)

      for code <- [
            "design_checkpoint_topology_mismatch",
            "review_convergence_topology_mismatch"
          ] do
        assert Enum.any?(errors, fn error ->
                 error["code"] == code and error["node_id"] == node_id
               end),
               "expected #{code} for #{node_id}, got: #{inspect(errors)}"
      end
    end
  end

  test "security regression: design checkpoint tampering and implementation bypass fail closed",
       ctx do
    plan = v2_plan!()
    assert {:ok, packet_json} = WorkPacket.canonical_bytes(plan.work_packet)
    assert {:ok, compilation} = compile(plan, ctx)
    graph = compiled_graph!(compilation.dot_source)
    assert {:ok, profile} = Profiles.fetch_executable("default")

    immutable_mutations =
      for key <- ~w[
            coding_plan_checkpoint_policy
            coding_plan_fingerprint
            coding_plan_version
            coding_plan_work_packet
            coding_plan_work_packet_digest
            session.run_deadline_unix_ms
            coding_budget.interaction_wait_ms
            task
          ] do
        update_in(
          graph.nodes["parse_design_response"].attrs,
          &Map.put(&1, "output_key", key)
        )
      end

    checkpoint_mutations = [
      update_in(
        graph.nodes["open_design_checkpoint"].attrs,
        &Map.update!(&1, "context_keys", fn keys ->
          String.replace(keys, ",session.run_deadline_unix_ms", "")
        end)
      ),
      update_in(
        graph.nodes["open_design_checkpoint"].attrs,
        &Map.put(&1, "param.timeout", plan.budgets["inactivity_timeout_ms"] - 1)
      ),
      update_in(
        graph.nodes["open_design_checkpoint"].attrs,
        &Map.delete(&1, "param.timeout")
      ),
      update_in(
        graph.nodes["open_design_checkpoint"].attrs,
        &Map.put(&1, "param.timeout", 5_400_000)
      ),
      update_in(
        graph.nodes["open_design_checkpoint"].attrs,
        &Map.put(&1, "param.timeout", "3600000")
      ),
      update_in(
        graph.nodes["open_design_checkpoint"].attrs,
        &Map.put(&1, "timeout_budget.cap_key", "coding_budget.approval_ms")
      ),
      update_in(
        graph.nodes["await_design_checkpoint"].attrs,
        &Map.update!(&1, "context_keys", fn keys ->
          String.replace(keys, "design_checkpoint_open.evidence,", "")
        end)
      ),
      update_in(
        graph.nodes["open_recovery_worker"].attrs,
        &Map.put(&1, "param.fallback_to_fresh_on_resume_unavailable", true)
      ),
      update_in(
        graph.nodes["open_recovery_worker"].attrs,
        &Map.put(&1, "param.fallback_to_fresh_on_resume_unavailable", false)
      )
    ]

    prompt_mutations =
      for {node_id, fragment} <- [
            {"build_design_envelope_repair_prompt", "exactly one string field"},
            {"build_validation_rework_prompt", "{ctx.coding_plan_work_packet_json}"},
            {"build_validation_rework_prompt", "{ctx.approval_note}"},
            {"build_validation_rework_prompt", "{ctx.approval_request_id}"},
            {"build_review_rework_prompt", "{ctx.accepted_design_request_id}"},
            {"build_operator_rework_prompt", "{ctx.accepted_design_evidence_json}"}
          ] do
        update_in(graph.nodes[node_id].attrs, fn attrs ->
          Map.update!(attrs, "expression", &String.replace(&1, fragment, "[removed]"))
        end)
      end

    repair_binding_mutations =
      for {attribute, replacement} <- [
            {"type", "compute"},
            {"transform", "identity"},
            {"source_key", "design_response"},
            {"output_key", "design_repair_prompt"}
          ] do
        update_in(
          graph.nodes["build_design_envelope_repair_prompt"].attrs,
          &Map.put(&1, attribute, replacement)
        )
      end

    mutations =
      [
        update_in(
          graph.nodes["open_design_checkpoint"].attrs,
          &Map.put(&1, "action", "coding_design_checkpoint_await")
        ),
        update_in(
          graph.nodes["open_design_checkpoint"].attrs,
          &Map.put(&1, "param.task", plan.task)
        ),
        add_edge(graph, "extract_design", "build_implement_prompt", "outcome=success"),
        replace_edge_target(
          graph,
          "check_design_workspace_unchanged",
          "error_design_modified_workspace",
          nil,
          "parse_design_response"
        ),
        replace_edge_target(
          graph,
          "open_design_checkpoint",
          "hoist_design_checkpoint_request_id",
          "outcome=success",
          "await_design_checkpoint"
        ),
        replace_edge_condition(
          graph,
          "check_design_envelope_retry_budget",
          "error_design_response_invalid",
          "context.design_envelope_retry_count>=1",
          "context.design_envelope_retry_count>=2"
        ),
        replace_edge_target(
          graph,
          "inc_design_attempt",
          "reset_design_envelope_retry_count",
          nil,
          "mark_design_rework_kind"
        ),
        update_in(graph.nodes["build_design_prompt"].attrs, fn attrs ->
          Map.update!(attrs, "expression", &String.replace(&1, "MUST NOT edit", "MAY edit"))
        end)
      ] ++
        checkpoint_mutations ++
        prompt_mutations ++ repair_binding_mutations ++ immutable_mutations

    for mutated <- mutations do
      assert {:error, {:semantic_preflight_failed, errors}} =
               preflight(mutated, profile["semantic_policy"],
                 review_profile: "binding",
                 checkpoint_policy: "design_required",
                 checkpoint_work_packet_json: packet_json,
                 design_checkpoint_timeout_ms: plan.budgets["inactivity_timeout_ms"]
               )

      assert Enum.any?(errors, fn error ->
               error["code"] in [
                 "action_placement_mismatch",
                 "design_checkpoint_binding_mismatch",
                 "design_checkpoint_prompt_violation",
                 "design_checkpoint_topology_mismatch",
                 "design_checkpoint_writer_violation",
                 "immutable_context_writer_violation",
                 "terminal_timeout_budget_binding_mismatch",
                 "worker_recovery_start_binding_mismatch"
               ]
             end)
    end
  end

  test "security regression: only Open may write the durable design receipt prefix", ctx do
    plan = v2_plan!()
    assert {:ok, packet_json} = WorkPacket.canonical_bytes(plan.work_packet)
    assert {:ok, compilation} = compile(plan, ctx)
    graph = compiled_graph!(compilation.dot_source)
    assert {:ok, profile} = Profiles.fetch_executable("default")

    mutated =
      update_in(
        graph.nodes["parse_design_response"].attrs,
        &Map.put(&1, "output_prefix", "design_checkpoint_open")
      )

    assert {:error, {:semantic_preflight_failed, errors}} =
             preflight(mutated, profile["semantic_policy"],
               review_profile: "binding",
               checkpoint_policy: "design_required",
               checkpoint_work_packet_json: packet_json,
               design_checkpoint_timeout_ms: plan.budgets["inactivity_timeout_ms"]
             )

    assert Enum.any?(errors, fn error ->
             error["code"] == "design_checkpoint_writer_violation" and
               error["detail"] == %{
                 "attribute" => "output_prefix",
                 "context_key" => "design_checkpoint_open",
                 "expected_nodes" => ["open_design_checkpoint"],
                 "actual_nodes" => ["open_design_checkpoint", "parse_design_response"]
               }
           end)
  end

  test "validation observation bindings and protected writers fail closed", ctx do
    assert {:ok, compilation} = compile(plan!(), ctx)
    graph = compiled_graph!(compilation.dot_source)
    assert {:ok, profile} = Profiles.fetch_executable("default")

    mutations = [
      update_in(
        graph.nodes["capture_validation_workspace"].attrs,
        &Map.put(&1, "param.include_committable_tree", false)
      ),
      update_in(
        graph.nodes["hoist_validation_candidate_tree_oid"].attrs,
        &Map.put(&1, "source_key", "inspect.committable_tree_oid")
      ),
      update_in(
        graph.nodes["hoist_validation_observed_at"].attrs,
        &Map.put(&1, "source_key", "inspect.committable_tree_observed_at")
      ),
      update_in(
        graph.nodes["prep_review_intent"].attrs,
        &Map.put(&1, "output_key", "validation_candidate_tree_oid")
      ),
      update_in(
        graph.nodes["prep_review_intent"].attrs,
        &Map.put(&1, "output_key", "validation_observed_at")
      )
    ]

    for mutated <- mutations do
      assert {:error, {:semantic_preflight_failed, errors}} =
               preflight(mutated, profile["semantic_policy"], review_profile: "binding")

      assert Enum.any?(errors, fn error ->
               error["code"] in [
                 "review_convergence_node_mismatch",
                 "review_convergence_writer_violation"
               ]
             end)
    end
  end

  test "descriptor routes must hoist materialize.observed_at before validate", ctx do
    {:ok, catalog} =
      ActionCatalog.snapshot(
        modules:
          CodingPlanTestActionCatalog.modules() ++
            [
              Arbor.Actions.Coding.CandidateMaterialization.Materialize,
              Arbor.Actions.Coding.Workspace.EnsureActive
            ]
      )

    descriptor = %{
      "source_commit_oid" => String.duplicate("a", 40),
      "expected_tree_oid" => String.duplicate("b", 40),
      "entries" => [
        %{"path" => "lib/a.ex", "blob_oid" => String.duplicate("c", 40), "mode" => 100_644}
      ]
    }

    packet =
      Map.merge(
        %{
          "version" => 1,
          "success_criteria" => ["focused tests pass"],
          "non_goals" => ["execution authority"],
          "constraints" => ["touch only owned files"],
          "architecture_refs" => ["apps/arbor_orchestrator/lib/arbor/orchestrator/coding_plan"],
          "required_evidence" => ["focused test output"],
          "checkpoint_policy" => "design_required",
          "design_gate" => "council_then_operator"
        },
        %{}
      )

    {:ok, packet_digest} = WorkPacket.digest(packet)

    plan =
      plan!(%{
        "version" => 2,
        "work_packet" => packet,
        "work_packet_digest" => packet_digest,
        "validation_profile" => "cross_app",
        "candidate_materialization" => descriptor
      })

    {:ok, digest} = CandidateMaterialization.digest(plan.candidate_materialization)

    assert {:ok, compilation} =
             Compiler.compile(plan,
               template_source: ctx.template_source,
               action_catalog: catalog
             )

    graph = compiled_graph!(compilation.dot_source)
    assert {:ok, profile} = Profiles.fetch_executable("cross_app")
    {:ok, packet_json} = WorkPacket.canonical_bytes(plan.work_packet)

    {:ok, validation_params} =
      Jason.decode(graph.nodes["validate"].attrs["param.pinned_params_json"])

    policy = Profiles.semantic_policy(profile, true)

    preflight_opts = [
      review_profile: "binding",
      checkpoint_policy: "design_required",
      design_gate: "council_then_operator",
      checkpoint_work_packet_json: packet_json,
      candidate_materialization: true,
      candidate_materialization_digest: digest,
      graph_phase: :executable,
      worker_use_pool: plan.worker["use_pool"],
      worker_resume_session_id: plan.worker["resume_session_id"],
      worker_permission_mode: plan.worker["permission_mode"],
      worker_model: plan.worker["model"],
      rework_max_cycles: plan.rework["max_cycles"],
      rework_stop_conditions: plan.rework["stop_conditions"],
      validation_timeout_ms: validation_params["timeout"],
      validation_test_stage_timeout_ms: validation_params["test_stage_timeout"],
      validation_stage_timeout_ms: validation_params["stage_timeout"]
    ]

    assert graph.nodes["hoist_descriptor_observed_at"].attrs == %{
             "type" => "transform",
             "transform" => "identity",
             "source_key" => "materialize.observed_at",
             "output_key" => "validation_observed_at"
           }

    assert graph.nodes["hoist_committed_resource_id"].attrs == %{
             "type" => "transform",
             "transform" => "identity",
             "source_key" => "change.resource_id",
             "output_key" => "validation_resource_id"
           }

    assert :ok = preflight(graph, policy, preflight_opts)

    mutated =
      update_in(
        graph.nodes["hoist_descriptor_observed_at"].attrs,
        &Map.put(&1, "source_key", "validation_workspace.committable_tree_observed_at")
      )

    assert {:error, {:semantic_preflight_failed, errors}} =
             preflight(mutated, policy, preflight_opts)

    assert Enum.any?(errors, fn error ->
             error["code"] == "descriptor_binding_mismatch" and
               error["node_id"] == "hoist_descriptor_observed_at"
           end)

    bypassed = %{
      graph
      | adjacency: %{},
        reverse_adjacency: %{},
        edges:
          Enum.map(graph.edges, fn edge ->
            if edge.from == "hoist_cross_app_progress_binding" and
                 edge.to == "hoist_materialize_window" do
              %{edge | to: "validate"}
            else
              edge
            end
          end)
    }

    assert {:error, {:semantic_preflight_failed, topology_errors}} =
             preflight(bypassed, policy, preflight_opts)

    assert Enum.any?(topology_errors, &(&1["code"] == "cross_app_topology_mismatch"))

    missing_committed = %{
      graph
      | nodes: Map.delete(graph.nodes, "hoist_committed_resource_id"),
        adjacency: %{},
        reverse_adjacency: %{},
        edges:
          Enum.flat_map(graph.edges, fn edge ->
            cond do
              edge.from == "load_committed_change" and
                edge.to == "hoist_committed_resource_id" and
                  Map.get(edge.attrs, "condition") == "outcome=success" ->
                [%{edge | to: "hoist_change_commit"}]

              edge.from == "hoist_committed_resource_id" or
                  edge.to == "hoist_committed_resource_id" ->
                []

              true ->
                [edge]
            end
          end)
    }

    assert {:error, {:semantic_preflight_failed, missing_errors}} =
             preflight(missing_committed, policy, preflight_opts)

    assert Enum.any?(missing_errors, fn error ->
             error["code"] == "missing_descriptor_route_node" and
               error["node_id"] == "hoist_committed_resource_id"
           end)

    wrong_binding =
      update_in(
        graph.nodes["hoist_committed_resource_id"].attrs,
        &(&1
          |> Map.put("source_key", "validation.resource_id")
          |> Map.put("output_key", "commit_hash"))
      )

    assert {:error, {:semantic_preflight_failed, binding_errors}} =
             preflight(wrong_binding, policy, preflight_opts)

    assert Enum.any?(binding_errors, fn error ->
             error["code"] == "descriptor_binding_mismatch" and
               error["node_id"] == "hoist_committed_resource_id"
           end)

    bypassed_committed = %{
      graph
      | adjacency: %{},
        reverse_adjacency: %{},
        edges:
          Enum.map(graph.edges, fn edge ->
            if edge.from == "load_committed_change" and
                 edge.to == "hoist_committed_resource_id" and
                 Map.get(edge.attrs, "condition") == "outcome=success" do
              %{edge | to: "hoist_change_commit"}
            else
              edge
            end
          end)
    }

    assert {:error, {:semantic_preflight_failed, committed_bypass_errors}} =
             preflight(bypassed_committed, policy, preflight_opts)

    assert Enum.any?(committed_bypass_errors, fn error ->
             error["code"] == "descriptor_topology_mismatch" and
               error["node_id"] == "load_committed_change"
           end)

    wrong_outgoing = %{
      graph
      | adjacency: %{},
        reverse_adjacency: %{},
        edges:
          Enum.map(graph.edges, fn edge ->
            if edge.from == "hoist_committed_resource_id" and edge.to == "hoist_change_commit" do
              %{edge | to: "review_change"}
            else
              edge
            end
          end)
    }

    assert {:error, {:semantic_preflight_failed, outgoing_errors}} =
             preflight(wrong_outgoing, policy, preflight_opts)

    assert Enum.any?(outgoing_errors, fn error ->
             error["code"] == "descriptor_topology_mismatch" and
               error["node_id"] == "hoist_committed_resource_id"
           end)

    for target <- policy["publication_nodes"], Map.has_key?(graph.nodes, target) do
      early_bypass = add_edge(graph, "prep_expected_commit", target, nil)

      assert {:error, {:semantic_preflight_failed, dominance_errors}} =
               preflight(early_bypass, policy, preflight_opts)

      assert Enum.any?(dominance_errors, fn error ->
               error["code"] == "dominance_violation" and
                 error["node_id"] == target and
                 error["detail"]["kind"] == "descriptor_committed_resource" and
                 error["detail"]["required_dominator"] == "hoist_committed_resource_id"
             end)
    end
  end

  test "compiler and terminal evidence reject duplicate and cross-attribute writers", ctx do
    cases = [
      {plan!(), "default"},
      {security_plan!(), "security_regression"}
    ]

    mutations = [
      {"output_key", "coding_plan_validation_program"},
      {"output_prefix", "coding_plan_validation_program"},
      {"output_key", "validation"},
      {"output_prefix", "validation"},
      {"output_key", "validation_workspace"},
      {"output_prefix", "validation_workspace"},
      {"output_prefix", "validation_candidate_tree_oid"},
      {"output_prefix", "validation_observed_at"}
    ]

    for {plan, profile_id} <- cases do
      assert {:ok, compilation} = compile(plan, ctx)
      graph = compiled_graph!(compilation.dot_source)
      assert {:ok, profile} = Profiles.fetch_executable(profile_id)

      for {attribute, context_key} <- mutations do
        mutated =
          update_in(
            graph.nodes["classify_profile"].attrs,
            &Map.put(&1, attribute, context_key)
          )

        assert {:error, {:semantic_preflight_failed, errors}} =
                 preflight(mutated, profile["semantic_policy"], review_profile: "binding")

        assert Enum.any?(errors, fn error ->
                 error["code"] == "review_convergence_writer_violation" and
                   error["detail"]["attribute"] == attribute and
                   error["detail"]["context_key"] == context_key
               end),
               "expected #{attribute}=#{context_key} to fail, got: #{inspect(errors)}"
      end
    end
  end

  test "validation and review rework cannot bypass a fresh validation capture", ctx do
    cases = [
      {plan!(), "default"},
      {plan!(%{"validation_profile" => "cross_app"}), "cross_app"},
      {plan!(%{"validation_profile" => "contract_change"}), "contract_change"},
      {security_plan!(), "security_regression"}
    ]

    for {plan, profile_id} <- cases do
      assert {:ok, compilation} = compile(plan, ctx)
      graph = compiled_graph!(compilation.dot_source)
      assert {:ok, profile} = Profiles.fetch_executable(profile_id)

      for {source, kind} <- [
            {"build_operator_rework_prompt", "operator_rework"},
            {"build_review_rework_prompt", "review_rework"},
            {"build_validation_rework_prompt", "validation_rework"}
          ] do
        bypassed = add_edge(graph, source, "validate", "context.capture_bypass=true")

        assert {:error, {:semantic_preflight_failed, errors}} =
                 preflight(bypassed, profile["semantic_policy"], review_profile: "binding")

        assert Enum.any?(errors, fn error ->
                 error["code"] == "dominance_violation" and
                   error["node_id"] == "validate" and
                   error["detail"]["kind"] == "#{kind}.fresh_validation_observation" and
                   error["detail"]["required_dominator"] == "capture_validation_workspace"
               end),
               "expected #{profile_id} #{kind} capture failure, got: #{inspect(errors)}"
      end
    end
  end

  test "security regression: every total gate is bound to the plan max_cycles", ctx do
    for {plan, profile_name} <- [
          {plan!(%{"rework" => %{"max_cycles" => 1}}), "default"},
          {security_plan!(%{"rework" => %{"max_cycles" => 1}}), "security_regression"}
        ] do
      assert {:ok, compilation} = compile(plan, ctx)
      graph = compiled_graph!(compilation.dot_source)
      assert {:ok, profile} = Profiles.fetch_executable(profile_name)

      assert :ok =
               preflight(graph, profile["semantic_policy"],
                 review_profile: "binding",
                 rework_max_cycles: 1
               )

      assert {:error, {:semantic_preflight_failed, errors}} =
               preflight(graph, profile["semantic_policy"],
                 review_profile: "binding",
                 rework_max_cycles: 2
               )

      mismatched_nodes =
        errors
        |> Enum.filter(&(&1["code"] == "review_convergence_budget_topology_mismatch"))
        |> Enum.map(& &1["node_id"])
        |> Enum.sort()

      assert mismatched_nodes ==
               Enum.sort(~w[
                 check_operator_rework_total_budget
                 check_review_total_budget
                 check_validation_total_budget
               ])

      assert Enum.all?(errors, fn error ->
               error["code"] != "review_convergence_budget_topology_mismatch" or
                 error["detail"]["expected_max_cycles"] == 2
             end)
    end
  end

  test "security regression: mixed total-gate thresholds fail preflight", ctx do
    plan = plan!(%{"rework" => %{"max_cycles" => 1}})
    assert {:ok, compilation} = compile(plan, ctx)
    graph = compiled_graph!(compilation.dot_source)
    assert {:ok, profile} = Profiles.fetch_executable("default")

    mixed =
      graph
      |> replace_edge_condition(
        "check_review_total_budget",
        "legacy_status_review_requires_rework",
        "context.total_rework_count>=1",
        "context.total_rework_count>=2"
      )
      |> replace_edge_condition(
        "check_review_total_budget",
        "snapshot_review_prior_commit",
        "context.total_rework_count<1",
        "context.total_rework_count<2"
      )

    assert {:error, {:semantic_preflight_failed, errors}} =
             preflight(mixed, profile["semantic_policy"],
               review_profile: "binding",
               rework_max_cycles: 1
             )

    assert Enum.any?(errors, fn error ->
             error["code"] == "review_convergence_budget_topology_mismatch" and
               error["node_id"] == "check_review_total_budget" and
               error["detail"]["expected_max_cycles"] == 1
           end)
  end

  test "security regression: design checkpoints are checked on the dedicated design_rework_count",
       ctx do
    assert {:ok, compilation} = compile(plan!(%{"rework" => %{"max_cycles" => 1}}), ctx)
    graph = compiled_graph!(compilation.dot_source)
    assert {:ok, profile} = Profiles.fetch_executable("default")

    substituted =
      graph
      |> replace_edge_condition(
        "check_design_rework_total_budget",
        "mark_design_rework_exhausted_error",
        "context.design_rework_count>=1",
        "context.total_rework_count>=1"
      )
      |> replace_edge_condition(
        "check_design_rework_total_budget",
        "inc_design_rework_count",
        "context.design_rework_count<1",
        "context.total_rework_count<1"
      )

    assert {:error, {:semantic_preflight_failed, errors}} =
             preflight(substituted, profile["semantic_policy"], review_profile: "binding")

    assert Enum.any?(errors, fn error ->
             error["code"] == "design_checkpoint_topology_mismatch" and
               error["node_id"] == "check_design_rework_total_budget"
           end)
  end

  test "security regression: missing design counter initialization is rejected", ctx do
    assert {:ok, compilation} = compile(plan!(), ctx)
    graph = compiled_graph!(compilation.dot_source)
    assert {:ok, profile} = Profiles.fetch_executable("default")

    mutated = %{
      graph
      | nodes: Map.delete(graph.nodes, "init_design_rework_count"),
        edges:
          Enum.reject(graph.edges, fn edge ->
            edge.from == "init_design_rework_count" or edge.to == "init_design_rework_count"
          end),
        adjacency: %{},
        reverse_adjacency: %{}
    }

    assert {:error, {:semantic_preflight_failed, errors}} =
             preflight(mutated, profile["semantic_policy"], review_profile: "binding")

    assert Enum.any?(errors, fn error ->
             error["code"] == "review_convergence_missing_node" and
               error["node_id"] == "init_design_rework_count"
           end)
  end

  test "security regression: design rework increment dataflow must remain isolated", ctx do
    assert {:ok, compilation} = compile(plan!(), ctx)
    graph = compiled_graph!(compilation.dot_source)
    assert {:ok, profile} = Profiles.fetch_executable("default")

    for attr <- ["source_key", "output_key"] do
      malformed =
        Map.put(
          graph.nodes["inc_design_rework_count"].attrs,
          attr,
          "total_rework_count"
        )

      mutated =
        %{
          graph
          | nodes:
              Map.put(graph.nodes, "inc_design_rework_count", %{
                graph.nodes["inc_design_rework_count"]
                | attrs: malformed
              })
        }

      assert {:error, {:semantic_preflight_failed, errors}} =
               preflight(mutated, profile["semantic_policy"], review_profile: "binding")

      assert Enum.any?(errors, fn error ->
               error["code"] in [
                 "review_convergence_node_mismatch",
                 "review_convergence_node_attr_subset_mismatch"
               ] and error["node_id"] == "inc_design_rework_count"
             end)
    end
  end

  test "security regression: design checkpoint budget bypass cannot be reconstructed", ctx do
    assert {:ok, compilation} = compile(plan!(), ctx)
    graph = compiled_graph!(compilation.dot_source)
    assert {:ok, profile} = Profiles.fetch_executable("default")

    bypassed =
      replace_edge_target(
        graph,
        "check_design_rework_total_budget",
        "inc_design_rework_count",
        "context.design_rework_count<2",
        "inc_design_attempt"
      )

    assert {:error, {:semantic_preflight_failed, errors}} =
             preflight(bypassed, profile["semantic_policy"], review_profile: "binding")

    assert Enum.any?(errors, fn error ->
             error["code"] == "design_checkpoint_topology_mismatch" and
               error["node_id"] == "check_design_rework_total_budget"
           end)
  end

  test "security regression: review convergence and shared counter mutations fail closed", ctx do
    assert {:ok, compilation} = compile(plan!(), ctx)
    graph = compiled_graph!(compilation.dot_source)
    assert {:ok, profile} = Profiles.fetch_executable("default")

    mutations = [
      update_in(
        graph.nodes["load_committed_change"].attrs["context_keys"],
        &String.replace(&1, ",prior_commit", "")
      ),
      update_in(
        graph.nodes["review_change"].attrs["context_keys"],
        &String.replace(&1, ",finding_ledger", "")
      ),
      replace_edge_target(
        graph,
        "review_change",
        "hoist_review_finding_ledger",
        "outcome=success",
        "route_review"
      ),
      replace_edge_target(
        graph,
        "route_review_material",
        "prep_review_delta_diff",
        "context.review_cycle=2",
        "route_prepared_review"
      ),
      replace_edge_target(
        graph,
        "snapshot_review_prior_candidate_commit",
        "inc_review_cycle",
        nil,
        "inc_review_rework_count"
      ),
      replace_edge_target(
        graph,
        "inc_review_rework_count",
        "inc_review_total_rework_count",
        nil,
        "mark_review_rework_kind"
      ),
      replace_edge_target(
        graph,
        "inc_validation_rework_count",
        "inc_validation_total_rework_count",
        nil,
        "mark_validation_rework_kind"
      ),
      replace_edge_target(
        graph,
        "inc_operator_rework_count",
        "inc_operator_total_rework_count",
        nil,
        "mark_operator_rework_kind"
      ),
      update_in(
        graph.nodes["inc_review_total_rework_count"].attrs,
        &Map.put(&1, "transform", "identity")
      ),
      update_in(
        graph.nodes["inc_validation_rework_count"].attrs,
        &Map.put(&1, "output_key", "forged_validation_rework_count")
      ),
      update_in(
        graph.nodes["inc_operator_total_rework_count"].attrs,
        &Map.put(&1, "source_key", "operator_rework_count")
      ),
      replace_edge_target(
        graph,
        "build_review_rework_prompt",
        "capture_pre_turn_workspace",
        nil,
        "route_publish"
      ),
      replace_edge_target(
        graph,
        "build_validation_rework_prompt",
        "capture_pre_turn_workspace",
        nil,
        "commit_change"
      )
    ]

    for mutated <- mutations do
      assert {:error, {:semantic_preflight_failed, errors}} =
               preflight(mutated, profile["semantic_policy"], review_profile: "binding")

      assert Enum.any?(errors, fn error ->
               error["code"] in [
                 "review_convergence_node_mismatch",
                 "review_convergence_topology_mismatch",
                 "review_convergence_writer_violation"
               ]
             end)
    end
  end

  test "security regression: a second review_defaults writer cannot restore string cycle data",
       ctx do
    assert {:ok, compilation} = compile(plan!(), ctx)
    graph = compiled_graph!(compilation.dot_source)
    assert {:ok, profile} = Profiles.fetch_executable("default")

    mutated = inject_string_review_defaults_writer(graph)

    assert {:error, {:semantic_preflight_failed, errors}} =
             preflight(mutated, profile["semantic_policy"], review_profile: "binding")

    assert Enum.any?(errors, fn error ->
             error["code"] == "review_convergence_writer_violation" and
               error["detail"]["context_key"] == "review_defaults" and
               error["detail"]["actual_nodes"] == [
                 "init_review_defaults",
                 "restore_string_review_defaults"
               ]
           end)
  end

  test "security regression: overlay cannot bypass delta, cycle, or validation total counter",
       ctx do
    assert {:ok, compilation} = compile(security_plan!(), ctx)
    graph = compiled_graph!(compilation.dot_source)
    assert {:ok, profile} = Profiles.fetch_executable("security_regression")

    mutations = [
      replace_edge_target(
        graph,
        "route_prepared_review",
        "prep_review_validation_profile",
        nil,
        "review_change"
      ),
      replace_edge_target(
        graph,
        "snapshot_validation_prior_candidate_commit",
        "inc_validation_review_cycle",
        nil,
        "inc_validation_rework_count"
      ),
      replace_edge_target(
        graph,
        "inc_validation_rework_count",
        "inc_validation_total_rework_count",
        nil,
        "mark_validation_rework_kind"
      ),
      update_in(
        graph.nodes["inc_validation_total_rework_count"].attrs,
        &Map.put(&1, "output_key", "validation_rework_count")
      )
    ]

    for mutated <- mutations do
      assert {:error, {:semantic_preflight_failed, errors}} =
               preflight(mutated, profile["semantic_policy"], review_profile: "binding")

      assert Enum.any?(errors, fn error ->
               error["code"] in [
                 "review_convergence_node_mismatch",
                 "review_convergence_topology_mismatch",
                 "review_convergence_writer_violation",
                 "security_topology_mismatch"
               ]
             end)
    end
  end

  test "legacy review_profile=none keeps skip-review topology and passes without review dominance",
       ctx do
    plan = plan!(%{"review_profile" => "none"})
    assert {:ok, compilation} = compile(plan, ctx)
    graph = parse!(compilation.dot_source)

    assert has_edge?(
             graph,
             "route_after_commit",
             "route_publish",
             "context.submit_review=false"
           )

    assert compilation.initial_values["submit_review"] == "false"

    compiled = compiled_graph!(compilation.dot_source)
    assert {:ok, profile} = Profiles.fetch_executable("default")

    assert :ok =
             preflight(compiled, profile["semantic_policy"], review_profile: "none")

    # Under binding rules the same topology fails review dominance.
    assert {:error, {:semantic_preflight_failed, errors}} =
             preflight(compiled, profile["semantic_policy"], review_profile: "binding")

    assert Enum.any?(errors, fn err ->
             err["code"] == "dominance_violation" and err["detail"]["kind"] == "review"
           end)
  end

  test "security profile proves exact bindings and rejects review_profile none", ctx do
    plan = security_plan!()
    assert {:ok, compilation} = compile(plan, ctx)
    graph = compiled_graph!(compilation.dot_source)
    assert {:ok, profile} = Profiles.fetch_executable("security_regression")

    assert :ok =
             preflight(graph, profile["semantic_policy"], review_profile: "binding")

    assert {:error, {:semantic_preflight_failed, errors}} =
             preflight(graph, profile["semantic_policy"], review_profile: "none")

    assert Enum.any?(errors, &(&1["code"] == "security_review_profile_forbidden"))
  end

  test "security profile rejects action, context, source, and writer mutations", ctx do
    assert {:ok, compilation} = compile(security_plan!(), ctx)
    graph = compiled_graph!(compilation.dot_source)
    assert {:ok, profile} = Profiles.fetch_executable("security_regression")

    mutations = [
      update_in(graph.nodes["validate"].attrs, &Map.put(&1, "action", "mix_test")),
      update_in(
        graph.nodes["validate"].attrs,
        &Map.put(&1, "context_keys", "review_attestation_id,workspace_id")
      ),
      update_in(
        graph.nodes["validate"].attrs,
        &Map.put(&1, "param.test_paths", ["test/forged_test.exs"])
      ),
      update_in(graph.nodes["validate"].attrs, &Map.put(&1, "param.timeout", 599_999)),
      update_in(graph.nodes["validate"].attrs, &Map.delete(&1, "param.stage_timeout")),
      update_in(
        graph.nodes["hoist_review_attestation_id"].attrs,
        &Map.put(&1, "source_key", "forged.review_attestation_id")
      ),
      update_in(
        graph.nodes["capture_validation_workspace"].attrs,
        &Map.put(&1, "param.include_committable_tree", "false")
      ),
      update_in(
        graph.nodes["prep_review_intent"].attrs,
        &Map.put(&1, "output_key", "validation_observed_at")
      ),
      update_in(
        graph.nodes["prep_review_intent"].attrs,
        &Map.put(&1, "output_key", "review_attestation_id")
      ),
      update_in(
        graph.nodes["review_change"].attrs,
        &Map.put(
          &1,
          "context_keys",
          "diff,files,branch,base_ref,intent,agent_id,workspace_id,commit_hash"
        )
      )
    ]

    for mutated <- mutations do
      assert {:error, {:semantic_preflight_failed, errors}} =
               preflight(mutated, profile["semantic_policy"], review_profile: "binding")

      assert Enum.any?(errors, fn err ->
               err["code"] in [
                 "forbidden_action",
                 "review_convergence_node_mismatch",
                 "review_convergence_writer_violation",
                 "security_binding_mismatch",
                 "security_protected_writer_violation",
                 "security_validator_parameter_violation"
               ]
             end)
    end
  end

  test "security profile rejects every commit-review-validation dominator bypass", ctx do
    assert {:ok, compilation} = compile(security_plan!(), ctx)
    graph = compiled_graph!(compilation.dot_source)
    assert {:ok, profile} = Profiles.fetch_executable("security_regression")

    bypasses = [
      {"committed_candidate_join", "hoist_commit_hash", "route_after_commit"},
      {"committed_join", "route_security_after_commit", "load_committed_change"},
      {"committed_material", "route_after_commit", "review_change"},
      {"review", "load_committed_change", "route_review"},
      {"review_routing", "review_change", "hoist_review_attestation_id"},
      {"review_attestation", "route_review", "validate"},
      {"validation_observation", "hoist_review_attestation_id", "validate"},
      {"validation", "hoist_review_attestation_id", "check_validation_passed"},
      {"validation_result", "validate", "post_validation_committed_change"},
      {"post_validation_exact_head", "check_validation_passed", "route_validated_review"},
      {"review", "load_committed_change", "status_change_committed"},
      {"validation", "hoist_review_attestation_id", "status_change_committed"},
      {"post_validation_exact_head", "check_validation_passed", "status_change_committed"},
      {"post_validation_routing", "post_validation_committed_change", "status_change_committed"}
    ]

    for {kind, from, to} <- bypasses do
      bypassed = add_edge(graph, from, to, "context.bypass=true")

      assert {:error, {:semantic_preflight_failed, errors}} =
               preflight(bypassed, profile["semantic_policy"], review_profile: "binding")

      assert Enum.any?(errors, fn err ->
               err["code"] == "dominance_violation" and err["detail"]["kind"] == kind
             end),
             "expected #{kind} dominance failure for #{from} -> #{to}, got: #{inspect(errors)}"
    end
  end

  test "security profile proves both rework entries cross the fresh-commit comparison", ctx do
    assert {:ok, compilation} = compile(security_plan!(), ctx)
    graph = compiled_graph!(compilation.dot_source)
    assert {:ok, profile} = Profiles.fetch_executable("security_regression")

    for {entry, kind} <- [
          {"remember_validation_reviewed_commit", "validation_rework.fresh_commit_compare"},
          {"remember_review_reviewed_commit", "review_rework.fresh_commit_compare"}
        ] do
      bypassed = add_edge(graph, entry, "check_security_rework_fresh", "context.bypass=true")

      assert {:error, {:semantic_preflight_failed, errors}} =
               preflight(bypassed, profile["semantic_policy"], review_profile: "binding")

      assert Enum.any?(errors, fn err ->
               err["code"] == "dominance_violation" and err["detail"]["kind"] == kind
             end)
    end
  end

  test "security profile rejects rework-only validation and publication bypasses", ctx do
    assert {:ok, compilation} = compile(security_plan!(), ctx)
    graph = compiled_graph!(compilation.dot_source)
    assert {:ok, profile} = Profiles.fetch_executable("security_regression")

    bypasses = [
      {"build_validation_rework_prompt", "validate",
       "validation_rework.fresh_validation_observation"},
      {"build_review_rework_prompt", "validate", "review_rework.fresh_validation_observation"},
      {"build_review_rework_prompt", "status_change_committed",
       "review_rework.fresh_post_validation_routing_terminal"}
    ]

    for {from, to, kind} <- bypasses do
      bypassed = add_edge(graph, from, to, "context.rework_bypass=true")

      assert {:error, {:semantic_preflight_failed, errors}} =
               preflight(bypassed, profile["semantic_policy"], review_profile: "binding")

      assert Enum.any?(errors, fn err ->
               err["code"] == "dominance_violation" and err["detail"]["kind"] == kind
             end),
             "expected #{kind} dominance failure for #{from} -> #{to}, got: #{inspect(errors)}"
    end
  end

  test "security human handoff remains dominated by review routing; unattended still needs validation",
       ctx do
    plan = security_plan!(%{"review_profile" => "human_required"})
    assert {:ok, compilation} = compile(plan, ctx)
    graph = compiled_graph!(compilation.dot_source)
    assert {:ok, profile} = Profiles.fetch_executable("security_regression")

    assert :ok =
             preflight(graph, profile["semantic_policy"], review_profile: "human_required")

    # Human handoff may be unattested, so review must still dominate it.
    bypassed =
      add_edge(
        graph,
        "load_committed_change",
        "status_human_review_required",
        "context.bypass=true"
      )

    assert {:error, {:semantic_preflight_failed, errors}} =
             preflight(bypassed, profile["semantic_policy"], review_profile: "human_required")

    assert Enum.any?(errors, fn err ->
             err["code"] == "dominance_violation" and err["detail"]["kind"] == "review"
           end)
  end

  test "security regression: unknown publication terminal defaults to unattended dominance",
       ctx do
    assert {:ok, compilation} = compile(security_plan!(), ctx)
    graph = compiled_graph!(compilation.dot_source)
    assert {:ok, profile} = Profiles.fetch_executable("security_regression")

    policy =
      Map.update!(profile["semantic_policy"], "publication_nodes", fn nodes ->
        Enum.sort(["status_review_rejected" | nodes])
      end)

    assert {:error, {:semantic_preflight_failed, errors}} =
             preflight(graph, policy, review_profile: "binding")

    assert Enum.any?(errors, fn error ->
             error["code"] == "dominance_violation" and
               error["node_id"] == "status_review_rejected" and
               error["detail"]["kind"] in ["review_attestation", "validation"]
           end)
  end

  test "security profile requires present attestation on validator entries and absent human route",
       ctx do
    assert {:ok, compilation} = compile(security_plan!(), ctx)
    graph = compiled_graph!(compilation.dot_source)
    assert {:ok, profile} = Profiles.fetch_executable("security_regression")

    assert :ok =
             preflight(graph, profile["semantic_policy"], review_profile: "binding")

    present = ~s(context.review.review_attestation_id!="")
    absent = ~s(context.review.review_attestation_id="")

    assert edge_target(graph, "route_review", "context.review.tier_decision=human_review") ==
             "route_security_attested_human"

    assert edge_target(graph, "route_review", "context.review.tier_decision=auto_proceed") ==
             "route_security_attested_auto"

    assert edge_target(graph, "route_security_attested_human", present) ==
             "hoist_review_attestation_id"

    assert edge_target(graph, "route_security_attested_human", absent) ==
             "status_human_review_required"

    assert edge_target(graph, "route_security_attested_auto", present) ==
             "hoist_review_attestation_id"

    # Bypass the attestation presence gate: any human_review may hoist/validate.
    unguarded =
      add_edge(
        graph,
        "route_security_attested_human",
        "hoist_review_attestation_id",
        "context.bypass_attestation=true"
      )

    assert {:error, {:semantic_preflight_failed, errors}} =
             preflight(unguarded, profile["semantic_policy"], review_profile: "binding")

    assert Enum.any?(errors, &(&1["code"] == "security_topology_mismatch"))
  end

  test "adversarial: validation bypass fails closed", ctx do
    # Keep the legitimate validate path reachable, but add a parallel changed
    # path that reaches commit routing without validation. Dominators must fail.
    bypassed =
      String.replace(
        ctx.template_source,
        ~s(route_turn_progress -> prep_validation_path [condition="context.turn_progressed=true"]),
        ~s(route_turn_progress -> prep_validation_path [condition="context.turn_progressed=true"]\n  route_turn_progress -> prep_commit_path [condition="context.bypass_validation=true"])
      )

    assert {:error, {:semantic_preflight_failed, errors}} = compile(plan!(), ctx, bypassed)

    assert Enum.any?(errors, fn err ->
             err["code"] == "dominance_violation" and
               err["detail"]["kind"] == "validation" and
               err["detail"]["required_dominator"] == "validate"
           end)
  end

  test "adversarial: format repair cannot bypass the pre-turn workspace baseline", ctx do
    assert {:ok, compilation} = compile(plan!(), ctx)
    graph = compiled_graph!(compilation.dot_source)
    assert {:ok, profile} = Profiles.fetch_executable("default")

    # Reuse the legitimate format-only node as an initial-send shortcut. It
    # must not make capture/check optional merely because it is also the target
    # of the bounded protocol-repair back edge.
    bypassed =
      replace_edge_target(
        graph,
        "build_implement_prompt",
        "capture_pre_turn_workspace",
        nil,
        "build_protocol_format_repair_prompt"
      )

    assert {:error, {:semantic_preflight_failed, errors}} =
             preflight(bypassed, profile["semantic_policy"], review_profile: "binding")

    assert Enum.any?(errors, fn error ->
             error["code"] == "dominance_violation" and
               error["node_id"] == "implement" and
               error["detail"]["kind"] == "action_placement" and
               error["detail"]["required_dominator"] in [
                 "capture_pre_turn_workspace",
                 "check_pre_turn_workspace_exists"
               ]
           end)
  end

  test "security regression: terminal format repair topology and counter authority are pinned",
       ctx do
    assert {:ok, compilation} = compile(plan!(), ctx)
    graph = compiled_graph!(compilation.dot_source)
    assert {:ok, profile} = Profiles.fetch_executable("default")

    prompt_repurposed =
      update_in(graph.nodes["build_protocol_format_repair_prompt"].attrs, fn attrs ->
        Map.put(attrs, "expression", "FORMAT REPAIR ONLY. Re-implement the task, then reply.")
      end)

    widened_budget = %{
      graph
      | edges:
          Enum.map(graph.edges, fn edge ->
            if edge.from == "check_protocol_retry_budget" and
                 edge.to == "inc_protocol_retry_count" do
              %{edge | attrs: Map.put(edge.attrs, "condition", "context.protocol_retry_count<2")}
            else
              edge
            end
          end)
    }

    extra_counter_writer =
      update_in(graph.nodes["hoist_dirty"].attrs, fn attrs ->
        Map.put(attrs, "output_key", "protocol_retry_count")
      end)

    mutations = [
      {prompt_repurposed, "worker_continuity_binding_mismatch",
       "build_protocol_format_repair_prompt"},
      {widened_budget, "worker_continuity_missing_edge", "check_protocol_retry_budget"},
      {extra_counter_writer, "worker_protocol_retry_writer_violation", nil}
    ]

    for {mutated, expected_code, expected_node} <- mutations do
      assert {:error, {:semantic_preflight_failed, errors}} =
               preflight(mutated, profile["semantic_policy"], review_profile: "binding")

      assert Enum.any?(errors, fn error ->
               error["code"] == expected_code and error["node_id"] == expected_node
             end)
    end
  end

  test "adversarial: review bypass fails closed for binding plans", ctx do
    # Re-introduce a free path from post-commit routing to publication.
    bypassed =
      String.replace(
        ctx.template_source,
        ~s(route_after_commit -> prep_expected_commit [condition="context.submit_review!=false"]),
        ~s(route_after_commit -> route_publish [condition="context.force_publish=true"]\n  route_after_commit -> prep_expected_commit [condition="context.submit_review!=false"])
      )

    assert {:error, {:semantic_preflight_failed, errors}} = compile(plan!(), ctx, bypassed)

    assert Enum.any?(errors, fn err ->
             err["code"] == "dominance_violation" and err["detail"]["kind"] == "review"
           end)
  end

  test "adversarial: injected known but non-allowlisted action fails closed", ctx do
    # mix_test is registered in the live catalog, but default reviewed policy only
    # allowlists required actions + optional git_pr. Mutate a post-compile graph
    # so catalog schema checks cannot mask the policy rejection.
    assert {:ok, compilation} = compile(plan!(), ctx)
    graph = compiled_graph!(compilation.dot_source)

    injected =
      update_in(graph.nodes["inspect_workspace"].attrs, fn attrs ->
        attrs
        |> Map.put("action", "mix_test")
        |> Map.put("context_keys", "path")
        |> Map.delete("param.all")
      end)

    assert {:ok, profile} = Profiles.fetch_executable("default")
    refute "mix_test" in profile["semantic_policy"]["allowed_actions"]

    assert {:error, {:semantic_preflight_failed, errors}} =
             preflight(injected, profile["semantic_policy"], review_profile: "binding")

    assert Enum.any?(errors, fn err ->
             err["code"] == "forbidden_action" and err["node_id"] == "inspect_workspace" and
               err["detail"]["action"] == "mix_test"
           end)
  end

  test "security regression: injected early git_pr rejoin fails closed", ctx do
    # Dominance over status_pr_created is insufficient: an allowlisted git_pr can
    # run from start and rejoin the normal path before any publication gate.
    assert {:ok, compilation} = compile(plan!(), ctx)
    graph = compiled_graph!(compilation.dot_source)
    assert {:ok, profile} = Profiles.fetch_executable("default")

    early_pr = "early_injected_git_pr"
    source = Map.fetch!(graph.nodes, "open_draft_pr")
    early_node = %{source | id: early_pr, label: early_pr}

    mutated = %{
      graph
      | nodes: Map.put(graph.nodes, early_pr, early_node),
        edges: [
          edge("start", early_pr, "context.early_pr=true"),
          edge(early_pr, "init_validation_rework_count", "context.rejoin=true")
          | graph.edges
        ],
        adjacency: %{},
        reverse_adjacency: %{}
    }

    assert {:error, {:semantic_preflight_failed, errors}} =
             preflight(mutated, profile["semantic_policy"], review_profile: "binding")

    assert Enum.any?(errors, fn err ->
             err["code"] == "action_placement_extra_node" and err["node_id"] == early_pr and
               err["detail"]["action"] == "git_pr"
           end),
           "expected extra git_pr placement rejection, got: #{inspect(errors)}"
  end

  test "security regression: early edge into existing open_draft_pr fails closed", ctx do
    assert {:ok, compilation} = compile(plan!(), ctx)
    graph = compiled_graph!(compilation.dot_source)
    assert {:ok, profile} = Profiles.fetch_executable("default")

    bypassed =
      add_edge(graph, "start", "open_draft_pr", "context.early_existing_pr=true")

    # Rejoin after the side effect so terminal status paths stay intact.
    bypassed =
      add_edge(bypassed, "open_draft_pr", "init_validation_rework_count", "context.rejoin=true")

    assert {:error, {:semantic_preflight_failed, errors}} =
             preflight(bypassed, profile["semantic_policy"], review_profile: "binding")

    assert Enum.any?(errors, fn err ->
             err["code"] == "dominance_violation" and err["node_id"] == "open_draft_pr" and
               (err["detail"]["kind"] == "action_placement" or
                  err["detail"]["kind"] == "action_placement_set")
           end),
           "expected open_draft_pr placement dominance failure, got: #{inspect(errors)}"
  end

  test "security regression: early edge into existing release/send fails closed", ctx do
    assert {:ok, compilation} = compile(plan!(), ctx)
    graph = compiled_graph!(compilation.dot_source)
    assert {:ok, profile} = Profiles.fetch_executable("default")

    for {from, to, kind_hint} <- [
          {"start", "release_workspace", "acquire_workspace"},
          {"start", "implement", "open_worker"}
        ] do
      bypassed = add_edge(graph, from, to, "context.early_lifecycle=true")

      assert {:error, {:semantic_preflight_failed, errors}} =
               preflight(bypassed, profile["semantic_policy"], review_profile: "binding")

      assert Enum.any?(errors, fn err ->
               err["code"] == "dominance_violation" and err["node_id"] == to and
                 err["detail"]["kind"] == "action_placement" and
                 err["detail"]["required_dominator"] == kind_hint
             end),
             "expected #{to} dominated by #{kind_hint}, got: #{inspect(errors)}"
    end
  end

  test "security regression: swapping two allowed actions fails closed", ctx do
    assert {:ok, compilation} = compile(plan!(), ctx)
    graph = compiled_graph!(compilation.dot_source)
    assert {:ok, profile} = Profiles.fetch_executable("default")

    swapped =
      update_in(
        graph.nodes["open_draft_pr"].attrs,
        &Map.put(&1, "action", "coding_workspace_release")
      )

    swapped =
      update_in(
        swapped.nodes["release_workspace"].attrs,
        &Map.put(&1, "action", "git_pr")
      )

    assert {:error, {:semantic_preflight_failed, errors}} =
             preflight(swapped, profile["semantic_policy"], review_profile: "binding")

    assert Enum.any?(errors, fn err ->
             err["code"] == "action_placement_mismatch" and err["node_id"] == "open_draft_pr"
           end)

    assert Enum.any?(errors, fn err ->
             err["code"] == "action_placement_mismatch" and err["node_id"] == "release_workspace"
           end)
  end

  test "security regression: review_profile=none still requires publication routing before git_pr",
       ctx do
    plan = plan!(%{"review_profile" => "none"})
    assert {:ok, compilation} = compile(plan, ctx)
    graph = compiled_graph!(compilation.dot_source)
    assert {:ok, profile} = Profiles.fetch_executable("default")

    assert :ok =
             preflight(graph, profile["semantic_policy"], review_profile: "none")

    bypassed = add_edge(graph, "start", "open_draft_pr", "context.early_pr_none=true")

    assert {:error, {:semantic_preflight_failed, errors}} =
             preflight(bypassed, profile["semantic_policy"], review_profile: "none")

    assert Enum.any?(errors, fn err ->
             err["code"] == "dominance_violation" and err["node_id"] == "open_draft_pr"
           end)

    # None must not require council-review dominance over git_pr.
    refute Enum.any?(errors, fn err ->
             err["code"] == "dominance_violation" and err["node_id"] == "open_draft_pr" and
               err["detail"]["required_dominator"] == "route_review"
           end)
  end

  test "adversarial: malformed action_placements fail closed" do
    assert {:ok, profile} = Profiles.fetch_executable("default")
    graph = minimal_compiled_graph()
    policy = profile["semantic_policy"]

    bad_key = Map.put(policy, "action_placements", [%{"node_id" => "x"}])

    assert {:error, {:invalid_semantic_policy, {:invalid_action_placement_entry, _}}} =
             preflight(graph, bad_key, review_profile: "binding")

    bad_type = Map.put(policy, "action_placements", "not-a-list")

    assert {:error, {:invalid_semantic_policy, {:invalid_action_placements, "action_placements"}}} =
             preflight(graph, bad_type, review_profile: "binding")

    unsorted =
      Map.put(policy, "action_placements", Enum.reverse(policy["action_placements"]))

    assert {:error, {:invalid_semantic_policy, {:unsorted_list, "action_placements"}}} =
             preflight(graph, unsorted, review_profile: "binding")
  end

  test "adversarial: commit gate must be coding_reviewed_commit; denial bypass attrs rejected",
       ctx do
    assert {:ok, compilation} = compile(plan!(), ctx)
    graph = compiled_graph!(compilation.dot_source)
    assert {:ok, profile} = Profiles.fetch_executable("default")

    assert graph.nodes["commit_change"].attrs["action"] == "coding_reviewed_commit"
    refute Map.has_key?(graph.nodes["commit_change"].attrs, "project_interaction_control")
    assert graph.nodes["status_approval_denied"]
    assert graph.nodes["status_design_rework_exhausted"]

    assert graph.nodes["status_design_rework_exhausted"].attrs["expression"] ==
             "design_rework_exhausted"

    assert graph.nodes["status_design_rework_exhausted"].attrs["output_key"] == "status"
    assert graph.nodes["status_design_rework_exhausted"].attrs["transform"] == "constant"
    assert graph.nodes["check_operator_rework_category_budget"]
    assert graph.nodes["check_operator_rework_total_budget"]

    assert :ok =
             preflight(graph, profile["semantic_policy"], review_profile: "binding")

    forged =
      update_in(graph.nodes["validate"].attrs, fn attrs ->
        Map.put(attrs, "project_interaction_control", "true")
      end)

    assert {:error, {:semantic_preflight_failed, errors}} =
             preflight(forged, profile["semantic_policy"], review_profile: "binding")

    assert Enum.any?(errors, fn err ->
             err["code"] == "forbidden_denial_bypass_attribute" and
               err["node_id"] == "validate"
           end)

    wrong_action =
      update_in(graph.nodes["commit_change"].attrs, &Map.put(&1, "action", "git_commit"))

    assert {:error, {:semantic_preflight_failed, action_errors}} =
             preflight(wrong_action, profile["semantic_policy"], review_profile: "binding")

    assert Enum.any?(action_errors, fn err ->
             err["code"] == "invalid_commit_approval_action" and
               err["node_id"] == "commit_change"
           end)

    bypass_edge =
      %Arbor.Orchestrator.Graph.Edge{
        from: "commit_change",
        to: "hoist_commit_hash",
        attrs: %{},
        condition: nil
      }

    bypass = %{
      graph
      | edges: graph.edges ++ [bypass_edge],
        # Force edge-list scan so the injected bypass is visible.
        adjacency: %{},
        reverse_adjacency: %{}
    }

    assert {:error, {:semantic_preflight_failed, bypass_errors}} =
             preflight(bypass, profile["semantic_policy"], review_profile: "binding")

    assert Enum.any?(bypass_errors, fn err ->
             err["code"] == "commit_approval_bypass_edge"
           end)
  end

  test "security regression: canonical approval deny and rework graph passes public compiler",
       ctx do
    assert {:ok, compilation} = compile(plan!(), ctx)
    graph = compiled_graph!(compilation.dot_source)
    assert {:ok, profile} = Profiles.fetch_executable("default")

    assert :ok =
             preflight(graph, profile["semantic_policy"], review_profile: "binding")
  end

  test "security regression: direct approval deny to terminal bypass fails closed", ctx do
    bypassed =
      inject_edge(
        ctx.template_source,
        "status_approval_denied -> close_worker",
        "status_approval_denied -> done [condition=\"context.bypass_cleanup=true\"]"
      )

    assert_semantic_error(
      compile(plan!(), ctx, bypassed),
      "all_path_violation",
      "approval_denied_cleanup"
    )
  end

  test "terminal timeout budget bindings are immutable reviewed graph controls", ctx do
    assert {:ok, compilation} = compile(plan!(), ctx)
    graph = compiled_graph!(compilation.dot_source)
    assert {:ok, profile} = Profiles.fetch_executable("default")

    mutations = [
      {"open_design_checkpoint", "timeout_budget.deadline_key", "attacker.deadline"},
      {"open_design_checkpoint", "timeout_budget.cap_key", "coding_budget.review_ms"},
      {"open_design_checkpoint", "timeout_budget.reserve_key", "coding_budget.cleanup_ms"},
      {"open_design_checkpoint", "timeout_budget.param", "stage_timeout"},
      {"validate", "timeout_budget.deadline_key", "attacker.deadline"},
      {"validate", "timeout_budget.cap_key", "coding_budget.approval_ms"},
      {"validate", "timeout_budget.reserve_key", "coding_budget.cleanup_ms"},
      {"validate", "timeout_budget.param", "stage_timeout"},
      {"commit_change", "timeout_budget.deadline_key", "attacker.deadline"},
      {"commit_change", "timeout_budget.cap_key", "coding_budget.review_ms"},
      {"commit_change", "timeout_budget.reserve_key", "coding_budget.cleanup_ms"},
      {"commit_change", "timeout_budget.param", "stage_timeout"},
      {"review_change", "timeout_budget.deadline_key", "attacker.deadline"},
      {"review_change", "timeout_budget.cap_key", "coding_budget.approval_ms"},
      {"review_change", "timeout_budget.reserve_key", "coding_budget.cleanup_ms"},
      {"review_change", "timeout_budget.param", "stage_timeout"}
    ]

    for {node_id, attr, replacement} <- mutations do
      mutated =
        update_in(graph.nodes[node_id].attrs, fn attrs ->
          Map.put(attrs, attr, replacement)
        end)

      assert {:error, {:semantic_preflight_failed, errors}} =
               preflight(mutated, profile["semantic_policy"], review_profile: "binding")

      assert Enum.any?(errors, fn error ->
               error["code"] == "terminal_timeout_budget_binding_mismatch" and
                 error["node_id"] == node_id
             end)
    end
  end

  test "compound validation profiles pin the aggregate stage timeout target", ctx do
    for {plan, profile_id, opts} <- [
          {plan!(%{"validation_profile" => "cross_app"}), "cross_app",
           [validation_test_stage_timeout_ms: 900_000, validation_stage_timeout_ms: 900_000]},
          {security_plan!(), "security_regression", []}
        ] do
      assert {:ok, compilation} = compile(plan, ctx)
      graph = compiled_graph!(compilation.dot_source)
      assert graph.nodes["validate"].attrs["timeout_budget.param"] == "stage_timeout"
      assert {:ok, profile} = Profiles.fetch_executable(profile_id)

      mutated =
        update_in(
          graph.nodes["validate"].attrs,
          &Map.put(&1, "timeout_budget.param", "timeout")
        )

      assert {:error, {:semantic_preflight_failed, errors}} =
               preflight(mutated, profile["semantic_policy"], [review_profile: "binding"] ++ opts)

      assert Enum.any?(errors, fn error ->
               error["code"] == "terminal_timeout_budget_binding_mismatch" and
                 error["node_id"] == "validate"
             end)
    end
  end

  test "security regression: one good and one bad approval deny branch fails closed", ctx do
    bypassed =
      inject_edge(
        ctx.template_source,
        "status_approval_denied -> close_worker",
        "status_approval_denied -> prep_release_mode_retain [condition=\"context.bypass_close=true\"]"
      )

    assert_semantic_error(
      compile(plan!(), ctx, bypassed),
      "all_path_violation",
      "approval_denied_cleanup"
    )
  end

  test "security regression: approval deny cycle escape fails closed", ctx do
    bypassed =
      inject_edge(
        ctx.template_source,
        "status_approval_denied -> close_worker",
        "status_approval_denied -> status_approval_denied [condition=\"context.cycle=true\"]"
      )

    assert_semantic_error(
      compile(plan!(), ctx, bypassed),
      "all_path_violation",
      "approval_denied_cleanup"
    )
  end

  test "security regression: operator rework cannot bypass category and total counters", ctx do
    bypassed =
      inject_edge(
        ctx.template_source,
        "snapshot_operator_prior_commit -> check_operator_rework_category_budget",
        "snapshot_operator_prior_commit -> inc_operator_total_rework_count [condition=\"context.bypass_operator_budget=true\"]"
      )

    assert_semantic_error(
      compile(plan!(), ctx, bypassed),
      "dominance_violation",
      "operator_rework_category_budget"
    )
  end

  test "security regression: operator rework requires a fresh commit approval gate", ctx do
    bypassed =
      inject_edge(
        ctx.template_source,
        "build_operator_rework_prompt -> capture_pre_turn_workspace",
        "build_operator_rework_prompt -> hoist_commit_hash [condition=\"context.bypass_fresh_gate=true\"]"
      )

    assert_semantic_error(
      compile(plan!(), ctx, bypassed),
      "dominance_violation",
      "fresh_reviewed_commit_gate"
    )
  end

  test "security regression: operator rework cannot terminate at an unrelated status after counters",
       ctx do
    assert {:ok, compilation} = compile(plan!(), ctx)
    graph = compiled_graph!(compilation.dot_source)
    assert {:ok, profile} = Profiles.fetch_executable("default")

    bypassed =
      add_edge(
        graph,
        "inc_operator_total_rework_count",
        "status_no_changes",
        "context.bypass_fresh_gate=true"
      )

    assert_preflight_error(
      bypassed,
      profile,
      "all_path_violation",
      "operator_rework_resolution"
    )
  end

  test "security regression: fresh operator turn cannot bypass its causal status gate", ctx do
    assert {:ok, compilation} = compile(plan!(), ctx)
    graph = compiled_graph!(compilation.dot_source)
    assert {:ok, profile} = Profiles.fetch_executable("default")

    bypassed = add_edge(graph, "implement", "status_no_changes", "context.hidden_abort=true")

    assert_preflight_error(
      bypassed,
      profile,
      "rework_status_bypass",
      "operator_rework_status_origin"
    )
  end

  test "security regression: operator rework rejects a post-budget dead end", ctx do
    assert {:ok, compilation} = compile(plan!(), ctx)
    graph = compiled_graph!(compilation.dot_source)
    assert {:ok, profile} = Profiles.fetch_executable("default")

    dead_end = "operator_rework_dead_end"
    dead_end_graph = add_cloned_node(graph, "mark_operator_rework_kind", dead_end)

    dead_end_graph =
      add_edge(
        dead_end_graph,
        "inc_operator_total_rework_count",
        dead_end,
        "context.dead_end=true"
      )

    assert_preflight_path_violation(dead_end_graph, profile, "dead_end")
  end

  test "security regression: operator rework rejects a post-budget closed cycle", ctx do
    assert {:ok, compilation} = compile(plan!(), ctx)
    graph = compiled_graph!(compilation.dot_source)
    assert {:ok, profile} = Profiles.fetch_executable("default")

    cycle = "operator_rework_closed_cycle"
    cycle_graph = add_cloned_node(graph, "mark_operator_rework_kind", cycle)
    cycle_graph = add_edge(cycle_graph, cycle, cycle, "context.keep_cycling=true")

    cycle_graph =
      add_edge(
        cycle_graph,
        "inc_operator_total_rework_count",
        cycle,
        "context.enter_cycle=true"
      )

    assert_preflight_path_violation(cycle_graph, profile, "cycle")
  end

  test "security regression: stale adjacency cannot hide an operator rework bypass edge", ctx do
    assert {:ok, compilation} = compile(plan!(), ctx)
    graph = compiled_graph!(compilation.dot_source)
    assert {:ok, profile} = Profiles.fetch_executable("default")

    edge = edge("inc_operator_total_rework_count", "status_no_changes", "context.hidden=true")
    stale = %{graph | edges: [edge | graph.edges]}

    assert_preflight_error(
      stale,
      profile,
      "all_path_violation",
      "operator_rework_resolution"
    )
  end

  test "security regression: graph analysis rejects node exhaustion inputs", ctx do
    assert {:ok, compilation} = compile(plan!(), ctx)
    graph = compiled_graph!(compilation.dot_source)
    assert {:ok, profile} = Profiles.fetch_executable("default")

    oversized_nodes =
      Enum.reduce(map_size(graph.nodes)..320, graph, fn index, acc ->
        add_cloned_node(acc, "mark_operator_rework_kind", "limit_node_#{index}")
      end)

    assert_graph_limit(oversized_nodes, profile, "nodes")
  end

  test "security regression: graph analysis rejects edge exhaustion inputs", ctx do
    assert {:ok, compilation} = compile(plan!(), ctx)
    graph = compiled_graph!(compilation.dot_source)
    assert {:ok, profile} = Profiles.fetch_executable("default")

    duplicate = List.first(graph.edges)
    additions = List.duplicate(duplicate, 513 - length(graph.edges))
    oversized_edges = %{graph | edges: additions ++ graph.edges}

    assert_graph_limit(oversized_edges, profile, "edges")
  end

  test "security regression: serialized graph attributes are bounded", ctx do
    assert {:ok, compilation} = compile(plan!(), ctx)
    graph = compiled_graph!(compilation.dot_source)
    assert {:ok, profile} = Profiles.fetch_executable("default")

    oversized_attrs =
      update_in(graph.attrs, &Map.put(&1, "oversized", String.duplicate("x", 131_073)))

    assert_graph_limit(oversized_attrs, profile, "attribute_container")
  end

  test "security regression: compiler rejects an oversized graph source before parsing", ctx do
    oversized_source = ctx.template_source <> "\n// " <> String.duplicate("x", 262_145)

    assert {:error, {:graph_source_too_large, actual, 262_144}} =
             compile(plan!(), ctx, oversized_source)

    assert actual > 262_144
  end

  test "security regression: malformed approval edge fails closed in public preflight", ctx do
    assert {:ok, compilation} = compile(plan!(), ctx)
    graph = compiled_graph!(compilation.dot_source)
    assert {:ok, profile} = Profiles.fetch_executable("default")

    malformed =
      add_edge(
        graph,
        "status_approval_denied",
        "missing_cleanup_node",
        "context.malformed=true"
      )

    assert {:error, {:semantic_preflight_failed, errors}} =
             preflight(malformed, profile["semantic_policy"], review_profile: "binding")

    assert Enum.any?(errors, &(&1["code"] == "malformed_graph_edge"))
  end

  test "adversarial: authority override attribute fails closed", ctx do
    assert {:ok, compilation} = compile(plan!(), ctx)
    graph = compiled_graph!(compilation.dot_source)

    overridden =
      update_in(graph.nodes["review_change"].attrs, &Map.put(&1, "agent_id", "agent_forged"))

    assert {:ok, profile} = Profiles.fetch_executable("default")

    assert {:error, {:semantic_preflight_failed, errors}} =
             preflight(overridden, profile["semantic_policy"], review_profile: "binding")

    assert Enum.any?(errors, fn err ->
             err["code"] == "forbidden_authority_attribute" and
               err["node_id"] == "review_change" and
               err["detail"]["attribute"] == "agent_id"
           end)

    # Also rejected when present in the trusted template before compile finishes.
    template_override =
      String.replace(
        ctx.template_source,
        ~s(action="council_review_change",\n    context_keys="diff,files,branch,base_ref,intent,agent_id,workspace_id,commit_hash,review_cycle,finding_ledger,prior_candidate_commit,delta_diff,delta_files,delta_ranges,accepted_design,packet_constraints,packet_success_criteria",),
        ~s(action="council_review_change",\n    agent_id="agent_forged",\n    context_keys="diff,files,branch,base_ref,intent,agent_id,workspace_id,commit_hash,review_cycle,finding_ledger,prior_candidate_commit,delta_diff,delta_files,delta_ranges,accepted_design,packet_constraints,packet_success_criteria",),
        global: false
      )

    assert {:error, {:semantic_preflight_failed, errors2}} =
             compile(plan!(), ctx, template_override)

    assert Enum.any?(errors2, fn err ->
             err["code"] == "forbidden_authority_attribute"
           end)
  end

  test "adversarial: param.graph and separator/case authority aliases fail closed", ctx do
    assert {:ok, compilation} = compile(plan!(), ctx)
    graph = compiled_graph!(compilation.dot_source)
    assert {:ok, profile} = Profiles.fetch_executable("default")

    forged =
      update_in(graph.nodes["commit_change"].attrs, &Map.put(&1, "param.graph", "evil.dot"))

    assert {:error, {:semantic_preflight_failed, errors}} =
             preflight(forged, profile["semantic_policy"], review_profile: "binding")

    assert Enum.any?(errors, fn err ->
             err["code"] == "forbidden_authority_attribute" and
               err["node_id"] == "commit_change" and
               err["detail"]["attribute"] == "param.graph"
           end)

    aliases = [
      {"param.agent_id", "agent_forged"},
      {"arg.principal_id", "principal_forged"},
      {"Param.Authorization", "forged"},
      {"ARG.Capabilities", "forged"},
      {"param.pipeline_path", "/evil/pipeline.dot"},
      {"param-pipeline_path", "/evil/pipeline.dot"}
    ]

    for {attr, value} <- aliases do
      aliased =
        update_in(graph.nodes["inspect_workspace"].attrs, &Map.put(&1, attr, value))

      assert {:error, {:semantic_preflight_failed, alias_errors}} =
               preflight(aliased, profile["semantic_policy"], review_profile: "binding")

      assert Enum.any?(alias_errors, fn err ->
               err["code"] == "forbidden_authority_attribute" and
                 err["detail"]["attribute"] == attr
             end),
             "expected #{attr} to fail closed"
    end
  end

  test "adversarial: output_key session.agent_id overwrites authority and fails closed", ctx do
    assert {:ok, compilation} = compile(plan!(), ctx)
    graph = compiled_graph!(compilation.dot_source)
    assert {:ok, profile} = Profiles.fetch_executable("default")

    overridden =
      update_in(
        graph.nodes["inspect_workspace"].attrs,
        &Map.put(&1, "output_key", "session.agent_id")
      )

    assert {:error, {:semantic_preflight_failed, errors}} =
             preflight(overridden, profile["semantic_policy"], review_profile: "binding")

    assert Enum.any?(errors, fn err ->
             err["code"] == "forbidden_authority_output" and
               err["node_id"] == "inspect_workspace" and
               err["detail"]["output_key"] == "session.agent_id"
           end)
  end

  test "continuity parameters are bound to the reviewed worker plan", ctx do
    assert {:ok, compilation} = compile(plan!(), ctx)
    graph = compiled_graph!(compilation.dot_source)
    assert {:ok, profile} = Profiles.fetch_executable("default")

    substituted =
      update_in(graph.nodes["open_worker"].attrs, fn attrs ->
        Map.put(attrs, "param.use_pool", "false")
      end)

    assert {:error, {:semantic_preflight_failed, errors}} =
             preflight(substituted, profile["semantic_policy"],
               review_profile: "binding",
               worker_use_pool: true,
               worker_resume_session_id: nil
             )

    assert Enum.any?(errors, fn err ->
             err["code"] == "worker_continuity_binding_mismatch" and
               err["node_id"] == "open_worker" and
               err["detail"]["attribute"] == "param.use_pool"
           end)
  end

  test "security regression: worker starts cannot drop workspace lease authority", ctx do
    assert {:ok, compilation} = compile(plan!(), ctx)
    graph = compiled_graph!(compilation.dot_source)
    assert {:ok, profile} = Profiles.fetch_executable("default")

    mutations = [
      {"open_worker", "provider,cwd"},
      {"open_recovery_worker", "provider,cwd,session_id"}
    ]

    for {node_id, forged_context_keys} <- mutations do
      forged =
        update_in(graph.nodes[node_id].attrs, fn attrs ->
          Map.put(attrs, "context_keys", forged_context_keys)
        end)

      assert {:error, {:semantic_preflight_failed, errors}} =
               preflight(forged, profile["semantic_policy"],
                 review_profile: "binding",
                 worker_use_pool: true,
                 worker_resume_session_id: nil,
                 worker_permission_mode: "default",
                 worker_model: nil
               )

      assert Enum.any?(errors, fn error ->
               error["node_id"] == node_id and
                 error["detail"]["attribute"] == "context_keys"
             end)
    end
  end

  test "provider session capture must dominate owner-observed workspace inspect", ctx do
    assert {:ok, compilation} = compile(plan!(), ctx)
    graph = compiled_graph!(compilation.dot_source)
    assert {:ok, profile} = Profiles.fetch_executable("default")

    bypassed = %{
      graph
      | edges:
          Enum.map(graph.edges, fn edge ->
            if edge.from == "check_worker_delivery_status" and
                 edge.to == "hoist_worker_provider_session_id_from_message" do
              %{edge | to: "inspect_workspace"}
            else
              edge
            end
          end)
    }

    assert {:error, {:semantic_preflight_failed, errors}} =
             preflight(bypassed, profile["semantic_policy"],
               review_profile: "binding",
               worker_use_pool: true,
               worker_resume_session_id: nil
             )

    assert Enum.any?(errors, fn err ->
             err["code"] in ["worker_continuity_missing_edge", "dominance_violation"]
           end)
  end

  test "pre- and post-turn workspace existence gates cannot be bypassed", ctx do
    assert {:ok, compilation} = compile(plan!(), ctx)
    graph = compiled_graph!(compilation.dot_source)
    assert {:ok, profile} = Profiles.fetch_executable("default")

    mutations = [
      replace_edge_target(
        graph,
        "capture_pre_turn_workspace",
        "check_pre_turn_workspace_exists",
        "outcome=success",
        "hoist_baseline_fingerprint"
      ),
      replace_edge_target(
        graph,
        "inspect_workspace",
        "check_workspace_exists",
        "outcome=success",
        "hoist_dirty"
      )
    ]

    for bypassed <- mutations do
      assert {:error, {:semantic_preflight_failed, errors}} =
               preflight(bypassed, profile["semantic_policy"],
                 review_profile: "binding",
                 worker_use_pool: true,
                 worker_resume_session_id: nil
               )

      assert Enum.any?(errors, fn err ->
               err["code"] in ["worker_continuity_missing_edge", "dominance_violation"]
             end)
    end
  end

  test "adversarial: bypass of check_validation_passed fails closed", ctx do
    # Keep validate reachable, but route success straight to commit prep so the
    # validation-result gate no longer dominates commit/publication routing.
    bypassed =
      String.replace(
        ctx.template_source,
        ~s(validate -> route_validation_interaction [condition="outcome=success"]),
        ~s(validate -> route_validation_interaction [condition="outcome=success"]\n  validate -> prep_commit_path [condition="context.bypass_validation_result=true"])
      )

    assert {:error, {:semantic_preflight_failed, errors}} = compile(plan!(), ctx, bypassed)

    assert Enum.any?(errors, fn err ->
             err["code"] == "dominance_violation" and
               err["detail"]["kind"] == "validation_result" and
               err["detail"]["required_dominator"] == "check_validation_passed"
           end)
  end

  test "adversarial: review_change edge that bypasses route_review fails closed", ctx do
    # review_change still dominates publications if it reaches them directly, but
    # route_review must dominate every publication terminal under binding review.
    bypassed =
      String.replace(
        ctx.template_source,
        ~s(review_change -> hoist_review_finding_ledger [condition="outcome=success"]),
        ~s(review_change -> hoist_review_finding_ledger [condition="outcome=success"]\n  review_change -> route_publish [condition="context.bypass_review_routing=true"])
      )

    assert {:error, {:semantic_preflight_failed, errors}} = compile(plan!(), ctx, bypassed)

    assert Enum.any?(errors, fn err ->
             err["code"] == "dominance_violation" and
               err["detail"]["kind"] == "review_routing" and
               err["detail"]["required_dominator"] == "route_review"
           end)
  end

  test "adversarial: forbidden handler and exec target fail closed", ctx do
    assert {:ok, compilation} = compile(plan!(), ctx)
    graph = compiled_graph!(compilation.dot_source)
    assert {:ok, profile} = Profiles.fetch_executable("default")

    forbidden_handler =
      update_in(graph.nodes["status_no_changes"].attrs, &Map.put(&1, "type", "compute"))

    # Recompile IR so handler_types/registry match the mutated attrs.
    {:ok, handler_graph} =
      IRCompiler.compile(%{forbidden_handler | compiled: false, handler_types: %{}})

    assert {:error, {:semantic_preflight_failed, handler_errors}} =
             preflight(handler_graph, profile["semantic_policy"], review_profile: "binding")

    assert Enum.any?(handler_errors, fn err ->
             err["code"] == "forbidden_handler" and err["detail"]["handler"] == "compute"
           end)

    forbidden_target =
      update_in(graph.nodes["commit_change"].attrs, fn attrs ->
        attrs
        |> Map.put("target", "shell")
        |> Map.delete("action")
      end)

    {:ok, target_graph} =
      IRCompiler.compile(%{forbidden_target | compiled: false, handler_types: %{}})

    assert {:error, {:semantic_preflight_failed, target_errors}} =
             preflight(target_graph, profile["semantic_policy"], review_profile: "binding")

    assert Enum.any?(target_errors, fn err ->
             err["code"] == "forbidden_exec_target" and err["node_id"] == "commit_change" and
               err["detail"]["target"] == "shell"
           end)
  end

  test "adversarial: malformed semantic policy fails closed" do
    assert {:ok, profile} = Profiles.fetch_executable("default")
    graph = minimal_compiled_graph()

    assert {:error, {:invalid_semantic_policy, {:missing_keys, keys}}} =
             preflight(graph, %{}, review_profile: "binding")

    assert "allowed_actions" in keys
    assert keys == Enum.sort(keys)

    bad = Map.put(profile["semantic_policy"], "allowed_actions", ["z", "a"])

    assert {:error, {:invalid_semantic_policy, {:unsorted_list, "allowed_actions"}}} =
             preflight(graph, bad, review_profile: "binding")

    bad_optional =
      profile["semantic_policy"]
      |> Map.put("optional_actions", ["not_allowed"])
      |> Map.put("allowed_actions", profile["semantic_policy"]["allowed_actions"])

    assert {:error, {:invalid_semantic_policy, {:optional_actions_not_allowed, ["not_allowed"]}}} =
             preflight(graph, bad_optional, review_profile: "binding")
  end

  test "dominators handle cycles without false positives", ctx do
    # The coding template has rework cycles back to implement. Default graph
    # still has validate dominate route_after_commit and review dominate
    # publication after the skip edge is removed.
    assert {:ok, compilation} = compile(plan!(), ctx)
    compiled = compiled_graph!(compilation.dot_source)
    assert {:ok, profile} = Profiles.fetch_executable("default")

    assert :ok =
             preflight(compiled, profile["semantic_policy"], review_profile: "binding")

    # Adding a cycle that does not create a bypass must still pass.
    with_extra_cycle =
      compilation.dot_source
      |> parse!()
      |> add_edge("classify_profile", "classify_profile", "context.noop=true")

    {:ok, cycled} = IRCompiler.compile(with_extra_cycle)

    assert :ok =
             preflight(cycled, profile["semantic_policy"], review_profile: "binding")
  end

  test "workspace cleanup topology cannot bypass or swap the reviewed retention policy", ctx do
    assert {:ok, compilation} = compile(plan!(), ctx)
    graph = compiled_graph!(compilation.dot_source)
    assert {:ok, profile} = Profiles.fetch_executable("default")

    mutations = [
      update_in(
        graph.nodes["prep_release_mode_retain"].attrs,
        &Map.put(&1, "expression", "remove")
      ),
      %{
        graph
        | edges:
            Enum.map(graph.edges, fn edge ->
              if edge.from == "route_release_mode" and edge.to == "prep_release_mode_retain" and
                   edge.attrs["condition"] == "context.status=validation_failed" do
                %{edge | to: "prep_release_mode_remove"}
              else
                edge
              end
            end)
      },
      %{
        graph
        | edges:
            Enum.reject(graph.edges, fn edge ->
              edge.from == "route_release_mode" and edge.to == "prep_release_mode_retain" and
                is_nil(edge.attrs["condition"])
            end)
      },
      %{
        graph
        | edges:
            Enum.reject(graph.edges, fn edge ->
              edge.from == "route_success_workspace_retention" and
                edge.to == "prep_release_mode_publish_retain" and
                is_nil(edge.attrs["condition"])
            end)
      },
      add_edge(graph, "close_worker", "release_workspace", "context.bypass=true")
    ]

    for mutated <- mutations do
      assert {:error, {:semantic_preflight_failed, errors}} =
               preflight(mutated, profile["semantic_policy"], review_profile: "binding")

      assert Enum.any?(errors, fn error ->
               error["code"] in [
                 "workspace_cleanup_node_mismatch",
                 "workspace_cleanup_topology_mismatch",
                 "all_path_violation"
               ]
             end)
    end
  end

  test "recovery graph pins status refresh, dynamic session binding, hard close, and continuity edges",
       ctx do
    assert {:ok, compilation} = compile(plan!(), ctx)
    graph = compiled_graph!(compilation.dot_source)
    assert {:ok, profile} = Profiles.fetch_executable("default")

    mutations = [
      update_in(
        graph.nodes["open_worker"].attrs,
        &Map.put(&1, "param.fallback_to_fresh_on_resume_unavailable", true)
      ),
      update_in(
        graph.nodes["open_worker"].attrs,
        &Map.put(&1, "param.fallback_to_fresh_on_resume_unavailable", false)
      ),
      update_in(
        graph.nodes["open_recovery_worker"].attrs,
        &Map.put(&1, "param.session_id", "forged-session")
      ),
      update_in(
        graph.nodes["close_stale_worker"].attrs,
        &Map.put(&1, "param.return_to_pool", true)
      ),
      update_in(
        graph.nodes["implement"].attrs,
        &Map.delete(&1, "param.failure_mode")
      ),
      %{
        graph
        | edges:
            Enum.map(graph.edges, fn edge ->
              if edge.from == "acp_session_status" and edge.to == "check_worker_status_session_id" do
                %{edge | to: "check_recovery_provider_id"}
              else
                edge
              end
            end)
      }
    ]

    for mutated <- mutations do
      assert {:error, {:semantic_preflight_failed, errors}} =
               preflight(mutated, profile["semantic_policy"],
                 review_profile: "binding",
                 worker_use_pool: true,
                 worker_resume_session_id: nil
               )

      assert Enum.any?(errors, fn error ->
               error["code"] in [
                 "worker_recovery_start_binding_mismatch",
                 "worker_recovery_dynamic_session_id_violation",
                 "worker_recovery_node_mismatch",
                 "worker_recovery_topology_mismatch"
               ]
             end)
    end
  end

  test "recovery sender bindings require complete budget wiring", ctx do
    assert {:ok, compilation} = compile(plan!(), ctx)
    graph = compiled_graph!(compilation.dot_source)
    assert {:ok, profile} = Profiles.fetch_executable("default")

    mutations = [
      update_in(
        graph.nodes["implement"].attrs,
        &Map.put(
          &1,
          "context_keys",
          "worker_session_id,prompt,timeout,inactivity_timeout_ms,session.run_deadline_unix_ms"
        )
      ),
      update_in(
        graph.nodes["implement"].attrs,
        &Map.put(&1, "context_keys", "worker_session_id,prompt,timeout")
      ),
      update_in(
        graph.nodes["retry_recovered_send"].attrs,
        &Map.put(
          &1,
          "context_keys",
          "worker_session_id,prompt,timeout,inactivity_timeout_ms,coding_budget.worker_completion_reserve_ms"
        )
      )
    ]

    for mutated <- mutations do
      assert {:error, {:semantic_preflight_failed, errors}} =
               preflight(mutated, profile["semantic_policy"],
                 review_profile: "binding",
                 worker_use_pool: true,
                 worker_resume_session_id: nil
               )

      assert Enum.any?(errors, &(&1["code"] == "worker_recovery_node_mismatch"))
    end
  end

  test "immutable context writer rules protect coding_budget keys and writers", ctx do
    assert {:ok, compilation} = compile(plan!(), ctx)
    graph = compiled_graph!(compilation.dot_source)
    assert {:ok, profile} = Profiles.fetch_executable("default")

    mutations = [
      update_in(graph.nodes["implement"].attrs, &Map.put(&1, "output_key", "coding_budget")),
      update_in(
        graph.nodes["implement"].attrs,
        &Map.put(&1, "output_key", "coding_budget.validation_ms")
      ),
      update_in(
        graph.nodes["implement"].attrs,
        &Map.put(&1, "output_key", "coding_budget.validation_reserve_ms")
      ),
      update_in(graph.nodes["implement"].attrs, &Map.put(&1, "output_prefix", "coding_budget"))
    ]

    for mutated <- mutations do
      assert {:error, {:semantic_preflight_failed, errors}} =
               preflight(mutated, profile["semantic_policy"],
                 review_profile: "binding",
                 worker_use_pool: true,
                 worker_resume_session_id: nil
               )

      assert Enum.any?(errors, fn error ->
               error["code"] == "immutable_context_writer_violation" and
                 Map.has_key?(error["detail"], "context_key")
             end)
    end
  end

  test "explicit resume binds open_worker fallback flag; forged enable/disable fails", ctx do
    resume_id = "provider-session-continue-preflight"

    plan =
      plan!(%{
        "worker" => %{
          "provider" => "grok",
          "model" => "grok-code-fast",
          "use_pool" => true,
          "resume_provider" => "grok",
          "resume_session_id" => resume_id
        }
      })

    assert {:ok, compilation} = compile(plan, ctx)
    graph = compiled_graph!(compilation.dot_source)
    assert {:ok, profile} = Profiles.fetch_executable("default")

    # Compiled explicit-resume plan must carry the flag and pass preflight.
    assert graph.nodes["open_worker"].attrs["param.fallback_to_fresh_on_resume_unavailable"] ==
             true

    assert :ok =
             preflight(graph, profile["semantic_policy"],
               review_profile: "binding",
               worker_use_pool: true,
               worker_resume_session_id: resume_id,
               worker_permission_mode: "default",
               worker_model: "grok-code-fast"
             )

    # Forged disable (flag removed or false) fails when resume is bound.
    for mutated <- [
          update_in(
            graph.nodes["open_worker"].attrs,
            &Map.delete(&1, "param.fallback_to_fresh_on_resume_unavailable")
          ),
          update_in(
            graph.nodes["open_worker"].attrs,
            &Map.put(&1, "param.fallback_to_fresh_on_resume_unavailable", false)
          )
        ] do
      assert {:error, {:semantic_preflight_failed, errors}} =
               preflight(mutated, profile["semantic_policy"],
                 review_profile: "binding",
                 worker_use_pool: true,
                 worker_resume_session_id: resume_id,
                 worker_permission_mode: "default",
                 worker_model: "grok-code-fast"
               )

      assert Enum.any?(errors, fn error ->
               error["code"] == "worker_recovery_start_binding_mismatch" and
                 error["node_id"] == "open_worker" and
                 error["detail"]["attribute"] ==
                   "param.fallback_to_fresh_on_resume_unavailable"
             end)
    end

    # Non-resume plan: recovery node must still require the flag.
    assert {:ok, non_resume_compilation} = compile(plan!(), ctx)
    non_resume = compiled_graph!(non_resume_compilation.dot_source)

    recovery_disabled =
      update_in(
        non_resume.nodes["open_recovery_worker"].attrs,
        &Map.delete(&1, "param.fallback_to_fresh_on_resume_unavailable")
      )

    assert {:error, {:semantic_preflight_failed, recovery_errors}} =
             preflight(recovery_disabled, profile["semantic_policy"],
               review_profile: "binding",
               worker_use_pool: true,
               worker_resume_session_id: nil
             )

    assert Enum.any?(recovery_errors, fn error ->
             error["code"] == "worker_recovery_start_binding_mismatch" and
               error["node_id"] == "open_recovery_worker" and
               error["detail"]["attribute"] ==
                 "param.fallback_to_fresh_on_resume_unavailable"
           end)
  end

  test "cross_app enforces exact compound wrapper pins and rejects missing/wrong values",
       ctx do
    plan = plan!(%{"validation_profile" => "cross_app"})
    assert {:ok, compilation} = compile(plan, ctx)
    graph = compiled_graph!(compilation.dot_source)
    assert {:ok, profile} = Profiles.fetch_executable("cross_app")

    # Default plan wall-clock is 900_000; per-op, test-stage, and whole-stage
    # maxima all min to 900_000.
    assert :ok =
             preflight(graph, profile["semantic_policy"],
               review_profile: "binding",
               validation_timeout_ms: 900_000,
               validation_test_stage_timeout_ms: 900_000,
               validation_stage_timeout_ms: 900_000
             )

    # Wrong pin-internal test-stage value fails closed.
    wrong_test_stage =
      mutate_pinned_params(graph, fn pinned ->
        Map.put(pinned, "test_stage_timeout", 899_999)
      end)

    assert {:error, {:semantic_preflight_failed, wrong_errors}} =
             preflight(wrong_test_stage, profile["semantic_policy"],
               review_profile: "binding",
               validation_timeout_ms: 900_000,
               validation_test_stage_timeout_ms: 900_000,
               validation_stage_timeout_ms: 900_000
             )

    assert Enum.any?(wrong_errors, &(&1["code"] == "validation_parameter_violation"))

    # Wrong runtime stage_timeout binding fails closed.
    wrong_stage =
      update_in(graph.nodes["validate"].attrs, &Map.put(&1, "param.stage_timeout", 899_999))

    assert {:error, {:semantic_preflight_failed, wrong_stage_errors}} =
             preflight(wrong_stage, profile["semantic_policy"],
               review_profile: "binding",
               validation_timeout_ms: 900_000,
               validation_test_stage_timeout_ms: 900_000,
               validation_stage_timeout_ms: 900_000
             )

    assert Enum.any?(wrong_stage_errors, &(&1["code"] == "validation_parameter_violation"))

    # Missing runtime stage_timeout binding fails closed.
    missing_stage =
      update_in(graph.nodes["validate"].attrs, &Map.delete(&1, "param.stage_timeout"))

    assert {:error, {:semantic_preflight_failed, missing_stage_errors}} =
             preflight(missing_stage, profile["semantic_policy"],
               review_profile: "binding",
               validation_timeout_ms: 900_000,
               validation_test_stage_timeout_ms: 900_000,
               validation_stage_timeout_ms: 900_000
             )

    assert Enum.any?(missing_stage_errors, &(&1["code"] == "validation_parameter_violation"))

    # Legacy top-level compound param is forbidden (pin-only now).
    legacy_extra =
      update_in(
        graph.nodes["validate"].attrs,
        &Map.put(&1, "param.test_stage_timeout", 900_000)
      )

    assert {:error, {:semantic_preflight_failed, legacy_errors}} =
             preflight(legacy_extra, profile["semantic_policy"],
               review_profile: "binding",
               validation_timeout_ms: 900_000,
               validation_test_stage_timeout_ms: 900_000,
               validation_stage_timeout_ms: 900_000
             )

    assert Enum.any?(legacy_errors, &(&1["code"] == "validation_parameter_violation"))

    # Omitting the compound preflight options for a cross_app graph fails closed.
    # Call SemanticPreflight directly so the test helper cannot backfill them.
    assert {:error, {:semantic_preflight_failed, absent_opt_errors}} =
             SemanticPreflight.validate(graph, profile["semantic_policy"],
               review_profile: "binding",
               rework_max_cycles: 2,
               rework_stop_conditions: [],
               validation_timeout_ms: 900_000
             )

    assert Enum.any?(absent_opt_errors, &(&1["code"] == "validation_parameter_violation"))

    window_pin = HostCrossApp.original_batch_pin()

    for {kind, mutated_value} <- [
          {"removed", :delete},
          {"changed_down", window_pin - 1},
          {"changed_up", window_pin + 1},
          {"zero", 0}
        ] do
      mutated =
        mutate_pinned_params(graph, fn pinned ->
          case mutated_value do
            :delete -> Map.delete(pinned, "max_original_batches_per_window")
            value -> Map.put(pinned, "max_original_batches_per_window", value)
          end
        end)

      assert {:error, {:semantic_preflight_failed, window_errors}} =
               preflight(mutated, profile["semantic_policy"],
                 review_profile: "binding",
                 validation_timeout_ms: 900_000,
                 validation_test_stage_timeout_ms: 900_000,
                 validation_stage_timeout_ms: 900_000
               ),
             "expected preflight failure for #{kind} max_original_batches_per_window"

      assert Enum.any?(window_errors, &(&1["code"] == "validation_parameter_violation"))
    end
  end

  test "adversarial: wrapper pin shape fails closed on action, profile, JSON, and timeout drift",
       ctx do
    assert {:ok, compilation} = compile(plan!(), ctx)
    graph = compiled_graph!(compilation.dot_source)
    assert {:ok, profile} = Profiles.fetch_executable("default")
    expected_timeout = graph.nodes["validate"].attrs["param.timeout"]

    assert :ok = preflight(graph, profile["semantic_policy"], review_profile: "binding")

    mutations = [
      # Wrong wrapper action (underlying name is pin-only).
      {"wrapper_action",
       update_in(graph.nodes["validate"].attrs, &Map.put(&1, "action", "mix_compile"))},
      # Wrong pin profile.
      {"pinned_profile",
       update_in(
         graph.nodes["validate"].attrs,
         &Map.put(&1, "param.pinned_profile_id", "cross_app")
       )},
      # Wrong pin action.
      {"pinned_action",
       update_in(
         graph.nodes["validate"].attrs,
         &Map.put(&1, "param.pinned_action", "coding_cross_app_validate")
       )},
      # Malformed pinned JSON.
      {"malformed_pin_json",
       update_in(
         graph.nodes["validate"].attrs,
         &Map.put(&1, "param.pinned_params_json", "not-json{")
       )},
      # Missing pinned JSON.
      {"missing_pin_json",
       update_in(graph.nodes["validate"].attrs, &Map.delete(&1, "param.pinned_params_json"))},
      # Changed pin timeout.
      {"changed_pin_timeout",
       mutate_pinned_params(graph, fn pinned ->
         Map.put(pinned, "timeout", expected_timeout - 1)
       end)},
      # Extra pin field.
      {"extra_pin_field",
       mutate_pinned_params(graph, fn pinned ->
         Map.put(pinned, "unreviewed", true)
       end)},
      # Missing runtime timeout binding.
      {"missing_runtime_timeout",
       update_in(graph.nodes["validate"].attrs, &Map.delete(&1, "param.timeout"))},
      # Wrong runtime timeout binding.
      {"wrong_runtime_timeout",
       update_in(
         graph.nodes["validate"].attrs,
         &Map.put(&1, "param.timeout", expected_timeout - 1)
       )},
      # Forbidden legacy top-level param.
      {"legacy_extra_param",
       update_in(
         graph.nodes["validate"].attrs,
         &Map.put(&1, "param.warnings_as_errors", true)
       )}
    ]

    for {kind, mutated} <- mutations do
      assert {:error, {:semantic_preflight_failed, errors}} =
               preflight(mutated, profile["semantic_policy"], review_profile: "binding"),
             "expected preflight failure for #{kind}"

      assert Enum.any?(errors, fn err ->
               err["code"] in [
                 "validation_parameter_violation",
                 "action_placement_violation",
                 "forbidden_action",
                 "security_binding_mismatch",
                 "missing_action"
               ] or
                 (is_binary(err["code"]) and
                    (String.contains?(err["code"], "action") or
                       String.contains?(err["code"], "validation") or
                       String.contains?(err["code"], "parameter")))
             end),
             "expected wrapper/pin violation for #{kind}, got: #{inspect(errors)}"
    end
  end

  defp mutate_pinned_params(graph, fun) when is_function(fun, 1) do
    update_in(graph.nodes["validate"].attrs, fn attrs ->
      raw = Map.fetch!(attrs, "param.pinned_params_json")
      {:ok, pinned} = Jason.decode(raw)
      Map.put(attrs, "param.pinned_params_json", Jason.encode!(fun.(pinned)))
    end)
  end

  defp compile(plan, ctx, template_source \\ nil) do
    Compiler.compile(plan,
      template_source: template_source || ctx.template_source,
      action_catalog: ctx.action_catalog
    )
  end

  defp plan!(overrides \\ %{}) do
    attrs =
      Map.merge(
        %{
          "version" => 1,
          "task" => "Implement a focused reviewed change",
          "repo_root" => "/tmp/arbor-coding-plan",
          "worker" => %{"provider" => "grok"}
        },
        overrides
      )

    {:ok, plan} = Plan.new(attrs)
    plan
  end

  defp v2_plan!(checkpoint_policy_or_overrides \\ "design_required")

  defp v2_plan!(checkpoint_policy) when is_binary(checkpoint_policy) do
    v2_plan!(%{"checkpoint_policy" => checkpoint_policy})
  end

  defp v2_plan!(packet_overrides) when is_map(packet_overrides) do
    packet =
      Map.merge(
        %{
          "version" => 1,
          "success_criteria" => ["focused tests pass"],
          "non_goals" => ["execution authority"],
          "constraints" => ["touch only owned files"],
          "architecture_refs" => ["apps/arbor_orchestrator/lib/arbor/orchestrator/coding_plan"],
          "required_evidence" => ["focused test output"],
          "checkpoint_policy" => "design_required"
        },
        packet_overrides
      )

    {:ok, digest} = WorkPacket.digest(packet)

    plan!(%{
      "version" => 2,
      "work_packet" => packet,
      "work_packet_digest" => digest
    })
  end

  defp contract_change_v2_plan!(review_profile) do
    packet = %{
      "version" => 1,
      "success_criteria" => ["focused tests pass"],
      "non_goals" => ["execution authority"],
      "constraints" => ["touch only owned files"],
      "architecture_refs" => ["apps/arbor_orchestrator/lib/arbor/orchestrator/coding_plan"],
      "required_evidence" => ["focused test output"],
      "checkpoint_policy" => "design_required"
    }

    {:ok, digest} = WorkPacket.digest(packet)

    plan!(%{
      "version" => 2,
      "work_packet" => packet,
      "work_packet_digest" => digest,
      "validation_profile" => "contract_change",
      "review_profile" => review_profile
    })
  end

  defp security_plan!(overrides \\ %{}) do
    plan!(
      Map.merge(
        %{
          "validation_profile" => "security_regression",
          "requested_paths" => ["apps/arbor_security/test/security_regression_test.exs"]
        },
        overrides
      )
    )
  end

  defp parse!(source) do
    {:ok, graph} = Parser.parse(source)
    graph
  end

  defp compiled_graph!(source) do
    graph = parse!(source)
    {:ok, compiled} = IRCompiler.compile(graph)
    compiled
  end

  defp preflight(graph, policy, opts) do
    SemanticPreflight.validate(
      graph,
      policy,
      opts
      |> Keyword.put_new_lazy(:checkpoint_design_review_context_json, fn ->
        frozen_design_review_context_json(graph)
      end)
      |> Keyword.put_new(:rework_max_cycles, 2)
      |> Keyword.put_new(:rework_stop_conditions, [])
      |> Keyword.put_new_lazy(:validation_timeout_ms, fn -> validation_timeout_ms(policy) end)
      |> Keyword.put_new_lazy(:validation_test_stage_timeout_ms, fn ->
        validation_static_timeout_ms(policy, "test_stage_timeout")
      end)
      |> Keyword.put_new_lazy(:validation_stage_timeout_ms, fn ->
        validation_static_timeout_ms(policy, "stage_timeout")
      end)
    )
  end

  defp frozen_design_review_context_json(graph) do
    with %{attrs: attrs} <- Map.get(graph.nodes, "freeze_coding_plan_design_review_context_json"),
         value when is_binary(value) <- Map.get(attrs, "expression") do
      value
    else
      _other -> "{}"
    end
  end

  defp validation_timeout_ms(policy) do
    case validation_static_timeout_ms(policy, "timeout") do
      timeout when is_integer(timeout) and timeout > 0 -> timeout
      _other -> default_validation_timeout_ms!()
    end
  end

  defp validation_static_timeout_ms(policy, key) when is_binary(key) do
    profile_id =
      if is_map(policy), do: Map.get(policy, "validation_profile", "default"), else: "default"

    with {:ok, profile} <- Profiles.fetch_executable(profile_id),
         {:ok, program} <-
           ValidationProgram.build(profile["validation_strategy"], plan!().budgets) do
      get_in(program, ["static_parameters", key])
    else
      _other -> nil
    end
  end

  defp default_validation_timeout_ms! do
    {:ok, profile} = Profiles.fetch_executable("default")
    {:ok, program} = ValidationProgram.build(profile["validation_strategy"], plan!().budgets)
    get_in(program, ["static_parameters", "timeout"])
  end

  defp has_edge?(graph, from, to, condition) do
    Enum.any?(graph.edges, fn edge ->
      edge.from == from and edge.to == to and Map.get(edge.attrs, "condition") == condition
    end)
  end

  defp add_edge(graph, from, to, condition) do
    edge = edge(from, to, condition)

    %{graph | edges: [edge | graph.edges], adjacency: %{}, reverse_adjacency: %{}}
  end

  defp edge(from, to, condition) do
    %Arbor.Orchestrator.Graph.Edge{
      from: from,
      to: to,
      attrs: %{"condition" => condition}
    }
  end

  defp add_cloned_node(graph, source_id, node_id) do
    source = Map.fetch!(graph.nodes, source_id)
    node = %{source | id: node_id, label: node_id}
    %{graph | nodes: Map.put(graph.nodes, node_id, node)}
  end

  defp inject_edge(source, existing_edge, injected_edge) do
    replacement = existing_edge <> "\n  " <> injected_edge
    mutated = String.replace(source, existing_edge, replacement, global: false)
    refute mutated == source
    mutated
  end

  defp assert_semantic_error(result, code, kind) do
    assert {:error, {:semantic_preflight_failed, errors}} = result

    assert Enum.any?(errors, fn error ->
             error["code"] == code and error["detail"]["kind"] == kind
           end),
           "expected #{code}/#{kind}, got: #{inspect(errors)}"
  end

  defp assert_preflight_error(graph, profile, code, kind) do
    assert {:error, {:semantic_preflight_failed, errors}} =
             preflight(graph, profile["semantic_policy"], review_profile: "binding")

    assert Enum.any?(errors, fn error ->
             error["code"] == code and error["detail"]["kind"] == kind
           end),
           "expected #{code}/#{kind}, got: #{inspect(errors)}"
  end

  defp assert_preflight_path_violation(graph, profile, violation_type) do
    assert {:error, {:semantic_preflight_failed, errors}} =
             preflight(graph, profile["semantic_policy"], review_profile: "binding")

    assert Enum.any?(errors, fn error ->
             error["code"] == "all_path_violation" and
               error["detail"]["kind"] == "operator_rework_resolution" and
               error["detail"]["violation"]["type"] == violation_type
           end),
           "expected #{violation_type} path violation, got: #{inspect(errors)}"
  end

  defp assert_graph_limit(graph, profile, resource) do
    assert {:error, {:semantic_preflight_failed, errors}} =
             preflight(graph, profile["semantic_policy"], review_profile: "binding")

    assert Enum.any?(errors, fn error ->
             error["code"] == "graph_limit_exceeded" and
               error["detail"]["resource"] == resource
           end),
           "expected #{resource} graph limit, got: #{inspect(errors)}"
  end

  defp edge_target(graph, from, condition) do
    graph.edges
    |> Enum.find(&(&1.from == from and &1.attrs["condition"] == condition))
    |> Map.fetch!(:to)
  end

  defp replace_edge_target(graph, from, to, condition, replacement) do
    edges =
      Enum.map(graph.edges, fn edge ->
        if edge.from == from and edge.to == to and Map.get(edge.attrs, "condition") == condition do
          %{edge | to: replacement}
        else
          edge
        end
      end)

    %{graph | edges: edges, adjacency: %{}, reverse_adjacency: %{}}
  end

  defp replace_edge_condition(graph, from, to, condition, replacement) do
    edges =
      Enum.map(graph.edges, fn edge ->
        if edge.from == from and edge.to == to and Map.get(edge.attrs, "condition") == condition do
          %{edge | attrs: Map.put(edge.attrs, "condition", replacement)}
        else
          edge
        end
      end)

    %{graph | edges: edges, adjacency: %{}, reverse_adjacency: %{}}
  end

  defp inject_string_review_defaults_writer(graph) do
    writer_id = "restore_string_review_defaults"

    graph
    |> add_cloned_node("init_review_defaults", writer_id)
    |> update_in([Access.key!(:nodes), writer_id, Access.key!(:attrs)], fn attrs ->
      Map.put(
        attrs,
        "expression",
        ~s({"review_cycle":"1","finding_ledger":{},"delta_diff":"","delta_files":[],"delta_ranges":{}})
      )
    end)
    |> replace_edge_target("init_review_defaults", "init_finding_ledger", nil, writer_id)
    |> add_edge(writer_id, "init_finding_ledger", nil)
  end

  defp minimal_compiled_graph do
    source = """
    digraph Minimal {
      start [shape=Mdiamond]
      done [shape=Msquare]
      start -> done
    }
    """

    compiled_graph!(source)
  end
end
