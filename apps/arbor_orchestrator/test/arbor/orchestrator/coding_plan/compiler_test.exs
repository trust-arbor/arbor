defmodule Arbor.Orchestrator.CodingPlan.CompilerTest do
  use ExUnit.Case, async: true

  alias Arbor.Contracts.Coding.{CandidateMaterialization, Plan, WorkPacket}

  alias Arbor.Orchestrator.CodingPlan.{
    ActionCatalog,
    Compilation,
    Compiler,
    DeadlineBudget,
    ExecutionManifest,
    Profiles,
    SemanticPreflight,
    ValidationProgram
  }

  alias Arbor.Orchestrator.Dot.Parser
  alias Arbor.Orchestrator.Engine.{Context, Outcome, Router}
  alias Arbor.Orchestrator.Handlers.TransformHandler
  alias Arbor.Orchestrator.IR.Compiler, as: IRCompiler
  alias Arbor.Orchestrator.CodingPlanTestActionCatalog
  alias Arbor.Orchestrator.Viz.DotSerializer

  setup_all do
    template_path =
      Application.app_dir(
        :arbor_orchestrator,
        "priv/pipelines/#{Profiles.template_version()}.dot"
      )

    {:ok, catalog} = ActionCatalog.snapshot(modules: CodingPlanTestActionCatalog.modules())

    %{template_source: File.read!(template_path), action_catalog: catalog}
  end

  test "identical plans compile to byte-identical DOT, hashes, inputs, and manifests", ctx do
    plan = plan!()

    assert {:ok, first} = compile(plan, ctx)
    assert {:ok, second} = compile(plan, ctx)

    assert first.dot_source == second.dot_source
    assert first.graph_hash == second.graph_hash
    assert first.plan_fingerprint == second.plan_fingerprint
    assert first.execution_manifest == second.execution_manifest
    assert first.execution_manifest_digest == second.execution_manifest_digest
    assert first.initial_values == second.initial_values
    assert first.manifest == second.manifest
    assert Compilation.to_map(first) == Compilation.to_map(second)
    assert {:ok, _json} = first |> Compilation.to_map() |> Jason.encode()

    assert first.graph_hash == sha256(first.dot_source)
    assert first.manifest["graph_hash"] == first.graph_hash
    assert first.manifest["execution_manifest"] == first.execution_manifest

    assert first.manifest["execution_manifest_digest"] ==
             first.execution_manifest_digest

    assert first.execution_manifest["graph_hash"] == first.graph_hash

    assert first.execution_manifest["actions"] ==
             Enum.sort_by(first.execution_manifest["actions"], & &1["name"])

    assert first.execution_manifest["handlers"] ==
             Enum.sort_by(first.execution_manifest["handlers"], & &1["handler_type"])

    assert first.manifest["action_names"] == Enum.sort(first.manifest["action_names"])
    assert first.manifest["handler_types"] == Enum.sort(first.manifest["handler_types"])
  end

  test "compiler projections use the canonical coding template version", ctx do
    assert {:ok, compilation} = compile(plan!(), ctx)
    graph = parse!(compilation.dot_source)
    template_version = Profiles.template_version()

    assert compilation.template_version == template_version
    assert graph.attrs["coding_plan_template_version"] == template_version
    assert compilation.initial_values["coding_plan_template_version"] == template_version
    assert compilation.manifest["template_version"] == template_version
  end

  test "canonical template keeps a descriptive commit-subject fallback", ctx do
    attrs = node_attrs(parse!(ctx.template_source), "prep_commit_message")

    assert attrs["type"] == "transform"
    assert attrs["transform"] == "constant"
    assert attrs["output_key"] == "message"
    assert attrs["expression"] == "Reviewed coding change"
    refute ctx.template_source =~ "Coding agent change"
  end

  test "compiler derives a bounded commit subject from the reviewed plan task", ctx do
    long_task = String.duplicate("reviewed task word ", 10)

    long_expected =
      String.duplicate("reviewed task word ", 3) <> "reviewed task"

    cafe_task = "café " <> String.duplicate("é", 40)
    cafe_expected = "café " <> String.duplicate("é", 33)
    rtl_override = "\u202E"
    zero_width_space = "\u200B"

    long_with_format_controls =
      String.duplicate("reviewed task word ", 5) <>
        rtl_override <>
        zero_width_space <>
        String.duplicate("reviewed task word ", 5)

    cases = [
      {"Implement a focused reviewed change", "Implement a focused reviewed change"},
      {"Fix the pipeline\n\nwith extra detail\tnow", "Fix the pipeline with extra detail now"},
      {"Fix\u0001the\u0007pipeline\u001b now", "Fix the pipeline now"},
      {<<1, 2, 7>>, "Reviewed coding change"},
      {long_task, long_expected},
      {"Réparer le pipeline de commit 日本語", "Réparer le pipeline de commit 日本語"},
      {cafe_task, cafe_expected},
      {"Do {value} and {ctx.task} without interpolating",
       "Do {value} and {ctx.task} without interpolating"},
      {"Fix the pipeline" <> rtl_override <> "now", "Fix the pipeline now"},
      {"Fix" <> zero_width_space <> "the pipeline", "Fix the pipeline"},
      {rtl_override <> zero_width_space, "Reviewed coding change"},
      {long_with_format_controls, long_expected}
    ]

    for {task, expected} <- cases do
      assert {:ok, compilation} = compile(plan!(%{"task" => task}), ctx)
      graph = parse!(compilation.dot_source)
      expression = node_attrs(graph, "prep_commit_message")["expression"]

      assert expression == expected
      assert String.valid?(expression)
      assert byte_size(expression) <= 72
      refute String.contains?(expression, "\n")
      refute String.contains?(expression, rtl_override)
      refute String.contains?(expression, zero_width_space)
      refute expression =~ ~r/[\p{C}]/u
      refute compilation.dot_source =~ "Coding agent change"

      assert run_transform(graph, "prep_commit_message", %{"task" => "HACKED from context"}) ==
               expected
    end

    assert byte_size(long_expected) == 70
    assert byte_size(cafe_expected) == 72
    assert String.valid?(cafe_expected)
  end

  test "compiler validate nodes equal the canonical validation program projection", ctx do
    template_validate = node_attrs(parse!(ctx.template_source), "validate")

    cases = [
      {"default", %{}},
      {"cross_app", %{"validation_profile" => "cross_app"}},
      {"security_regression",
       %{
         "validation_profile" => "security_regression",
         "requested_paths" => [
           "apps/arbor_security/test/security_regression_test.exs"
         ]
       }}
    ]

    for {profile_id, overrides} <- cases do
      plan = plan!(overrides)
      assert {:ok, profile} = Profiles.fetch_executable(profile_id)

      assert {:ok, program} =
               ValidationProgram.build(profile["validation_strategy"], plan.budgets)

      assert {:ok, expected_attrs} =
               ValidationProgram.project_onto(program, template_validate)

      assert {:ok, compilation} = compile(plan, ctx)
      assert node_attrs(parse!(compilation.dot_source), "validate") == expected_attrs

      assert compilation.initial_values["coding_plan_validation_program"] == program
    end
  end

  test "compilation validation rejects missing or plan-divergent validation descriptors", ctx do
    plan = plan!()
    assert {:ok, compilation} = compile(plan, ctx)

    missing = %{
      compilation
      | initial_values: Map.delete(compilation.initial_values, "coding_plan_validation_program")
    }

    assert {:error, {:invalid_compilation_field, "initial_values"}} =
             Compilation.validate(missing, plan)

    divergent_values =
      put_in(
        compilation.initial_values,
        ["coding_plan_validation_program", "static_parameters", "timeout"],
        1
      )

    assert :ok =
             ValidationProgram.validate(divergent_values["coding_plan_validation_program"])

    graph = parse!(compilation.dot_source)

    validate_node = Map.fetch!(graph.nodes, "validate")
    validate_node = %{validate_node | attrs: Map.put(validate_node.attrs, "param.timeout", 1)}
    graph = %{graph | nodes: Map.put(graph.nodes, "validate", validate_node)}
    dot_source = DotSerializer.serialize(graph)
    graph_hash = sha256(dot_source)

    assert {:ok, compiled_graph} = IRCompiler.compile(parse!(dot_source))

    assert {:ok, {execution_manifest, execution_manifest_digest}} =
             ExecutionManifest.build(compiled_graph, ctx.action_catalog, graph_hash)

    manifest =
      compilation.manifest
      |> Map.put("graph_hash", graph_hash)
      |> Map.put("execution_manifest", execution_manifest)
      |> Map.put("execution_manifest_digest", execution_manifest_digest)

    divergent = %{
      compilation
      | dot_source: dot_source,
        graph_hash: graph_hash,
        execution_manifest: execution_manifest,
        execution_manifest_digest: execution_manifest_digest,
        initial_values: divergent_values,
        manifest: manifest
    }

    assert :ok =
             ExecutionManifest.validate(execution_manifest, execution_manifest_digest, graph_hash)

    assert {:error, {:compilation_field_mismatch, "initial_values"}} =
             Compilation.validate(divergent, plan)
  end

  test "version 2 binds the canonical work packet and checkpoint policy in initial context",
       ctx do
    for {plan, checkpoint_policy} <- [
          {v2_plan!(), "direct"},
          {v2_plan!(%{
             "task_class" => "security_regression",
             "validation_profile" => "security_regression",
             "requested_paths" => ["apps/arbor_shell/test/shell_security_test.exs"],
             "checkpoint_policy" => "design_required"
           }), "design_required"}
        ] do
      assert {:ok, compilation} = compile(plan, ctx)

      assert compilation.initial_values["coding_plan_work_packet"] == plan.work_packet
      assert compilation.initial_values["coding_plan_checkpoint_policy"] == checkpoint_policy
      assert compilation.initial_values["packet_constraints"] == plan.work_packet["constraints"]

      assert compilation.initial_values["packet_success_criteria"] ==
               plan.work_packet["success_criteria"]

      refute Map.has_key?(compilation.initial_values, "coding_plan_design_gate")
      refute Map.has_key?(compilation.initial_values, "design_council_run_id")
      assert {:ok, ^compilation} = Compilation.validate(compilation, plan)
    end
  end

  test "version 2 binds the validated work packet digest in graph, inputs, and manifest", ctx do
    plan = v2_plan!()

    assert {:ok, compilation} = compile(plan, ctx)
    graph = parse!(compilation.dot_source)
    digest = plan.work_packet_digest

    assert graph.attrs["coding_plan_work_packet_digest"] == digest
    assert compilation.initial_values["coding_plan_work_packet_digest"] == digest
    assert compilation.manifest["work_packet_digest"] == digest
    assert {:ok, ^compilation} = Compilation.validate(compilation, plan)
  end

  test "URI-shaped work-packet text survives compile parse and strict canonical DOT", ctx do
    packet = %{
      "version" => 1,
      "success_criteria" => [
        "preserve https://example.com/docs/coding-plan#work-packet in frozen packet JSON",
        "focused tests pass"
      ],
      "non_goals" => ["execution authority"],
      "constraints" => [
        "do not truncate URI text containing // or /* sequences",
        "retain http://localhost:4000/health and apps/**/*.{ex,exs} /* not a comment */"
      ],
      "architecture_refs" => [
        "docs/arbor/CODING_TASK_DISPATCH.md",
        "apps/arbor_orchestrator/lib/arbor/orchestrator/dot/parser.ex"
      ],
      "required_evidence" => [
        "expression retains arbor://action/coding/review/submit and https:// references verbatim"
      ],
      "checkpoint_policy" => "direct"
    }

    {:ok, digest} = WorkPacket.digest(packet)

    plan =
      plan!(%{
        "version" => 2,
        "work_packet" => packet,
        "work_packet_digest" => digest
      })

    assert {:ok, packet_json} = WorkPacket.canonical_bytes(plan.work_packet)
    assert packet_json =~ "https://example.com"
    assert packet_json =~ "arbor://action/coding/review/submit"
    assert packet_json =~ "/* not a comment */"

    # Compile re-parses generated DOT and enforces DotSerializer round-trip
    # equality (`:generated_dot_not_canonical` on drift). URI markers in the
    # frozen packet expression must not be mistaken for comments.
    assert {:ok, compilation} = compile(plan, ctx)
    graph = parse!(compilation.dot_source)

    frozen = node_attrs(graph, "freeze_coding_plan_work_packet_json")["expression"]
    assert frozen == packet_json
    assert frozen =~ "https://example.com/docs/coding-plan#work-packet"
    assert frozen =~ "http://localhost:4000/health"
    assert frozen =~ "arbor://action/coding/review/submit"
    assert frozen =~ "/* not a comment */"

    assert compilation.initial_values["coding_plan_work_packet"] == plan.work_packet
    assert {:ok, ^compilation} = Compilation.validate(compilation, plan)

    # Strict generated-DOT canonicality: serialize(parse(source)) == source
    assert DotSerializer.serialize(graph) == compilation.dot_source
    assert compilation.graph_hash == sha256(compilation.dot_source)
  end

  test "template stays within reviewed DOT source, node, and edge ceilings", ctx do
    graph = parse!(ctx.template_source)

    assert byte_size(ctx.template_source) == 103_237
    assert map_size(graph.nodes) == 293
    assert length(graph.edges) == 452
    assert byte_size(ctx.template_source) <= 262_144
    # Dormant CrossApp and descriptor routes crossed the historical 256 sentinel;
    # retain reviewed growth headroom while exact inventory remains pinned above.
    assert map_size(graph.nodes) <= 320
    assert length(graph.edges) <= 512
  end

  test "v2 direct prompts bind the frozen packet without opening checkpoints", ctx do
    for plan <- [plan!(), v2_plan!()] do
      assert {:ok, compilation} = compile(plan, ctx)
      graph = parse!(compilation.dot_source)
      packet_json = node_attrs(graph, "freeze_coding_plan_work_packet_json")["expression"]

      assert node_attrs(graph, "init_worker_phase")["expression"] == "implement"

      assert edge_target(graph, "hoist_worker_provider_session_id", nil) ==
               "build_implement_prompt"

      assert edge_target(graph, "freeze_coding_plan_work_packet_json", nil) ==
               "freeze_coding_plan_design_review_context_json"

      assert edge_target(graph, "freeze_coding_plan_design_review_context_json", nil) ==
               "build_design_prompt"

      assert edge_target(
               graph,
               "route_commit_interaction",
               "context.coding_plan_version=2&&context.coding_plan_checkpoint_policy=design_required"
             ) in ["init_design_defaults", "route_worker_phase"]

      checkpoint_seed_targets =
        graph.edges
        |> Enum.filter(fn edge ->
          edge.from == "route_commit_interaction" and
            edge.attrs["condition"] ==
              "context.coding_plan_version=2&&context.coding_plan_checkpoint_policy=design_required"
        end)
        |> Enum.map(& &1.to)
        |> Enum.sort()

      assert checkpoint_seed_targets == ["init_design_defaults", "route_worker_phase"]

      route_commit = Map.fetch!(graph.nodes, "route_commit_interaction")

      context =
        Context.new(%{
          "commit" => %{"interaction_outcome" => ""},
          "coding_plan_checkpoint_policy" =>
            Map.get(compilation.initial_values, "coding_plan_checkpoint_policy"),
          "coding_plan_version" => compilation.initial_values["coding_plan_version"]
        })

      assert {:edge, %{to: "hoist_commit_hash"}} =
               Router.select_next_step(
                 route_commit,
                 %Outcome{status: :success},
                 context,
                 graph
               )

      assert edge_target(graph, "hoist_workspace_fingerprint", nil) ==
               "route_turn_progress"

      refute Enum.any?(graph.edges, fn edge ->
               edge.from == "hoist_workspace_fingerprint" and
                 edge.to == "route_worker_phase"
             end)

      assert node_attrs(graph, "open_design_checkpoint")["action"] ==
               "coding_design_checkpoint_open"

      assert node_attrs(graph, "await_design_checkpoint")["action"] ==
               "coding_design_checkpoint_await"

      assert node_attrs(graph, "parse_design_response")["action"] ==
               "coding_design_envelope_parse"

      if plan.version == 2 do
        assert compilation.initial_values["coding_plan_work_packet_json"] == packet_json

        scope = %{
          "task" => plan.task,
          "worktree_path" => "/tmp/direct-worktree",
          "coding_plan_work_packet_json" => packet_json,
          "coding_plan_design_review_context_json" =>
            compilation.initial_values["coding_plan_design_review_context_json"],
          "validation.feedback_json" => ~s({"errors":["compile failed"]}),
          "review.feedback_json" => ~s({"findings":["scope drift"]}),
          "approval_note" => "Keep the implementation inside the reviewed packet.",
          "approval_request_id" => "irq_direct_validation_rework_1"
        }

        implementation_prompt = run_transform(graph, "build_implement_prompt", scope)
        assert implementation_prompt =~ "IMPLEMENTATION PHASE"
        assert implementation_prompt =~ packet_json
        assert implementation_prompt =~ "/tmp/direct-worktree"

        for {node_id, feedback} <- [
              {"build_validation_rework_prompt", scope["validation.feedback_json"]},
              {"build_review_rework_prompt", scope["review.feedback_json"]},
              {"build_operator_rework_prompt", scope["approval_note"]}
            ] do
          prompt = run_transform(graph, node_id, scope)
          assert prompt =~ packet_json
          assert prompt =~ feedback
          assert prompt =~ "/tmp/direct-worktree"
        end

        validation_rework_prompt =
          run_transform(graph, "build_validation_rework_prompt", scope)

        assert validation_rework_prompt =~ scope["approval_note"]
        assert validation_rework_prompt =~ scope["approval_request_id"]
        assert validation_rework_prompt =~ scope["validation.feedback_json"]
      end
    end
  end

  test "long-plan design-checkpoint timeout mismatch: compiled Open requests action max not interaction_wait",
       ctx do
    # Availability regression for long coding plans: interaction_wait stays at
    # full wall capacity while Open's requested timeout is the action-owned
    # maximum so DeadlineBudget clamps to an admitted value.
    wall_ms = 5_400_000
    interaction_wait_ms = 5_400_000
    reserve_ms = 1_110_000
    design_max = Arbor.Actions.Host.Review.coding_design_checkpoint_max_timeout_ms()
    now = System.system_time(:millisecond)

    plan =
      v2_plan!(%{
        "checkpoint_policy" => "design_required",
        "budgets" => %{"wall_clock_ms" => wall_ms}
      })

    assert {:ok, compilation} = compile(plan, ctx)
    open = node_attrs(parse!(compilation.dot_source), "open_design_checkpoint")

    assert open["param.timeout"] == design_max
    assert open["timeout_budget.cap_key"] == "coding_budget.interaction_wait_ms"
    assert open["timeout_budget.reserve_key"] == "coding_budget.worker_completion_reserve_ms"
    assert open["timeout_budget.deadline_key"] == "session.run_deadline_unix_ms"
    assert open["timeout_budget.param"] == "timeout"

    requested = open["param.timeout"]
    assert is_integer(requested) and requested > 0

    assert {:ok, effective} =
             DeadlineBudget.cap(
               min(requested, interaction_wait_ms),
               now + wall_ms,
               reserve_ms,
               now
             )

    assert interaction_wait_ms == 5_400_000
    assert effective == design_max
    assert effective == 3_600_000

    assert Arbor.Actions.Coding.DesignCheckpoint.timeout(%{}, %{"timeout" => effective}) ==
             {:ok, 3_600_000}
  end

  test "design-required task size is preflighted before checkpoint execution", ctx do
    max_bytes = Arbor.Actions.Host.Review.coding_design_checkpoint_max_task_bytes()
    oversized_task = String.duplicate("x", max_bytes + 1)

    design_required =
      v2_plan!(%{
        "checkpoint_policy" => "design_required",
        "task" => oversized_task
      })

    assert {:error,
            {:design_checkpoint_task_too_large,
             %{"actual_bytes" => actual_bytes, "max_bytes" => ^max_bytes}}} =
             compile(design_required, ctx)

    assert actual_bytes == max_bytes + 1

    direct = v2_plan!(%{"task" => oversized_task})
    assert {:ok, _compilation} = compile(direct, ctx)
  end

  test "design-required plans activate exact checkpoint topology and canonical prompts", ctx do
    plan =
      v2_plan!(%{
        "checkpoint_policy" => "design_required",
        "budgets" => %{"wall_clock_ms" => 28_800_000}
      })

    assert {:ok, packet_json} = WorkPacket.canonical_bytes(plan.work_packet)
    assert {:ok, compilation} = compile(plan, ctx)
    graph = parse!(compilation.dot_source)

    design_review_context_json =
      compilation.initial_values["coding_plan_design_review_context_json"]

    design_review_context = Jason.decode!(design_review_context_json)

    assert design_review_context["budgets"]["wall_clock_ms"] == 28_800_000
    assert design_review_context["plan_fingerprint"] == compilation.plan_fingerprint
    assert design_review_context["work_packet_digest"] == plan.work_packet_digest
    refute Map.has_key?(design_review_context, "task")
    refute Map.has_key?(design_review_context, "repo_root")

    assert node_attrs(graph, "init_worker_phase")["expression"] == "design"

    assert node_attrs(graph, "init_design_defaults")["expression"] ==
             ~s({"design_attempt":1,"design_envelope_retry_count":0})

    assert node_attrs(graph, "freeze_coding_plan_work_packet_json")["expression"] == packet_json

    assert node_attrs(graph, "freeze_coding_plan_design_review_context_json")["expression"] ==
             design_review_context_json

    assert edge_target(graph, "hoist_worker_provider_session_id", nil) == "init_design_defaults"
    assert edge_target(graph, "hoist_workspace_fingerprint", nil) == "route_worker_phase"

    refute Enum.any?(graph.edges, fn edge ->
             edge.attrs["condition"] ==
               "context.coding_plan_version=2&&context.coding_plan_checkpoint_policy=design_required" and
               edge.to in ["init_design_defaults", "route_worker_phase"]
           end)

    open = node_attrs(graph, "open_design_checkpoint")
    await = node_attrs(graph, "await_design_checkpoint")
    parser = node_attrs(graph, "parse_design_response")

    assert parser == %{
             "type" => "exec",
             "target" => "action",
             "action" => "coding_design_envelope_parse",
             "context_keys" => "worker_msg.text",
             "output_prefix" => "design_response",
             "max_retries" => "0"
           }

    assert edge_target(graph, "parse_design_response", "outcome=fail") ==
             "check_design_envelope_retry_budget"

    assert edge_target(
             graph,
             "check_design_envelope_retry_budget",
             "context.design_envelope_retry_count<1"
           ) == "inc_design_envelope_retry_count"

    assert edge_target(
             graph,
             "check_design_envelope_retry_budget",
             "context.design_envelope_retry_count>=1"
           ) == "error_design_response_invalid"

    assert edge_target(graph, "inc_design_attempt", nil) ==
             "reset_design_envelope_retry_count"

    for attrs <- [open, await] do
      assert attrs["context_keys"] =~ "session.task_id,task"
      assert attrs["context_keys"] =~ "plan_fingerprint,coding_plan_fingerprint"
      refute Map.has_key?(attrs, "param.task")
      refute Map.has_key?(attrs, "param.plan_fingerprint")
      refute Map.has_key?(attrs, "param.coding_plan_fingerprint")
    end

    assert open["context_keys"] ==
             "work_packet,packet_digest,session.task_id,task,plan_fingerprint," <>
               "coding_plan_fingerprint,workspace_id,worker_session_id," <>
               "worker_provider_session_id,design_attempt,design_artifact,design_digest," <>
               "session.run_deadline_unix_ms"

    assert node_attrs(graph, "capture_design_artifact")["action"] ==
             "coding_design_artifact_capture"

    assert node_attrs(graph, "load_design_artifact")["action"] ==
             "coding_design_artifact_load"

    assert node_attrs(graph, "hoist_accepted_design")["source_key"] ==
             "design_artifact_load.design"

    assert open["param.timeout"] ==
             Arbor.Actions.Host.Review.coding_design_checkpoint_max_timeout_ms()

    assert open["timeout_budget.cap_key"] == "coding_budget.interaction_wait_ms"

    assert await["context_keys"] ==
             "request_id,design_checkpoint_open.operation_id," <>
               "design_checkpoint_open.owner_deadline_unix_ms,design_checkpoint_open.evidence," <>
               open["context_keys"]

    refute Map.has_key?(graph.nodes, "route_design_gate")
    refute Map.has_key?(graph.nodes, "council_review_design")
    refute Map.has_key?(compilation.initial_values, "coding_plan_design_gate")
    refute Map.has_key?(compilation.initial_values, "design_council_run_id")
    assert edge_target(graph, "prep_checkpoint_plan_fingerprint", nil) == "open_design_checkpoint"

    refute Map.has_key?(await, "param.timeout")

    refute Map.has_key?(
             node_attrs(graph, "open_recovery_worker"),
             "param.fallback_to_fresh_on_resume_unavailable"
           )

    design_prompt =
      run_transform(
        graph,
        "build_design_prompt",
        %{
          "task" => plan.task,
          "coding_plan_work_packet_json" => packet_json,
          "coding_plan_design_review_context_json" => design_review_context_json
        }
      )

    assert design_prompt =~ packet_json
    assert design_prompt =~ design_review_context_json
    assert design_prompt =~ ~s("wall_clock_ms":28800000)
    assert design_prompt =~ "MUST NOT edit"
    assert design_prompt =~ "MUST NOT create commits"
    refute design_prompt =~ "12,000 UTF-8 bytes"
    assert design_prompt =~ "hard admission limit"

    assert design_prompt =~
             "hard admission limit is #{Arbor.Actions.Host.Review.coding_design_max_bytes()} bytes"

    assert design_prompt =~ "exactly one string field"
    assert design_prompt =~ ~s({"design":)
    assert design_prompt =~ "Arbor computes the digest after admission"
    refute node_attrs(graph, "build_design_prompt")["expression"] =~ "design_digest"

    repair_prompt =
      run_transform(
        graph,
        "build_design_envelope_repair_prompt",
        %{
          "task" => plan.task,
          "coding_plan_work_packet_json" => packet_json,
          "coding_plan_design_review_context_json" => design_review_context_json,
          "design_attempt" => 1
        }
      )

    assert repair_prompt =~ "DESIGN ENVELOPE REPAIR ONLY"
    assert repair_prompt =~ packet_json
    assert repair_prompt =~ "Design attempt: 1"
    assert repair_prompt =~ "condense an oversized design"
    refute repair_prompt =~ "12,000 UTF-8 bytes"
    assert repair_prompt =~ "hard admission limit"

    assert repair_prompt =~
             "hard admission limit is #{Arbor.Actions.Host.Review.coding_design_max_bytes()} bytes"

    assert repair_prompt =~ "exactly one string field"
    assert repair_prompt =~ ~s({"design":)
    assert repair_prompt =~ "Arbor computes the digest after admission"

    refute node_attrs(graph, "build_design_envelope_repair_prompt")["expression"] =~
             "design_digest"

    assert repair_prompt =~ "MUST NOT edit"
    assert repair_prompt =~ "MUST NOT create commits"

    rework_expression = node_attrs(graph, "build_design_rework_prompt")["expression"]
    assert rework_expression =~ "DESIGN REWORK PHASE ONLY"
    refute rework_expression =~ "12,000 UTF-8 bytes"
    assert rework_expression =~ "hard admission limit"

    assert rework_expression =~
             "hard admission limit is #{Arbor.Actions.Host.Review.coding_design_max_bytes()} bytes"

    assert rework_expression =~ "exactly one string field"
    assert rework_expression =~ ~s({"design":)
    assert rework_expression =~ "Arbor computes the digest after admission"
    refute rework_expression =~ "design_digest"

    implementation_prompt =
      run_transform(
        graph,
        "build_implement_prompt",
        %{
          "task" => plan.task,
          "worktree_path" => "/tmp/worktree",
          "coding_plan_work_packet_json" => packet_json,
          "coding_plan_design_review_context_json" => design_review_context_json,
          "accepted_design" => "Use the existing compiler rewrite pattern.",
          "accepted_design_digest" => "sha256:" <> String.duplicate("a", 64),
          "accepted_design_request_id" => "coding-design:" <> String.duplicate("b", 64),
          "accepted_design_evidence_json" => ~s({"approved":true})
        }
      )

    assert implementation_prompt =~ packet_json
    assert implementation_prompt =~ design_review_context_json
    assert implementation_prompt =~ "Use the existing compiler rewrite pattern."
    assert implementation_prompt =~ "IMPLEMENTATION PHASE"

    scope = %{
      "task" => plan.task,
      "coding_plan_work_packet_json" => packet_json,
      "coding_plan_design_review_context_json" => design_review_context_json,
      "accepted_design" => "Use the existing compiler rewrite pattern.",
      "accepted_design_digest" => "sha256:" <> String.duplicate("a", 64),
      "accepted_design_request_id" => "coding-design:" <> String.duplicate("b", 64),
      "accepted_design_evidence_json" => ~s({"approved":true}),
      "validation.feedback_json" => ~s({"errors":["compile failed"]}),
      "review.feedback_json" => ~s({"findings":["scope drift"]}),
      "approval_note" => "Keep the implementation inside the approved scope.",
      "approval_request_id" => "irq_design_validation_rework_1"
    }

    for {node_id, feedback} <- [
          {"build_validation_rework_prompt", scope["validation.feedback_json"]},
          {"build_review_rework_prompt", scope["review.feedback_json"]},
          {"build_operator_rework_prompt", scope["approval_note"]}
        ] do
      prompt = run_transform(graph, node_id, scope)

      assert prompt =~ packet_json
      assert prompt =~ design_review_context_json
      assert prompt =~ scope["accepted_design"]
      assert prompt =~ scope["accepted_design_digest"]
      assert prompt =~ scope["accepted_design_request_id"]
      assert prompt =~ scope["accepted_design_evidence_json"]
      assert prompt =~ feedback
    end

    validation_rework_prompt = run_transform(graph, "build_validation_rework_prompt", scope)
    assert validation_rework_prompt =~ scope["approval_note"]
    assert validation_rework_prompt =~ scope["approval_request_id"]
    assert validation_rework_prompt =~ scope["validation.feedback_json"]
  end

  test "design-required security validation rework retains approved scope after profile rewrite",
       ctx do
    plan =
      v2_plan!(%{
        "checkpoint_policy" => "design_required",
        "task_class" => "security_regression",
        "validation_profile" => "security_regression",
        "requested_paths" => ["apps/arbor_shell/test/shell_security_test.exs"]
      })

    assert {:ok, packet_json} = WorkPacket.canonical_bytes(plan.work_packet)
    assert {:ok, compilation} = compile(plan, ctx)
    graph = parse!(compilation.dot_source)
    expression = node_attrs(graph, "build_validation_rework_prompt")["expression"]

    assert expression =~ "SECURITY REGRESSION VALIDATION REWORK"
    assert expression =~ "{ctx.validation.feedback_json}"
    assert expression =~ "{ctx.approval_note}"
    assert expression =~ "{ctx.approval_request_id}"
    assert expression =~ "{ctx.coding_plan_work_packet_json}"
    assert expression =~ "{ctx.accepted_design}"
    assert expression =~ "{ctx.accepted_design_digest}"
    assert expression =~ "{ctx.accepted_design_request_id}"
    assert expression =~ "{ctx.accepted_design_evidence_json}"
    assert node_attrs(graph, "freeze_coding_plan_work_packet_json")["expression"] == packet_json

    scope = %{
      "task" => plan.task,
      "coding_plan_work_packet_json" => packet_json,
      "accepted_design" => "Keep the security regression in the approved design.",
      "accepted_design_digest" => "sha256:" <> String.duplicate("c", 64),
      "accepted_design_request_id" => "coding-design:" <> String.duplicate("d", 64),
      "accepted_design_evidence_json" => ~s({"approved":true}),
      "validation.feedback_json" => ~s({"errors":["security assertion failed"]}),
      "approval_note" => "fix the failing security assertion",
      "approval_request_id" => "irq_security_design_validation_rework_1"
    }

    prompt = run_transform(graph, "build_validation_rework_prompt", scope)
    assert prompt =~ scope["validation.feedback_json"]
    assert prompt =~ scope["approval_note"]
    assert prompt =~ scope["approval_request_id"]
  end

  test "design attempt is derived as a JSON integer and increments numerically", ctx do
    plan = v2_plan!(%{"checkpoint_policy" => "design_required"})
    assert {:ok, compilation} = compile(plan, ctx)
    graph = parse!(compilation.dot_source)

    defaults = run_transform(graph, "init_design_defaults", %{})
    assert defaults == ~s({"design_attempt":1,"design_envelope_retry_count":0})

    attempt = run_transform(graph, "init_design_attempt", %{"design_defaults" => defaults})
    assert attempt === 1

    retry_count =
      run_transform(graph, "init_design_envelope_retry_count", %{"design_defaults" => defaults})

    assert retry_count === 0

    next_attempt = run_transform(graph, "inc_design_attempt", %{"design_attempt" => attempt})
    assert next_attempt === 2

    retry_count =
      run_transform(graph, "inc_design_envelope_retry_count", %{
        "design_envelope_retry_count" => retry_count
      })

    assert retry_count === 1

    reset_retry_count =
      run_transform(graph, "reset_design_envelope_retry_count", %{
        "design_defaults" => defaults
      })

    assert reset_retry_count === 0
  end

  test "direct and operator plans ignore absent and local_merge integration for compilation output",
       ctx do
    direct = v2_plan!()
    direct_local_merge = v2_plan!(%{"integration" => %{"mode" => "local_merge"}})

    operator =
      v2_plan!(%{"checkpoint_policy" => "design_required", "design_gate" => "operator"})

    operator_local_merge =
      v2_plan!(%{
        "checkpoint_policy" => "design_required",
        "design_gate" => "operator",
        "integration" => %{"mode" => "local_merge"}
      })

    pre_change_catalog = pre_change_action_catalog()

    assert {:ok, direct_compilation} =
             compile_with_catalog(direct, ctx, ctx.template_source, pre_change_catalog)

    assert {:ok, direct_local_merge_compilation} =
             compile_with_catalog(
               direct_local_merge,
               ctx,
               ctx.template_source,
               pre_change_catalog
             )

    assert {:ok, operator_compilation} =
             compile_with_catalog(operator, ctx, ctx.template_source, pre_change_catalog)

    assert {:ok, operator_local_merge_compilation} =
             compile_with_catalog(
               operator_local_merge,
               ctx,
               ctx.template_source,
               pre_change_catalog
             )

    assert graph_and_inputs_fixture(direct_compilation) ==
             graph_and_inputs_fixture(
               pre_change_compilation_fixture("pre_change_direct_compilation.json")
             )

    assert graph_and_inputs_fixture(direct_local_merge_compilation) ==
             graph_and_inputs_fixture(
               pre_change_compilation_fixture("pre_change_direct_compilation.json")
             )

    assert graph_and_inputs_fixture(operator_compilation) ==
             graph_and_inputs_fixture(
               pre_change_compilation_fixture("pre_change_operator_compilation.json")
             )

    assert graph_and_inputs_fixture(operator_local_merge_compilation) ==
             graph_and_inputs_fixture(
               pre_change_compilation_fixture("pre_change_operator_compilation.json")
             )

    assert serialized_compilation_fixture(direct_compilation) ==
             serialized_compilation_fixture(direct_local_merge_compilation)

    assert serialized_compilation_fixture(operator_compilation) ==
             serialized_compilation_fixture(operator_local_merge_compilation)
  end

  test "direct and operator design_gate graphs stay byte-identical and omit council bindings",
       ctx do
    direct = v2_plan!()
    absent = v2_plan!(%{"checkpoint_policy" => "design_required"})
    operator = v2_plan!(%{"checkpoint_policy" => "design_required", "design_gate" => "operator"})
    council = v2_plan!(%{"checkpoint_policy" => "design_required", "design_gate" => "council"})

    then_operator =
      v2_plan!(%{
        "checkpoint_policy" => "design_required",
        "design_gate" => "council_then_operator"
      })

    pre_change_catalog = pre_change_action_catalog()

    assert {:ok, direct_compilation} =
             compile_with_catalog(direct, ctx, ctx.template_source, pre_change_catalog)

    assert {:ok, absent_compilation} =
             compile_with_catalog(absent, ctx, ctx.template_source, pre_change_catalog)

    assert {:ok, operator_compilation} =
             compile_with_catalog(operator, ctx, ctx.template_source, pre_change_catalog)

    assert {:ok, council_compilation} = compile(council, ctx)
    assert {:ok, then_operator_compilation} = compile(then_operator, ctx)

    assert {:ok, direct_with_council_gate} =
             compile_with_catalog(
               v2_plan!(%{"design_gate" => "council"}),
               ctx,
               ctx.template_source,
               pre_change_catalog
             )

    if System.get_env("WRITE_PRE_CHANGE_FIXTURES") == "1" do
      write_pre_change_compilation_fixture(
        "pre_change_direct_compilation.json",
        serialized_compilation_fixture(direct_compilation)
      )

      write_pre_change_compilation_fixture(
        "pre_change_operator_compilation.json",
        serialized_compilation_fixture(operator_compilation)
      )
    end

    assert graph_and_inputs_fixture(direct_compilation) ==
             graph_and_inputs_fixture(
               pre_change_compilation_fixture("pre_change_direct_compilation.json")
             )

    assert graph_and_inputs_fixture(operator_compilation) ==
             graph_and_inputs_fixture(
               pre_change_compilation_fixture("pre_change_operator_compilation.json")
             )

    assert serialized_compilation_fixture(absent_compilation) ==
             serialized_compilation_fixture(operator_compilation)

    assert serialized_compilation_fixture(direct_with_council_gate) ==
             serialized_compilation_fixture(direct_compilation)

    refute serialized_compilation_fixture(absent_compilation) ==
             serialized_compilation_fixture(council_compilation)

    for compilation <- [direct_compilation, absent_compilation, operator_compilation] do
      refute Map.has_key?(compilation.initial_values, "coding_plan_design_gate")
      refute Map.has_key?(compilation.initial_values, "design_council_run_id")
    end

    absent_graph = parse!(absent_compilation.dot_source)
    operator_graph = parse!(operator_compilation.dot_source)
    assert absent_compilation.dot_source == operator_compilation.dot_source
    assert Map.keys(absent_graph.nodes) == Map.keys(operator_graph.nodes)
    refute Map.has_key?(absent_graph.nodes, "council_review_design")
    refute Map.has_key?(absent_graph.nodes, "route_design_gate")

    assert edge_target(absent_graph, "prep_checkpoint_plan_fingerprint", nil) ==
             "open_design_checkpoint"

    council_graph = parse!(council_compilation.dot_source)
    then_graph = parse!(then_operator_compilation.dot_source)

    assert council_compilation.initial_values["coding_plan_design_gate"] == "council"

    assert then_operator_compilation.initial_values["coding_plan_design_gate"] ==
             "council_then_operator"

    refute Map.has_key?(council_compilation.initial_values, "design_council_run_id")
    refute Map.has_key?(then_operator_compilation.initial_values, "design_council_run_id")
    assert Map.has_key?(council_graph.nodes, "council_review_design")
    assert Map.has_key?(then_graph.nodes, "council_review_design")

    assert edge_target(council_graph, "prep_checkpoint_plan_fingerprint", nil) ==
             "route_design_gate"

    assert edge_target(
             council_graph,
             "route_design_council_outcome",
             "context.coding_plan_design_gate=council&&context.design_checkpoint.checkpoint_outcome=approve"
           ) == "load_design_artifact"

    assert edge_target(
             then_graph,
             "route_design_council_outcome",
             "context.coding_plan_design_gate=council_then_operator&&context.design_checkpoint.checkpoint_outcome=approve"
           ) == "hoist_design_council_run_id"

    open_keys = node_attrs(absent_graph, "open_design_checkpoint")["context_keys"]
    await_keys = node_attrs(absent_graph, "await_design_checkpoint")["context_keys"]
    refute open_keys =~ "design_council_run_id"
    refute await_keys =~ "design_council_run_id"

    assert node_attrs(then_graph, "open_design_checkpoint")["context_keys"] ==
             open_keys <> ",design_council_run_id"

    assert node_attrs(then_graph, "await_design_checkpoint")["context_keys"] ==
             await_keys <> ",design_council_run_id"

    assert node_attrs(council_graph, "open_design_checkpoint")["context_keys"] == open_keys
  end

  test "design checkpoint outcomes route approve, rework, deny, timeout, and exhaustion", ctx do
    plan =
      v2_plan!(%{
        "checkpoint_policy" => "design_required",
        "rework" => %{"max_cycles" => 1}
      })

    assert {:ok, compilation} = compile(plan, ctx)
    graph = parse!(compilation.dot_source)

    assert edge_target(
             graph,
             "route_design_checkpoint_outcome",
             "context.design_checkpoint.checkpoint_outcome=approve"
           ) == "load_design_artifact"

    assert edge_target(graph, "load_design_artifact", "outcome=success") ==
             "hoist_accepted_design_evidence"

    assert edge_target(
             graph,
             "route_design_checkpoint_outcome",
             "context.design_checkpoint.checkpoint_outcome=rework"
           ) == "hoist_design_decision_request_id"

    assert edge_target(
             graph,
             "route_design_checkpoint_outcome",
             "context.design_checkpoint.checkpoint_outcome=deny"
           ) == "hoist_design_decision_request_id"

    assert edge_target(
             graph,
             "route_design_checkpoint_outcome",
             "context.design_checkpoint.checkpoint_outcome=timeout"
           ) == "error_design_checkpoint_timeout"

    assert edge_target(
             graph,
             "check_design_rework_total_budget",
             "context.design_rework_count>=1"
           ) == "mark_design_rework_exhausted_error"

    assert edge_target(
             graph,
             "check_design_rework_total_budget",
             "context.design_rework_count<1"
           ) == "inc_design_rework_count"

    assert edge_target(graph, "mark_implementation_phase", nil) == "build_implement_prompt"
    assert edge_target(graph, "build_implement_prompt", nil) == "capture_pre_turn_workspace"
    assert edge_target(graph, "build_design_rework_prompt", nil) == "capture_pre_turn_workspace"

    assert edge_target(graph, "mark_design_rework_exhausted_error", nil) ==
             "status_design_rework_exhausted"

    assert graph.nodes["status_design_rework_exhausted"]

    assert node_attrs(graph, "status_design_rework_exhausted")["expression"] ==
             "design_rework_exhausted"

    assert node_attrs(graph, "status_design_rework_exhausted")["output_key"] == "status"
    assert graph.nodes["status_rework_exhausted"]
  end

  test "version 2 compilation rejects missing or tampered packet bindings", ctx do
    plan = v2_plan!()
    assert {:ok, compilation} = compile(plan, ctx)

    tampered_packet =
      put_in(
        compilation.initial_values,
        ["coding_plan_work_packet", "success_criteria"],
        ["tampered"]
      )

    assert {:error, {:compilation_field_mismatch, "initial_values"}} =
             Compilation.validate(%{compilation | initial_values: tampered_packet}, plan)

    tampered_policy =
      Map.put(compilation.initial_values, "coding_plan_checkpoint_policy", "design_required")

    assert {:error, {:compilation_field_mismatch, "initial_values"}} =
             Compilation.validate(%{compilation | initial_values: tampered_policy}, plan)

    tampered_packet_json =
      Map.put(compilation.initial_values, "coding_plan_work_packet_json", ~s({"tampered":true}))

    assert {:error, {:compilation_field_mismatch, "initial_values"}} =
             Compilation.validate(%{compilation | initial_values: tampered_packet_json}, plan)

    missing_packet = Map.delete(compilation.initial_values, "coding_plan_work_packet")

    assert {:error, {:compilation_field_mismatch, "initial_values"}} =
             Compilation.validate(%{compilation | initial_values: missing_packet}, plan)

    missing_packet_json =
      Map.delete(compilation.initial_values, "coding_plan_work_packet_json")

    assert {:error, {:compilation_field_mismatch, "initial_values"}} =
             Compilation.validate(%{compilation | initial_values: missing_packet_json}, plan)

    missing_policy = Map.delete(compilation.initial_values, "coding_plan_checkpoint_policy")

    assert {:error, {:compilation_field_mismatch, "initial_values"}} =
             Compilation.validate(%{compilation | initial_values: missing_policy}, plan)

    extra_binding = Map.put(compilation.initial_values, "coding_plan_unreviewed_scope", %{})

    assert {:error, {:compilation_field_mismatch, "initial_values"}} =
             Compilation.validate(%{compilation | initial_values: extra_binding}, plan)

    missing_initial = %{
      compilation
      | initial_values: Map.delete(compilation.initial_values, "coding_plan_work_packet_digest")
    }

    assert {:error, {:compilation_field_mismatch, "initial_values"}} =
             Compilation.validate(missing_initial, plan)

    tampered_manifest = %{
      compilation
      | manifest:
          Map.put(
            compilation.manifest,
            "work_packet_digest",
            "sha256:" <> String.duplicate("0", 64)
          )
    }

    assert {:error, {:compilation_field_mismatch, "manifest.work_packet_digest"}} =
             Compilation.validate(tampered_manifest, plan)

    missing_graph =
      update_graph_attrs(compilation, &Map.delete(&1, "coding_plan_work_packet_digest"))

    assert {:error, {:compilation_field_mismatch, "dot_source.coding_plan_work_packet_digest"}} =
             Compilation.validate(missing_graph, plan)

    tampered_graph =
      update_graph_attrs(compilation, fn attrs ->
        Map.put(attrs, "coding_plan_work_packet_digest", "sha256:" <> String.duplicate("0", 64))
      end)

    assert {:error, {:compilation_field_mismatch, "dot_source.coding_plan_work_packet_digest"}} =
             Compilation.validate(tampered_graph, plan)
  end

  test "version 1 omits and rejects version 2 packet bindings", ctx do
    plan = plan!()
    assert {:ok, compilation} = compile(plan, ctx)
    graph = parse!(compilation.dot_source)

    refute Map.has_key?(graph.attrs, "coding_plan_work_packet_digest")
    refute Map.has_key?(compilation.initial_values, "coding_plan_work_packet")
    refute Map.has_key?(compilation.initial_values, "coding_plan_work_packet_json")
    refute Map.has_key?(compilation.initial_values, "coding_plan_checkpoint_policy")
    refute Map.has_key?(compilation.initial_values, "packet_constraints")
    refute Map.has_key?(compilation.initial_values, "packet_success_criteria")
    refute Map.has_key?(compilation.initial_values, "coding_plan_work_packet_digest")
    refute Map.has_key?(compilation.manifest, "work_packet_digest")
    assert {:ok, ^compilation} = Compilation.validate(compilation, plan)

    extra_manifest =
      %{
        compilation
        | manifest:
            Map.put(
              compilation.manifest,
              "work_packet_digest",
              "sha256:" <> String.duplicate("0", 64)
            )
      }

    assert {:error, {:compilation_field_mismatch, "manifest.work_packet_digest"}} =
             Compilation.validate(extra_manifest, plan)

    extra_graph =
      update_graph_attrs(compilation, fn attrs ->
        Map.put(attrs, "coding_plan_work_packet_digest", "sha256:" <> String.duplicate("0", 64))
      end)

    assert {:error, {:compilation_field_mismatch, "dot_source.coding_plan_work_packet_digest"}} =
             Compilation.validate(extra_graph, plan)
  end

  test "regression: valid execution manifest schemas may contain authority-like property names",
       ctx do
    plan = plan!()

    assert {:ok, compilation} = compile(plan, ctx)

    assert action_schema_property?(compilation, "council_review_change", "agent_id")
    assert action_schema_property?(compilation, "council_review_change", "commit_hash")
    assert action_schema_property?(compilation, "git_pr", "owner")

    assert :ok =
             ExecutionManifest.validate(
               compilation.execution_manifest,
               compilation.execution_manifest_digest,
               compilation.graph_hash
             )

    assert {:ok, ^compilation} = Compilation.validate(compilation, plan)

    unbound_manifest =
      %{compilation | manifest: Map.put(compilation.manifest, "execution_manifest", %{})}

    assert {:error, {:compilation_field_mismatch, "manifest.execution_manifest"}} =
             Compilation.validate(unbound_manifest, plan)

    for key <- ~w(agent_id owner) do
      injected = %{compilation | manifest: Map.put(compilation.manifest, key, "untrusted")}

      assert {:error, {:forbidden_compilation_key, "manifest", :agent_override}} =
               Compilation.validate(injected, plan)
    end
  end

  test "security regression: validate-before-commit graph passes fingerprint and validated tree into coding_reviewed_commit",
       ctx do
    assert {:ok, compilation} = compile(plan!(), ctx)
    graph = parse!(compilation.dot_source)

    commit = node_attrs(graph, "commit_change")
    assert commit["action"] == "coding_reviewed_commit"

    assert commit["context_keys"] ==
             "path,message,workspace_dirty,head_commit,workspace_id,expected_workspace_fingerprint,expected_tree_oid,prior_commit"

    assert node_attrs(graph, "hoist_workspace_fingerprint")["source_key"] == "inspect.fingerprint"

    assert node_attrs(graph, "hoist_workspace_fingerprint")["output_key"] ==
             "workspace_fingerprint"

    refute Map.has_key?(node_attrs(graph, "inspect_workspace"), "param.include_committable_tree")
    assert_validation_capture_topology(graph, "prep_validation_path")

    assert node_attrs(graph, "hoist_expected_workspace_fingerprint")["source_key"] ==
             "workspace_fingerprint"

    assert node_attrs(graph, "hoist_expected_workspace_fingerprint")["output_key"] ==
             "expected_workspace_fingerprint"

    assert node_attrs(graph, "hoist_expected_tree_oid")["source_key"] ==
             "validation.validated_tree_oid"

    assert node_attrs(graph, "hoist_expected_tree_oid")["output_key"] == "expected_tree_oid"

    assert edge_target(graph, "prep_commit_message", nil) ==
             "hoist_expected_workspace_fingerprint"

    assert edge_target(graph, "hoist_expected_workspace_fingerprint", nil) ==
             "hoist_expected_tree_oid"

    assert edge_target(graph, "hoist_expected_tree_oid", nil) == "commit_change"
    assert edge_target(graph, "hoist_workspace_fingerprint", nil) == "route_turn_progress"
  end

  test "security regression: operator rework owner-snapshots inspected head into prior_commit",
       ctx do
    assert {:ok, compilation} = compile(plan!(), ctx)
    graph = parse!(compilation.dot_source)

    snapshot = node_attrs(graph, "snapshot_operator_prior_commit")
    assert snapshot["type"] == "transform"
    assert snapshot["transform"] == "identity"
    # Owner-derived inspected candidate HEAD — never commit_hash (empty on rework)
    # and never worker output.
    assert snapshot["source_key"] == "head_commit"
    assert snapshot["output_key"] == "prior_commit"

    assert edge_target(graph, "hoist_approval_note_rework", nil) ==
             "snapshot_operator_prior_commit"

    assert edge_target(graph, "snapshot_operator_prior_commit", nil) ==
             "check_operator_rework_category_budget"

    # Rework path still returns through a fresh coding_reviewed_commit gate.
    assert node_attrs(graph, "commit_change")["context_keys"] =~ "prior_commit"
  end

  test "security regression: commit-before-validate profile omits upstream tree; fingerprint still required",
       ctx do
    plan =
      plan!(%{
        "validation_profile" => "security_regression",
        "requested_paths" => ["apps/arbor_shell/test/shell_security_test.exs"]
      })

    assert {:ok, compilation} = compile(plan, ctx)
    graph = parse!(compilation.dot_source)

    commit = node_attrs(graph, "commit_change")
    assert commit["action"] == "coding_reviewed_commit"

    # Fingerprint + prior_commit remain graph-bound; tree is computed inside
    # the action because commit precedes the two-revision validator.
    assert commit["context_keys"] ==
             "path,message,workspace_dirty,head_commit,workspace_id,expected_workspace_fingerprint,prior_commit"

    refute commit["context_keys"] =~ "expected_tree_oid"
    assert commit["context_keys"] =~ "expected_workspace_fingerprint"
    assert commit["context_keys"] =~ "prior_commit"

    # Reachability keeps the hoist on the path; it is not fed into commit params.
    assert node_attrs(graph, "hoist_expected_tree_oid")["source_key"] ==
             "validation.validated_tree_oid"

    assert edge_target(graph, "hoist_expected_workspace_fingerprint", nil) ==
             "hoist_expected_tree_oid"

    assert edge_target(graph, "hoist_expected_tree_oid", nil) == "commit_change"

    assert edge_target(graph, "route_turn_progress", "context.turn_progressed=true") ==
             "prep_commit_path"

    refute Map.has_key?(graph.nodes, "prep_validation_path")
    assert_validation_capture_topology(graph, "hoist_review_attestation_id")
  end

  test "default profile retains mandatory validation and binding review", ctx do
    plan =
      plan!(%{
        "worker" => %{
          "provider" => "grok",
          "model" => "grok-code",
          "permission_mode" => "deny"
        }
      })

    assert {:ok, compilation} = compile(plan, ctx)
    graph = parse!(compilation.dot_source)

    for node_id <- ~w[validate review_change commit_change open_worker close_worker done] do
      assert Map.has_key?(graph.nodes, node_id)
    end

    for dormant <- ~w[
          compare_security_rework_commit
          hoist_review_attestation_id
          post_validation_committed_change
          route_security_after_commit
          route_security_attested_auto
          route_security_attested_human
          route_validated_review
        ] do
      refute Map.has_key?(graph.nodes, dormant)
    end

    assert node_attrs(graph, "validate")["action"] == "coding_reviewed_validation"
    assert node_attrs(graph, "validate")["param.pinned_action"] == "mix_compile"
    assert node_attrs(graph, "validate")["param.pinned_profile_id"] == "default"
    assert is_binary(node_attrs(graph, "validate")["param.pinned_params_json"])

    assert {:ok, default_pinned} =
             Jason.decode(node_attrs(graph, "validate")["param.pinned_params_json"])

    assert default_pinned["timeout"] == 900_000
    assert node_attrs(graph, "validate")["param.timeout"] == 900_000
    assert node_attrs(graph, "review_change")["action"] == "council_review_change"

    assert node_attrs(graph, "review_change")["context_keys"] ==
             "diff,files,branch,base_ref,intent,agent_id,workspace_id,commit_hash,review_cycle,finding_ledger,prior_candidate_commit,delta_diff,delta_files,delta_ranges,accepted_design,packet_constraints,packet_success_criteria"

    assert node_attrs(graph, "open_design_checkpoint")
           |> Map.take([
             "param.timeout",
             "timeout_budget.deadline_key",
             "timeout_budget.cap_key",
             "timeout_budget.reserve_key",
             "timeout_budget.param"
           ]) == %{
             "param.timeout" =>
               Arbor.Actions.Host.Review.coding_design_checkpoint_max_timeout_ms(),
             "timeout_budget.deadline_key" => "session.run_deadline_unix_ms",
             "timeout_budget.cap_key" => "coding_budget.interaction_wait_ms",
             "timeout_budget.reserve_key" => "coding_budget.worker_completion_reserve_ms",
             "timeout_budget.param" => "timeout"
           }

    assert node_attrs(graph, "validate")
           |> Map.take([
             "timeout_budget.deadline_key",
             "timeout_budget.cap_key",
             "timeout_budget.reserve_key",
             "timeout_budget.param"
           ]) == %{
             "timeout_budget.deadline_key" => "session.run_deadline_unix_ms",
             "timeout_budget.cap_key" => "coding_budget.validation_ms",
             "timeout_budget.reserve_key" => "coding_budget.validation_completion_reserve_ms",
             "timeout_budget.param" => "timeout"
           }

    assert node_attrs(graph, "commit_change")
           |> Map.take([
             "timeout_budget.deadline_key",
             "timeout_budget.cap_key",
             "timeout_budget.reserve_key",
             "timeout_budget.param"
           ]) == %{
             "timeout_budget.deadline_key" => "session.run_deadline_unix_ms",
             "timeout_budget.cap_key" => "coding_budget.interaction_wait_ms",
             "timeout_budget.reserve_key" => "coding_budget.approval_completion_reserve_ms",
             "timeout_budget.param" => "timeout"
           }

    assert node_attrs(graph, "review_change")
           |> Map.take([
             "timeout_budget.deadline_key",
             "timeout_budget.cap_key",
             "timeout_budget.reserve_key",
             "timeout_budget.param"
           ]) == %{
             "timeout_budget.deadline_key" => "session.run_deadline_unix_ms",
             "timeout_budget.cap_key" => "coding_budget.review_ms",
             "timeout_budget.reserve_key" => "coding_budget.review_completion_reserve_ms",
             "timeout_budget.param" => "timeout"
           }

    assert node_attrs(graph, "init_review_cycle") == %{
             "type" => "transform",
             "transform" => "json_extract",
             "source_key" => "review_defaults",
             "expression" => "review_cycle",
             "output_key" => "review_cycle"
           }

    assert node_attrs(graph, "load_committed_change")["context_keys"] ==
             "workspace_id,commit,prior_commit"

    assert edge_target(graph, "load_committed_change", "outcome=success") ==
             "hoist_change_commit"

    refute Map.has_key?(graph.nodes, "hoist_committed_resource_id")

    assert edge_target(graph, "review_change", "outcome=success") ==
             "hoist_review_finding_ledger"

    assert edge_target(graph, "route_review_material", "context.review_cycle=1") ==
             "route_prepared_review"

    assert edge_target(graph, "route_review_material", "context.review_cycle=2") ==
             "prep_review_delta_diff"

    assert edge_target(graph, "snapshot_review_prior_candidate_commit", nil) ==
             "inc_review_cycle"

    assert node_attrs(graph, "classify_profile")["expression"] == "default"
    assert node_attrs(graph, "open_worker")["param.permission_mode"] == "deny"
    assert node_attrs(graph, "open_worker")["param.use_pool"] == "true"

    refute Map.has_key?(
             node_attrs(graph, "open_worker"),
             "param.fallback_to_fresh_on_resume_unavailable"
           )

    refute Map.has_key?(node_attrs(graph, "open_worker"), "param.session_id")

    assert node_attrs(graph, "open_worker")["context_keys"] ==
             "provider,cwd,workspace_id,model"

    assert node_attrs(graph, "open_recovery_worker")["param.permission_mode"] == "deny"
    assert node_attrs(graph, "open_recovery_worker")["param.use_pool"] == "true"

    assert node_attrs(graph, "open_recovery_worker")[
             "param.fallback_to_fresh_on_resume_unavailable"
           ] == true

    assert node_attrs(graph, "open_recovery_worker")["context_keys"] ==
             "provider,cwd,workspace_id,session_id,model"

    refute Map.has_key?(node_attrs(graph, "open_recovery_worker"), "param.session_id")
    assert node_attrs(graph, "close_worker")["param.return_to_pool"] == true

    for node_id <- ~w[implement retry_recovered_send] do
      assert node_attrs(graph, node_id)["context_keys"] ==
               "worker_session_id,prompt,timeout,inactivity_timeout_ms,session.run_deadline_unix_ms,coding_budget.worker_completion_reserve_ms"

      assert node_attrs(graph, node_id)["param.failure_mode"] == "delivery_receipt"
    end

    refute Map.has_key?(graph.nodes, "repair_worker_protocol")
    refute Map.has_key?(graph.nodes, "extract_worker_status")
    refute Map.has_key?(graph.nodes, "route_worker_status")

    assert compilation.initial_values["model"] == "grok-code"
    assert compilation.initial_values["submit_review"] == "true"
    assert compilation.initial_values["open_pr"] == "false"
    assert compilation.initial_values["retain_workspace"] == "true"
    assert compilation.initial_values["timeout"] == 900_000
    assert compilation.initial_values["inactivity_timeout_ms"] == 300_000

    assert graph.attrs["coding_plan_compiler_version"] == "coding-plan-1"
    assert graph.attrs["coding_plan_template_version"] == Profiles.template_version()
    assert graph.attrs["coding_plan_fingerprint"] == compilation.plan_fingerprint

    assert graph.attrs["coding_plan_action_catalog_digest"] ==
             compilation.action_catalog_digest

    assert "coding_reviewed_validation" in compilation.manifest["action_names"]
    refute Map.has_key?(graph.nodes, "route_cross_app_window")
    refute Map.has_key?(graph.nodes, "hoist_cross_app_progress")
    refute Map.has_key?(graph.nodes, "clear_cross_app_progress")
    # Nested validator is pin-transitive via execution_dependencies, not a graph node.
    refute "mix_compile" in compilation.manifest["action_names"]
    assert "council_review_change" in compilation.manifest["action_names"]
    refute "mix_test" in compilation.manifest["action_names"]
    refute Map.has_key?(compilation.manifest, "capabilities")

    assert "arbor://action/mix/compile" in compilation.execution_manifest["capability_uris"]

    assert Enum.any?(compilation.execution_manifest["actions"], fn binding ->
             binding["name"] == "consensus_decide_review"
           end)

    assert Enum.any?(compilation.execution_manifest["actions"], fn binding ->
             binding["name"] == "coding_reviewed_commit" and
               not Map.has_key?(binding, "execution_dependencies")
           end)

    assert Enum.any?(compilation.execution_manifest["actions"], fn binding ->
             binding["name"] == "git_commit" and
               binding["module"] == Atom.to_string(Arbor.Actions.Git.Commit) and
               not Map.has_key?(binding, "execution_dependencies")
           end)

    for action_name <-
          ~w(coding_review_tree_read coding_review_tree_search coding_submit_review_report) do
      assert Enum.any?(compilation.execution_manifest["actions"], fn binding ->
               binding["name"] == action_name
             end)
    end

    assert "arbor://action/coding/review_tree/read" in compilation.execution_manifest[
             "capability_uris"
           ]

    assert "arbor://action/coding/review_tree/search" in compilation.execution_manifest[
             "capability_uris"
           ]

    assert "arbor://action/coding/review/submit" in compilation.execution_manifest[
             "capability_uris"
           ]

    assert Enum.any?(compilation.execution_manifest["actions"], fn binding ->
             binding["name"] == "coding_reviewed_validation" and
               binding["module"] == Atom.to_string(Arbor.Actions.Coding.ReviewedValidation) and
               binding["beam_sha256"] =~ ~r/^[0-9a-f]{64}$/
           end)

    assert Enum.any?(compilation.execution_manifest["actions"], fn binding ->
             binding["name"] == "mix_compile" and
               binding["module"] == Atom.to_string(Arbor.Actions.Mix.Compile) and
               binding["beam_sha256"] =~ ~r/^[0-9a-f]{64}$/
           end)
  end

  test "current nested code-review council requires consensus_decide_review", ctx do
    actions =
      Enum.reject(ctx.action_catalog["actions"], &(&1["name"] == "consensus_decide_review"))

    catalog = %{"actions" => actions, "digest" => canonical_digest(actions)}

    assert {:error, {:referenced_action_missing, "consensus_decide_review"}} =
             compile_with_catalog(plan!(), ctx, ctx.template_source, catalog)
  end

  test "transitive nested git_commit binding is required from the injected catalog", ctx do
    actions = Enum.reject(ctx.action_catalog["actions"], &(&1["name"] == "git_commit"))
    catalog = %{"actions" => actions, "digest" => canonical_digest(actions)}

    assert {:error, {:referenced_action_missing, "git_commit"}} =
             compile_with_catalog(plan!(), ctx, ctx.template_source, catalog)
  end

  test "worker continuity policy compiles only to StartSession static parameters", ctx do
    resume_id = "provider-session-continue-123"

    plan =
      plan!(%{
        "worker" => %{
          "provider" => "grok",
          "model" => "grok-code-fast",
          "use_pool" => false,
          "resume_provider" => "grok",
          "resume_session_id" => resume_id
        }
      })

    assert {:ok, compilation} = compile(plan, ctx)
    graph = parse!(compilation.dot_source)
    open_worker = node_attrs(graph, "open_worker")

    assert open_worker["param.use_pool"] == "false"
    assert open_worker["param.session_id"] == resume_id
    # Explicit resume enables one fresh-conversation recovery when the provider
    # session path is structurally unavailable (e.g. FS_NOT_FOUND).
    assert open_worker["param.fallback_to_fresh_on_resume_unavailable"] == true
    assert open_worker["context_keys"] == "provider,cwd,workspace_id,model"
    recovery_open = node_attrs(graph, "open_recovery_worker")
    assert recovery_open["param.use_pool"] == "false"
    assert recovery_open["param.fallback_to_fresh_on_resume_unavailable"] == true
    assert recovery_open["context_keys"] == "provider,cwd,workspace_id,session_id,model"
    refute Map.has_key?(recovery_open, "param.session_id")
    assert node_attrs(graph, "close_worker")["param.return_to_pool"] == false

    assert node_attrs(graph, "hoist_worker_provider_session_id") == %{
             "type" => "transform",
             "transform" => "identity",
             "source_key" => "worker.session_id",
             "output_key" => "worker_provider_session_id"
           }

    refute Map.has_key?(compilation.initial_values, "session_id")
    refute Map.has_key?(compilation.initial_values, "resume_session_id")
    refute Map.has_key?(compilation.initial_values, "worker_provider_session_id")
    assert {:ok, ^compilation} = Compilation.validate(compilation, plan)
  end

  test "security regression: default profile restores warnings-as-errors after template drift",
       ctx do
    weakened_template =
      String.replace(
        ctx.template_source,
        ~s(    param.warnings_as_errors="true",\n),
        "",
        global: false
      )

    assert {:ok, compilation} = compile(plan!(), ctx, weakened_template)
    validate = node_attrs(parse!(compilation.dot_source), "validate")

    assert validate["action"] == "coding_reviewed_validation"
    assert validate["context_keys"] == "path,workspace_id"
    assert validate["param.pinned_action"] == "mix_compile"
    assert {:ok, pinned} = Jason.decode(validate["param.pinned_params_json"])
    assert pinned["warnings_as_errors"] == true
    assert pinned["timeout"] == 900_000
  end

  test "security regression: validate node action must match compiled ValidationProgram", ctx do
    # Forged unrelated action is rejected — never rewritten from arbitrary nonblank names.
    forged =
      String.replace(
        ctx.template_source,
        ~s(action="coding_reviewed_validation"),
        ~s(action="coding_reviewed_commit"),
        global: false
      )

    assert {:error,
            {:unexpected_template_node, "validate",
             {:invalid_validation_node_action, "coding_reviewed_commit", "mix_compile"}}} =
             compile(plan!(), ctx, forged)

    # Underlying profile action still admitted and rewritten to the reviewed gate.
    underlying =
      String.replace(
        ctx.template_source,
        ~s(action="coding_reviewed_validation"),
        ~s(action="mix_compile"),
        global: false
      )

    assert {:ok, compilation} = compile(plan!(), ctx, underlying)
    validate = node_attrs(parse!(compilation.dot_source), "validate")
    assert validate["action"] == "coding_reviewed_validation"
    assert validate["param.pinned_action"] == "mix_compile"
  end

  test "security regression compiles exact reviewed-tree bindings with a plan-bounded timeout",
       ctx do
    requested_paths = [
      "apps/arbor_shell/test/shell_security_test.exs",
      "apps/arbor_security/test/security_regression_test.exs"
    ]

    plan =
      plan!(%{
        "validation_profile" => "security_regression",
        "requested_paths" => requested_paths
      })

    assert {:ok, compilation} = compile(plan, ctx)
    graph = parse!(compilation.dot_source)

    validate = node_attrs(graph, "validate")
    assert validate["action"] == "coding_reviewed_validation"
    assert validate["param.pinned_action"] == "coding_security_regression_validate"
    assert validate["param.pinned_profile_id"] == "security_regression"
    assert validate["context_keys"] == "review_attestation_id"
    assert {:ok, pinned} = Jason.decode(validate["param.pinned_params_json"])
    assert {:ok, intensive} = Arbor.Shell.spawn_capable_max_timeout_ms(:intensive)
    assert intensive == Arbor.Actions.Host.Validation.security_regression_maximum_timeout_ms()
    assert pinned["timeout"] == 900_000
    assert pinned["timeout"] == min(intensive, plan.budgets["wall_clock_ms"])
    assert pinned["stage_timeout"] == plan.budgets["wall_clock_ms"]
    assert pinned["stage_timeout"] == 900_000
    # ExecHandler clamps the compiler-selected stage_timeout binding.
    assert validate["param.stage_timeout"] == 900_000
    assert validate["timeout_budget.param"] == "stage_timeout"
    refute Map.has_key?(validate, "param.warnings_as_errors")
    refute Map.has_key?(validate, "param.timeout")
    refute validate["context_keys"] =~ "path"
    refute validate["context_keys"] =~ "test_paths"

    assert node_attrs(graph, "review_change")["context_keys"] ==
             "diff,files,branch,base_ref,intent,agent_id,workspace_id,commit_hash,review_cycle,finding_ledger,prior_candidate_commit,delta_diff,delta_files,delta_ranges,accepted_design,packet_constraints,packet_success_criteria,test_paths,validation_profile"

    assert node_attrs(graph, "prep_review_validation_profile")["expression"] ==
             "security_regression"

    assert edge_target(graph, "route_prepared_review", nil) ==
             "prep_review_validation_profile"

    assert edge_target(
             graph,
             "check_validation_total_budget",
             "context.total_rework_count<2"
           ) == "snapshot_validation_prior_commit"

    # Soft-fail and validation-approval rework both record prior_reviewed_commit
    # before the rework-budget path.
    assert edge_target(graph, "check_validation_passed", "outcome=fail") ==
             "remember_validation_reviewed_commit"

    assert edge_target(graph, "hoist_validation_approval_note", nil) ==
             "remember_validation_reviewed_commit"

    assert edge_target(graph, "remember_validation_reviewed_commit", nil) ==
             "check_validation_category_budget"

    assert edge_target(graph, "snapshot_validation_prior_candidate_commit", nil) ==
             "inc_validation_review_cycle"

    assert node_attrs(graph, "hoist_review_attestation_id") == %{
             "type" => "transform",
             "transform" => "identity",
             "source_key" => "review.review_attestation_id",
             "output_key" => "review_attestation_id"
           }

    assert node_attrs(graph, "post_validation_committed_change")["action"] ==
             "coding_workspace_committed_change"

    assert node_attrs(graph, "post_validation_committed_change")["context_keys"] ==
             "workspace_id,commit"

    assert node_attrs(graph, "compare_security_rework_commit")["transform"] == "not_equal"
    assert node_attrs(graph, "compare_security_rework_commit")["source_key"] == "commit_hash"

    assert node_attrs(graph, "compare_security_rework_commit")["expression"] ==
             "prior_reviewed_commit"

    refute Map.has_key?(graph.nodes, "prep_validation_path")
    refute Enum.any?(graph.edges, &submit_review_false_edge?/1)

    assert auto_proceed_target(graph) == "route_security_attested_auto"

    assert edge_target(graph, "route_review", "context.review.tier_decision=auto_proceed") ==
             "route_security_attested_auto"

    assert edge_target(graph, "route_review", "context.review.tier_decision=human_review") ==
             "route_security_attested_human"

    assert edge_target(
             graph,
             "route_security_attested_human",
             ~s(context.review.review_attestation_id!="")
           ) == "hoist_review_attestation_id"

    assert edge_target(
             graph,
             "route_security_attested_human",
             ~s(context.review.review_attestation_id="")
           ) == "status_human_review_required"

    assert edge_target(
             graph,
             "route_security_attested_auto",
             ~s(context.review.review_attestation_id!="")
           ) == "hoist_review_attestation_id"

    assert Enum.any?(graph.edges, fn edge ->
             edge.from == "route_security_attested_auto" and
               edge.to == "error_review_tier_invalid" and
               Map.get(edge.attrs, "condition") in [nil, ""]
           end)

    assert edge_target(
             graph,
             "route_validated_review",
             "context.review.tier_decision=auto_proceed"
           ) == "route_publish"

    assert compilation.initial_values["timeout"] == 900_000
    assert compilation.initial_values["test_paths"] == Enum.sort(requested_paths)
    assert "coding_reviewed_validation" in compilation.manifest["action_names"]
    refute "coding_security_regression_validate" in compilation.manifest["action_names"]
    refute "mix_compile" in compilation.manifest["action_names"]
    refute "mix_test" in compilation.manifest["action_names"]

    assert Enum.any?(compilation.execution_manifest["actions"], fn action ->
             action["name"] == "coding_security_regression_validate"
           end)

    assert "arbor://action/coding/security_regression/validate" in compilation.execution_manifest[
             "capability_uris"
           ]
  end

  test "security regression pins intensive per-revision timeout and two-revision stage to wall",
       ctx do
    timeout_max = Arbor.Actions.Host.Validation.security_regression_maximum_timeout_ms()
    stage_max = Arbor.Actions.Host.Validation.security_regression_maximum_stage_timeout_ms()
    wall = timeout_max + 300_000

    plan =
      plan!(%{
        "validation_profile" => "security_regression",
        "requested_paths" => [
          "apps/arbor_shell/test/shell_security_test.exs",
          "apps/arbor_security/test/security_regression_test.exs"
        ],
        "budgets" => %{"wall_clock_ms" => wall}
      })

    assert {:ok, compilation} = compile(plan, ctx)
    validate = node_attrs(parse!(compilation.dot_source), "validate")
    assert {:ok, pinned} = Jason.decode(validate["param.pinned_params_json"])

    assert {:ok, intensive} = Arbor.Shell.spawn_capable_max_timeout_ms(:intensive)
    assert timeout_max == intensive
    assert stage_max == 2 * intensive
    assert pinned["timeout"] == timeout_max
    assert pinned["stage_timeout"] == min(stage_max, wall)
    assert validate["param.stage_timeout"] == pinned["stage_timeout"]
  end

  test "security regression rejects the legacy none review profile", ctx do
    plan =
      plan!(%{
        "validation_profile" => "security_regression",
        "review_profile" => "none",
        "requested_paths" => ["apps/arbor_security/test/regression_test.exs"]
      })

    assert {:error, {:security_regression_review_profile_not_allowed, "none"}} =
             compile(plan, ctx)
  end

  test "cross_app rewrites validate to coding_reviewed_validation pin and drops security dormant nodes",
       ctx do
    plan = plan!(%{"validation_profile" => "cross_app"})

    assert {:ok, compilation} = compile(plan, ctx)
    graph = parse!(compilation.dot_source)

    validate = node_attrs(graph, "validate")
    assert validate["action"] == "coding_reviewed_validation"
    assert validate["param.pinned_action"] == "coding_cross_app_validate"
    assert validate["param.pinned_profile_id"] == "cross_app"

    assert validate["context_keys"] ==
             "workspace_id,cross_app_progress,cross_app_progress_binding,coding_plan_work_packet_digest"

    refute Map.has_key?(validate, "param.warnings_as_errors")
    assert {:ok, pinned} = Jason.decode(validate["param.pinned_params_json"])
    # Intensive per-op max 1_200_000 and aggregate stage max 4_200_000, both min
    # with default wall-clock 900_000.
    assert pinned["timeout"] == 900_000
    assert pinned["test_stage_timeout"] == 900_000
    assert pinned["stage_timeout"] == 900_000

    assert pinned["max_original_batches_per_window"] ==
             Arbor.Actions.Host.CrossApp.cross_app_max_original_batches_per_window()

    refute Map.has_key?(validate, "param.max_original_batches_per_window")
    assert validate["param.stage_timeout"] == 900_000
    assert validate["timeout_budget.param"] == "stage_timeout"
    refute Map.has_key?(validate, "param.timeout")
    refute Map.has_key?(validate, "param.test_stage_timeout")
    refute Map.has_key?(validate, "param.cross_app_progress")
    refute Map.has_key?(validate, "param.cross_app_progress_binding")
    refute validate["context_keys"] =~ "path"
    refute validate["context_keys"] =~ "test_paths"
    assert_validation_capture_topology(graph, "prep_validation_path")

    assert Map.has_key?(graph.nodes, "status_validation_capacity_exceeded")
    assert Map.has_key?(graph.nodes, "route_validation_interaction")
    assert Map.has_key?(graph.nodes, "route_cross_app_window")
    assert Map.has_key?(graph.nodes, "hoist_cross_app_progress")
    assert Map.has_key?(graph.nodes, "clear_cross_app_progress")

    assert edge_condition(graph, "validate", "route_validation_interaction") == "outcome=success"

    assert edge_condition(
             graph,
             "route_validation_interaction",
             "status_validation_capacity_exceeded"
           ) ==
             "context.validation.interaction_outcome=\"\"&&context.validation.reason=validation_capacity_exceeded&&context.validation.disposition_type!=capacity_handoff"

    assert edge_target(
             graph,
             "route_validation_interaction",
             "context.validation.interaction_outcome=\"\"&&context.validation.disposition_type=capacity_handoff&&context.validation.progress_status=in_progress"
           ) == "route_cross_app_window"

    assert edge_target(
             graph,
             "route_validation_interaction",
             "context.validation.interaction_outcome=\"\"&&context.validation.disposition_type=completed&&context.validation.progress_status=completed&&context.validation.passed=true"
           ) == "check_validation_passed"

    assert edge_target(
             graph,
             "route_validation_interaction",
             "context.validation.interaction_outcome=\"\"&&context.validation.reason!=validation_capacity_exceeded&&context.validation.disposition_type!=capacity_handoff&&context.validation.passed=false"
           ) == "check_validation_passed"

    assert edge_condition(graph, "route_cross_app_window", "hoist_cross_app_progress") ==
             "context.validation.interaction_outcome=\"\"&&context.validation.disposition_type=capacity_handoff&&context.validation.progress_status=in_progress"

    assert edge_target(graph, "route_cross_app_window", nil) ==
             "error_cross_app_window_invalid"

    assert edge_condition(graph, "hoist_cross_app_progress", "hoist_cross_app_progress_binding") ==
             nil

    assert edge_condition(graph, "hoist_cross_app_progress_binding", "validate") == nil

    assert edge_condition(graph, "build_validation_rework_prompt", "clear_cross_app_progress") ==
             nil

    assert edge_condition(
             graph,
             "clear_cross_app_progress_binding",
             "capture_pre_turn_workspace"
           ) == nil

    refute Enum.any?(graph.edges, fn edge ->
             edge.from == "route_cross_app_window" and
               edge.to in [
                 "close_worker",
                 "inc_validation_rework_count",
                 "check_validation_category_budget"
               ]
           end)

    assert Enum.any?(graph.edges, fn edge ->
             edge.from == "status_validation_capacity_exceeded" and
               edge.to == "close_worker" and is_nil(edge.attrs["condition"])
           end)

    assert Enum.any?(graph.edges, fn edge ->
             edge.from == "route_release_mode" and
               edge.to == "prep_release_mode_retain" and
               edge.attrs["condition"] == "context.status=validation_capacity_exceeded"
           end)

    refute Enum.any?(graph.edges, fn edge ->
             edge.from == "status_validation_capacity_exceeded" and
               edge.to in ["check_validation_category_budget", "check_validation_total_budget"]
           end)

    # Dormant security nodes are dropped (same as default).
    refute Map.has_key?(graph.nodes, "hoist_review_attestation_id")
    refute Map.has_key?(graph.nodes, "route_validated_review")
    refute Map.has_key?(graph.nodes, "prep_review_validation_profile")

    # Default binding review route is preserved (not weakened).
    refute Enum.any?(graph.edges, &submit_review_false_edge?/1)
    assert auto_proceed_target(graph) == "route_publish"

    assert "coding_reviewed_validation" in compilation.manifest["action_names"]
    refute "coding_cross_app_validate" in compilation.manifest["action_names"]
    refute "mix_compile" in compilation.manifest["action_names"]
    refute "mix_test" in compilation.manifest["action_names"]
    refute "coding_security_regression_validate" in compilation.manifest["action_names"]

    assert "arbor://action/coding/cross_app/validate" in compilation.execution_manifest[
             "capability_uris"
           ]
  end

  test "contract_change rewrites validate to coding_reviewed_validation pin and binds the dedicated URI",
       ctx do
    plan =
      v2_plan!(%{
        "validation_profile" => "contract_change",
        "checkpoint_policy" => "design_required"
      })

    assert {:ok, compilation} = compile(plan, ctx)
    graph = parse!(compilation.dot_source)

    validate = node_attrs(graph, "validate")
    assert validate["action"] == "coding_reviewed_validation"
    assert validate["param.pinned_action"] == "coding_contract_change_validate"
    assert validate["param.pinned_profile_id"] == "contract_change"
    assert validate["context_keys"] == "workspace_id"
    refute Map.has_key?(validate, "param.warnings_as_errors")
    refute Map.has_key?(validate, "param.test_stage_timeout")
    assert {:ok, pinned} = Jason.decode(validate["param.pinned_params_json"])
    assert pinned["timeout"] == 900_000
    assert pinned["stage_timeout"] == 900_000
    assert validate["param.stage_timeout"] == 900_000
    assert validate["timeout_budget.param"] == "stage_timeout"

    assert "coding_reviewed_validation" in compilation.manifest["action_names"]
    refute "coding_contract_change_validate" in compilation.manifest["action_names"]
    refute "coding_cross_app_validate" in compilation.manifest["action_names"]
    refute "mix_compile" in compilation.manifest["action_names"]
    refute "mix_test" in compilation.manifest["action_names"]

    assert Enum.any?(compilation.execution_manifest["actions"], fn action ->
             action["name"] == "coding_contract_change_validate"
           end)

    assert "arbor://action/coding/contract_change/validate" in compilation.execution_manifest[
             "capability_uris"
           ]

    refute Map.has_key?(graph.nodes, "hoist_review_attestation_id")
    refute Map.has_key?(graph.nodes, "route_validated_review")
    refute Map.has_key?(graph.nodes, "prep_review_validation_profile")

    refute Enum.any?(graph.edges, &submit_review_false_edge?/1)
    assert auto_proceed_target(graph) == "route_publish"
  end

  test "contract_change human_required review does not weaken review routing", ctx do
    plan =
      v2_plan!(%{
        "validation_profile" => "contract_change",
        "review_profile" => "human_required",
        "checkpoint_policy" => "design_required"
      })

    assert {:ok, compilation} = compile(plan, ctx)
    graph = parse!(compilation.dot_source)

    assert auto_proceed_target(graph) == "route_human_review"
    refute Enum.any?(graph.edges, &submit_review_false_edge?/1)
    refute Map.has_key?(graph.nodes, "route_validated_review")

    validate = node_attrs(graph, "validate")
    assert validate["action"] == "coding_reviewed_validation"
    assert validate["param.pinned_action"] == "coding_contract_change_validate"
    assert validate["param.pinned_profile_id"] == "contract_change"
    assert is_binary(validate["param.pinned_params_json"])
    assert validate["timeout_budget.param"] == "stage_timeout"
    assert is_integer(validate["param.stage_timeout"]) and validate["param.stage_timeout"] > 0
  end

  test "security regression: default task_class plus contract_change cannot compile a direct checkpoint",
       ctx do
    plan = %{v2_plan!() | validation_profile: "contract_change"}

    assert {:error,
            {:invalid_plan,
             {:invalid_field, "work_packet.checkpoint_policy",
              {:required_for_validation_profile, "contract_change", "design_required"}}}} =
             compile(plan, ctx)
  end

  test "security regression: default plus contract_change compiles with design_required and keeps specialized validation",
       ctx do
    plan =
      v2_plan!(%{
        "validation_profile" => "contract_change",
        "checkpoint_policy" => "design_required"
      })

    assert {:ok, compilation} = compile(plan, ctx)
    graph = parse!(compilation.dot_source)
    validate = node_attrs(graph, "validate")

    assert plan.task_class == "default"
    assert plan.validation_profile == "contract_change"
    assert validate["param.pinned_profile_id"] == "contract_change"
    assert compilation.initial_values["coding_plan_checkpoint_policy"] == "design_required"
    refute Enum.any?(graph.edges, &submit_review_false_edge?/1)
    assert auto_proceed_target(graph) == "route_publish"
  end

  test "security regression: ordinary default version-2 plans still compile with a direct checkpoint",
       ctx do
    plan = v2_plan!()

    assert {:ok, compilation} = compile(plan, ctx)
    assert plan.task_class == "default"
    assert plan.validation_profile == "default"
    assert compilation.initial_values["coding_plan_checkpoint_policy"] == "direct"
  end

  test "cross_app validation timeout never exceeds the plan wall-clock budget", ctx do
    plan =
      plan!(%{
        "validation_profile" => "cross_app",
        "budgets" => %{"wall_clock_ms" => 120_000}
      })

    assert {:ok, compilation} = compile(plan, ctx)
    validate = node_attrs(parse!(compilation.dot_source), "validate")
    assert {:ok, pinned} = Jason.decode(validate["param.pinned_params_json"])

    assert pinned["timeout"] == 120_000
    assert pinned["test_stage_timeout"] == 120_000
    assert pinned["stage_timeout"] == 120_000

    assert pinned["max_original_batches_per_window"] ==
             Arbor.Actions.Host.CrossApp.cross_app_max_original_batches_per_window()

    assert validate["param.stage_timeout"] == 120_000
  end

  test "cross_app distinguishes per-operation, test-stage, and whole-stage ceilings", ctx do
    plan =
      plan!(%{
        "validation_profile" => "cross_app",
        "budgets" => %{"wall_clock_ms" => 1_500_000}
      })

    assert {:ok, compilation} = compile(plan, ctx)
    validate = node_attrs(parse!(compilation.dot_source), "validate")
    assert {:ok, pinned} = Jason.decode(validate["param.pinned_params_json"])

    # Per-op intensive Shell max is 1_200_000; aggregate test-stage max is
    # 4_200_000; whole-stage max is three intensive children + test-stage.
    # All are further bounded by plan wall clock here.
    assert pinned["timeout"] == 1_200_000
    assert pinned["test_stage_timeout"] == 1_500_000
    assert pinned["stage_timeout"] == 1_500_000

    assert pinned["max_original_batches_per_window"] ==
             Arbor.Actions.Host.CrossApp.cross_app_max_original_batches_per_window()

    assert validate["param.stage_timeout"] == 1_500_000
  end

  test "cross_app whole-stage timeout never exceeds the Actions hard max", ctx do
    stage_max = Arbor.Actions.Host.CrossApp.cross_app_maximum_stage_timeout_ms()

    plan =
      plan!(%{
        "validation_profile" => "cross_app",
        "budgets" => %{"wall_clock_ms" => stage_max + 100_000}
      })

    assert {:ok, compilation} = compile(plan, ctx)
    validate = node_attrs(parse!(compilation.dot_source), "validate")
    assert {:ok, pinned} = Jason.decode(validate["param.pinned_params_json"])

    assert pinned["timeout"] == 1_200_000
    assert pinned["test_stage_timeout"] == 4_200_000
    assert pinned["stage_timeout"] == stage_max

    assert pinned["max_original_batches_per_window"] ==
             Arbor.Actions.Host.CrossApp.cross_app_max_original_batches_per_window()

    assert validate["param.stage_timeout"] == stage_max

    assert pinned["test_stage_timeout"] ==
             Arbor.Actions.Host.CrossApp.cross_app_maximum_test_stage_timeout_ms()

    assert pinned["stage_timeout"] ==
             Arbor.Actions.Host.CrossApp.cross_app_maximum_stage_timeout_ms()

    assert pinned["test_stage_timeout"] > pinned["timeout"]
    assert pinned["stage_timeout"] > pinned["test_stage_timeout"]
  end

  test "cross_app whole-stage binds between test-stage and stage maxima", ctx do
    plan =
      plan!(%{
        "validation_profile" => "cross_app",
        "budgets" => %{"wall_clock_ms" => 5_000_000}
      })

    assert {:ok, compilation} = compile(plan, ctx)
    validate = node_attrs(parse!(compilation.dot_source), "validate")
    assert {:ok, pinned} = Jason.decode(validate["param.pinned_params_json"])

    assert pinned["timeout"] == 1_200_000
    assert pinned["test_stage_timeout"] == 4_200_000
    assert pinned["stage_timeout"] == 5_000_000

    assert pinned["max_original_batches_per_window"] ==
             Arbor.Actions.Host.CrossApp.cross_app_max_original_batches_per_window()

    assert validate["param.stage_timeout"] == 5_000_000
  end

  test "cross_app human_required review does not weaken review routing", ctx do
    plan =
      plan!(%{
        "validation_profile" => "cross_app",
        "review_profile" => "human_required"
      })

    assert {:ok, compilation} = compile(plan, ctx)
    graph = parse!(compilation.dot_source)

    assert auto_proceed_target(graph) == "route_human_review"
    refute Enum.any?(graph.edges, &submit_review_false_edge?/1)
    validate = node_attrs(graph, "validate")
    assert validate["action"] == "coding_reviewed_validation"
    assert validate["param.pinned_action"] == "coding_cross_app_validate"
    assert validate["param.pinned_profile_id"] == "cross_app"
    assert is_binary(validate["param.pinned_params_json"])
    assert validate["timeout_budget.param"] == "stage_timeout"
    assert is_integer(validate["param.stage_timeout"]) and validate["param.stage_timeout"] > 0
  end

  test "review profiles preserve council review and deterministically control routing", ctx do
    human = plan!(%{"review_profile" => "human_required"})

    human_with_pr =
      plan!(%{
        "review_profile" => "human_required",
        "output" => %{"draft_pr" => true}
      })

    none = plan!(%{"review_profile" => "none"})
    binding = plan!()

    assert {:ok, human_compilation} = compile(human, ctx)
    assert {:ok, human_with_pr_compilation} = compile(human_with_pr, ctx)
    assert {:ok, none_compilation} = compile(none, ctx)
    assert {:ok, binding_compilation} = compile(binding, ctx)

    human_graph = parse!(human_compilation.dot_source)
    human_with_pr_graph = parse!(human_with_pr_compilation.dot_source)
    none_graph = parse!(none_compilation.dot_source)
    binding_graph = parse!(binding_compilation.dot_source)

    assert auto_proceed_target(human_graph) == "route_human_review"
    assert auto_proceed_target(human_with_pr_graph) == "route_human_review"
    assert auto_proceed_target(none_graph) == "route_publish"
    assert auto_proceed_target(binding_graph) == "route_publish"

    assert edge_target(human_graph, "open_draft_pr", "outcome=success") ==
             "status_human_review_required"

    assert edge_target(human_with_pr_graph, "open_draft_pr", "outcome=success") ==
             "status_human_review_required"

    refute Map.has_key?(human_graph.nodes, "status_pr_created")
    refute Map.has_key?(human_with_pr_graph.nodes, "status_pr_created")
    refute Map.has_key?(human_graph.nodes, "route_publish")
    refute Map.has_key?(human_graph.nodes, "status_change_committed")
    refute Map.has_key?(human_with_pr_graph.nodes, "route_publish")
    refute Map.has_key?(human_with_pr_graph.nodes, "status_change_committed")

    assert edge_target(binding_graph, "open_draft_pr", "outcome=success") ==
             "status_pr_created"

    for graph <- [human_graph, human_with_pr_graph, none_graph, binding_graph] do
      assert node_attrs(graph, "review_change")["action"] == "council_review_change"
      assert Map.has_key?(graph.nodes, "route_human_review")
    end

    assert human_compilation.initial_values["submit_review"] == "true"
    assert human_compilation.initial_values["open_pr"] == "false"
    assert human_with_pr_compilation.initial_values["open_pr"] == "true"
    assert binding_compilation.initial_values["submit_review"] == "true"
    assert none_compilation.initial_values["submit_review"] == "false"

    # Binding/human remove the infeasible submit_review=false bypass so review
    # dominance is structural. Legacy none keeps the skip edge.
    refute Enum.any?(binding_graph.edges, &submit_review_false_edge?/1)
    refute Enum.any?(human_graph.edges, &submit_review_false_edge?/1)
    refute Enum.any?(human_with_pr_graph.edges, &submit_review_false_edge?/1)
    assert Enum.any?(none_graph.edges, &submit_review_false_edge?/1)
  end

  test "rework max cycles rewrite uses independent design gates and shared total gates", ctx do
    for max_cycles <- 0..2 do
      plan = plan!(%{"rework" => %{"max_cycles" => max_cycles}})
      assert {:ok, compilation} = compile(plan, ctx)
      graph = parse!(compilation.dot_source)

      assert edge_condition(
               graph,
               "check_design_rework_total_budget",
               "mark_design_rework_exhausted_error"
             ) == "context.design_rework_count>=#{max_cycles}"

      assert edge_condition(
               graph,
               "check_design_rework_total_budget",
               "inc_design_rework_count"
             ) == "context.design_rework_count<#{max_cycles}"

      assert edge_condition(
               graph,
               "check_validation_total_budget",
               "status_validation_failed"
             ) == "context.total_rework_count>=#{max_cycles}"

      assert edge_condition(
               graph,
               "check_validation_total_budget",
               "inc_validation_rework_count"
             ) == "context.total_rework_count<#{max_cycles}"

      assert edge_condition(
               graph,
               "check_review_total_budget",
               "legacy_status_review_requires_rework"
             ) == "context.total_rework_count>=#{max_cycles}"

      assert edge_condition(graph, "check_review_total_budget", "snapshot_review_prior_commit") ==
               "context.total_rework_count<#{max_cycles}"

      assert edge_condition(
               graph,
               "check_operator_rework_total_budget",
               "mark_operator_rework_exhausted_error"
             ) == "context.total_rework_count>=#{max_cycles}"

      assert edge_condition(
               graph,
               "check_operator_rework_total_budget",
               "inc_operator_rework_count"
             ) == "context.total_rework_count<#{max_cycles}"
    end
  end

  test "declared but non-executable profiles and unsupported v1 features fail closed", ctx do
    docs = plan!(%{"validation_profile" => "docs_only"})

    assert {:error, {:profile_not_executable, "docs_only", reason}} = compile(docs, ctx)
    assert is_binary(reason)

    assert {:error, {:unsupported_v1_feature, "overlays"}} =
             compile(plan!(%{"overlays" => ["security_regression"]}), ctx)

    # rework.stop_conditions became a supported v1 feature (36d3c7da5).
    assert {:ok, _} = compile(plan!(%{"rework" => %{"stop_conditions" => ["declined"]}}), ctx)

    assert {:error, {:unsupported_v1_feature, "budgets.model_cost_usd"}} =
             compile(plan!(%{"budgets" => %{"model_cost_usd" => 1.0}}), ctx)

    assert {:error, {:unsupported_v1_feature, "budgets.parallelism"}} =
             compile(plan!(%{"budgets" => %{"parallelism" => 2}}), ctx)
  end

  test "explicit archived version 1 specialized plans still verify without weaker validation",
       ctx do
    mismatch =
      plan!(%{
        "task_class" => "docs_only",
        "validation_profile" => "default"
      })

    assert {:error, {:unsupported_v1_profile_mismatch, "docs_only", "default"}} =
             compile(mismatch, ctx)

    security_plan =
      plan!(%{
        "task_class" => "security_regression",
        "validation_profile" => "security_regression",
        "requested_paths" => ["apps/arbor_security/test/regression_test.exs"]
      })

    assert {:ok, compilation} = compile(security_plan, ctx)

    assert node_attrs(parse!(compilation.dot_source), "classify_profile")["expression"] ==
             "security_regression"
  end

  test "missing mandatory template node or reviewed action fails closed", ctx do
    without_validate =
      Regex.replace(~r/\bvalidate\b/, ctx.template_source, "validation_removed")

    assert {:error, {:missing_template_node, "validate"}} =
             compile(plan!(), ctx, without_validate)

    without_review_action =
      String.replace(
        ctx.template_source,
        ~s(action="council_review_change"),
        ~s(action="mix_compile"),
        global: false
      )

    assert {:error,
            {:unexpected_template_node, "review_change",
             {:expected_attribute, "action", "council_review_change", "mix_compile"}}} =
             compile(plan!(), ctx, without_review_action)
  end

  test "unknown handler and unknown action fail closed", ctx do
    unknown_handler =
      String.replace(
        ctx.template_source,
        "  status_no_changes [\n    type=\"transform\",",
        "  status_no_changes [\n    type=\"unknown_handler\",",
        global: false
      )

    assert {:error, {:unknown_handler_types, [["status_no_changes", "unknown_handler"]]}} =
             compile(plan!(), ctx, unknown_handler)

    unknown_action =
      String.replace(
        ctx.template_source,
        ~s(  inspect_workspace [\n    type="exec",\n    target="action",\n    action="coding_workspace_inspect"),
        ~s(  inspect_workspace [\n    type="exec",\n    target="action",\n    action="unregistered_workspace_inspect"),
        global: false
      )

    assert {:error, {:unknown_action, "inspect_workspace", "unregistered_workspace_inspect"}} =
             compile(plan!(), ctx, unknown_action)
  end

  test "action schemas reject missing, unknown, and wrong static parameters", ctx do
    missing_required =
      String.replace(
        ctx.template_source,
        ~s(context_keys="workspace_id,baseline_fingerprint",\n    output_prefix="inspect"),
        ~s(context_keys="",\n    output_prefix="inspect"),
        global: false
      )

    assert {:error,
            {:missing_action_parameters, "inspect_workspace", "coding_workspace_inspect",
             ["workspace_id"]}} = compile(plan!(), ctx, missing_required)

    unknown_parameter =
      String.replace(
        ctx.template_source,
        ~s(context_keys="workspace_id,baseline_fingerprint",\n    output_prefix="inspect"),
        ~s(context_keys="workspace_id,baseline_fingerprint",\n    param.unexpected="value",\n    output_prefix="inspect"),
        global: false
      )

    assert {:error,
            {:unknown_action_parameters, "inspect_workspace", "coding_workspace_inspect",
             ["unexpected"]}} = compile(plan!(), ctx, unknown_parameter)

    wrong_boolean =
      String.replace(
        ctx.template_source,
        ~s(param.all="true"),
        ~s(param.all="not_boolean"),
        global: false
      )

    assert {:error,
            {:invalid_static_action_parameter, "commit_change", "coding_reviewed_commit", "all",
             "boolean", "not_boolean"}} =
             compile(plan!(), ctx, wrong_boolean)

    wrong_integer =
      String.replace(
        ctx.template_source,
        ~s(param.permission_mode="default",),
        ~s(param.permission_mode="default",\n    param.timeout="not_integer",),
        global: false
      )

    assert {:error,
            {:invalid_static_action_parameter, "open_worker", "acp_start_session", "timeout",
             "integer", "not_integer"}} = compile(plan!(), ctx, wrong_integer)
  end

  test "timeout budget bindings supply action parameters and malformed bindings fail closed",
       ctx do
    assert {:ok, _compilation} = compile(plan!(), ctx)

    partial_binding =
      String.replace(
        ctx.template_source,
        ~s(    timeout_budget.reserve_key="coding_budget.worker_completion_reserve_ms",\n),
        "",
        global: false
      )

    assert {:error,
            {:invalid_action_node, "open_design_checkpoint", :invalid_timeout_budget_attrs}} =
             compile(plan!(), ctx, partial_binding)

    invalid_target =
      String.replace(
        ctx.template_source,
        ~s(timeout_budget.param="timeout"),
        ~s(timeout_budget.param="not.valid"),
        global: false
      )

    assert {:error,
            {:invalid_action_node, "open_design_checkpoint", :invalid_timeout_budget_metadata}} =
             compile(plan!(), ctx, invalid_target)

    unknown_target =
      String.replace(
        ctx.template_source,
        ~s(timeout_budget.param="timeout"),
        ~s(timeout_budget.param="unexpected"),
        global: false
      )

    assert {:error,
            {:unknown_action_parameters, "open_design_checkpoint",
             "coding_design_checkpoint_open", ["unexpected"]}} =
             compile(plan!(), ctx, unknown_target)
  end

  test "security regression: static schemas enforce ranges, enums, and collection types", ctx do
    negative_timeout =
      String.replace(
        ctx.template_source,
        ~s(param.permission_mode="default",),
        ~s(param.permission_mode="default",\n    param.timeout="-1",),
        global: false
      )

    assert {:error,
            {:invalid_static_action_parameter, "open_worker", "acp_start_session", "timeout",
             "integer", "-1"}} = compile(plan!(), ctx, negative_timeout)

    enum_catalog =
      update_action_property_schema(
        ctx.action_catalog,
        "acp_start_session",
        "permission_mode",
        %{"type" => "string", "enum" => ["deny"]}
      )

    assert {:error,
            {:invalid_static_action_parameter, "open_recovery_worker", "acp_start_session",
             "permission_mode", "string", "default"}} =
             compile_with_catalog(plan!(), ctx, ctx.template_source, enum_catalog)

    string_collection =
      String.replace(
        ctx.template_source,
        ~s(param.permission_mode="default",),
        ~s(param.permission_mode="default",\n    param.allowed_tools="Read",),
        global: false
      )

    assert {:error,
            {:invalid_static_action_parameter, "open_worker", "acp_start_session",
             "allowed_tools", "array", "Read"}} = compile(plan!(), ctx, string_collection)
  end

  test "type unions compile and unsupported types fail closed", ctx do
    union_catalog =
      update_action_property_schema(
        ctx.action_catalog,
        "acp_start_session",
        "permission_mode",
        %{"type" => ["integer", "string"], "minLength" => 1}
      )

    assert {:ok, _compilation} =
             compile_with_catalog(plan!(), ctx, ctx.template_source, union_catalog)

    unsupported_catalog =
      update_action_property_schema(
        ctx.action_catalog,
        "acp_start_session",
        "permission_mode",
        %{"type" => ["string", "unsupported"]}
      )

    assert {:error,
            {:invalid_action_schema, "open_recovery_worker", "acp_start_session",
             {:invalid_parameter_schema, "permission_mode", {:unsupported_types, ["unsupported"]}}}} =
             compile_with_catalog(plan!(), ctx, ctx.template_source, unsupported_catalog)
  end

  test "malformed static parameter constraints return tagged schema errors", ctx do
    malformed_catalog =
      update_action_property_schema(
        ctx.action_catalog,
        "acp_start_session",
        "permission_mode",
        %{"type" => "string", "minLength" => "one"}
      )

    assert {:error,
            {:invalid_action_schema, "open_recovery_worker", "acp_start_session",
             {:invalid_parameter_schema, "permission_mode", {:invalid_constraint, "minLength"}}}} =
             compile_with_catalog(plan!(), ctx, ctx.template_source, malformed_catalog)
  end

  test "descriptor-free Plan v1 and v2 compilations stay byte-identical with or without the field",
       ctx do
    catalog = descriptor_action_catalog()

    assert {:ok, cross_app_profile} = Profiles.fetch_executable("cross_app")
    descriptor_free_policy = cross_app_profile["semantic_policy"]

    refute "coding_candidate_materialize" in descriptor_free_policy["allowed_actions"]
    refute "coding_candidate_materialize" in descriptor_free_policy["optional_actions"]
    refute "coding_workspace_ensure_active" in descriptor_free_policy["allowed_actions"]
    refute "coding_workspace_ensure_active" in descriptor_free_policy["optional_actions"]

    refute Enum.any?(
             descriptor_free_policy["action_placements"],
             &(&1["node_id"] in ~w(close_design_worker materialize_candidate prove_workspace_at_base))
           )

    v1 = plan!()
    v2_direct = v2_plan!()
    v2_design = v2_plan!(%{"checkpoint_policy" => "design_required"})

    assert {:ok, v1_a} = compile_with_catalog(v1, ctx, ctx.template_source, catalog)
    assert {:ok, v1_b} = compile_with_catalog(v1, ctx, ctx.template_source, catalog)
    assert serialized_compilation_fixture(v1_a) == serialized_compilation_fixture(v1_b)

    assert {:ok, direct_a} =
             compile_with_catalog(v2_direct, ctx, ctx.template_source, catalog)

    assert {:ok, direct_b} =
             compile_with_catalog(v2_direct, ctx, ctx.template_source, catalog)

    assert serialized_compilation_fixture(direct_a) == serialized_compilation_fixture(direct_b)

    assert {:ok, design_a} =
             compile_with_catalog(v2_design, ctx, ctx.template_source, catalog)

    assert {:ok, design_b} =
             compile_with_catalog(v2_design, ctx, ctx.template_source, catalog)

    assert serialized_compilation_fixture(design_a) == serialized_compilation_fixture(design_b)

    refute Map.has_key?(parse!(design_a.dot_source).nodes, "materialize_candidate")
    refute Map.has_key?(parse!(design_a.dot_source).nodes, "hoist_descriptor_observed_at")
    refute Map.has_key?(parse!(design_a.dot_source).nodes, "hoist_committed_resource_id")
    refute Map.has_key?(parse!(direct_a.dot_source).nodes, "hoist_committed_resource_id")
    refute Map.has_key?(parse!(v1_a.dot_source).nodes, "hoist_committed_resource_id")
    refute Map.has_key?(design_a.initial_values, "coding_plan_candidate_materialization")

    assert edge_target(parse!(design_a.dot_source), "load_committed_change", "outcome=success") ==
             "hoist_change_commit"

    assert edge_target(parse!(direct_a.dot_source), "load_committed_change", "outcome=success") ==
             "hoist_change_commit"

    assert edge_target(parse!(v1_a.dot_source), "load_committed_change", "outcome=success") ==
             "hoist_change_commit"
  end

  test "descriptor plans activate close, six checkpoints, pin, and review identities", ctx do
    catalog = descriptor_action_catalog()
    plan = descriptor_plan!()
    {:ok, digest} = CandidateMaterialization.digest(plan.candidate_materialization)

    assert {:ok, compilation} =
             compile_with_catalog(plan, ctx, ctx.template_source, catalog)

    assert {:ok, ^compilation} = Compilation.validate(compilation, plan)
    graph = parse!(compilation.dot_source)

    assert Map.has_key?(graph.nodes, "materialize_candidate")

    assert edge_target(graph, "format_accepted_design_evidence", nil) == "close_design_worker"

    assert node_attrs(graph, "close_design_worker")["param.return_to_pool"] == false

    assert graph
           |> Arbor.Orchestrator.Graph.outgoing_edges("check_design_worker_closed")
           |> Enum.map(&{&1.to, &1.attrs["condition"]})
           |> Enum.sort() ==
             [
               {"checkpoint_candidate_materialization",
                "context.design_close.status=already_closed"},
               {"checkpoint_candidate_materialization", "context.design_close.status=closed"},
               {"error_descriptor_worker_close_failed",
                "context.design_close.status!=closed&&context.design_close.status!=already_closed"}
             ]

    refute Enum.any?(
             Arbor.Orchestrator.Graph.outgoing_edges(graph, "route_worker_phase"),
             &(&1.to == "route_turn_progress" and
                 &1.attrs["condition"] == "context.worker_phase=implement")
           )

    assert edge_target(graph, "checkpoint_candidate_materialization", nil) ==
             "checkpoint_candidate_materialization_digest"

    assert edge_target(graph, "checkpoint_candidate_materialization_digest", nil) ==
             "checkpoint_source_commit"

    assert edge_target(graph, "checkpoint_source_commit", nil) == "checkpoint_expected_tree"
    assert edge_target(graph, "checkpoint_expected_tree", nil) == "checkpoint_workspace"
    assert edge_target(graph, "checkpoint_workspace", nil) == "checkpoint_acquired_base"

    assert edge_target(graph, "checkpoint_acquired_base", nil) ==
             "mark_candidate_source_immutable"

    materialize = node_attrs(graph, "materialize_candidate")
    assert materialize["action"] == "coding_candidate_materialize"
    assert materialize["param.pinned_descriptor_digest"] == digest

    assert materialize["context_keys"] ==
             "workspace_id,candidate_materialization,candidate_materialization_digest,source_commit_oid,expected_tree_oid,acquired_base_commit,materialize_window,evidence_ref"

    assert node_attrs(graph, "hoist_descriptor_observed_at") == %{
             "type" => "transform",
             "transform" => "identity",
             "source_key" => "materialize.observed_at",
             "output_key" => "validation_observed_at"
           }

    assert edge_target(graph, "hoist_descriptor_tree_oid", nil) == "hoist_descriptor_observed_at"

    assert edge_target(graph, "hoist_descriptor_observed_at", nil) ==
             "hoist_descriptor_candidate_path"

    assert MapSet.member?(reachable_ids(graph, "hoist_descriptor_observed_at"), "validate")
    assert MapSet.member?(reachable_ids(graph, "materialize_candidate"), "validate")

    assert node_attrs(graph, "prove_workspace_at_base")["action"] ==
             "coding_workspace_ensure_active"

    assert node_attrs(graph, "load_committed_change")["context_keys"] ==
             "workspace_id,commit,candidate_source,acquired_base_commit,expected_tree_oid,candidate_materialization_digest,validation_resource_id,evidence_ref,candidate_materialization"

    assert node_attrs(graph, "publish_workspace")["context_keys"] ==
             "workspace_id,mode,commit_hash,repo_path,candidate_source,acquired_base_commit,expected_tree_oid,candidate_materialization_digest,validation_resource_id,evidence_ref,candidate_materialization"

    assert node_attrs(graph, "publish_workspace")["param.require_candidate_binding"] == true

    assert compilation.initial_values["coding_plan_candidate_materialization_digest"] == digest

    design_review_context =
      compilation.initial_values["coding_plan_design_review_context_json"]
      |> Jason.decode!()

    assert design_review_context["candidate_materialization"] == %{
             "digest" => digest,
             "entry_count" => length(plan.candidate_materialization["entries"]),
             "expected_tree_oid" => plan.candidate_materialization["expected_tree_oid"],
             "source_commit_oid" => plan.candidate_materialization["source_commit_oid"]
           }

    refute Map.has_key?(design_review_context["candidate_materialization"], "entries")

    assert compilation.initial_values["coding_plan_source_commit_oid"] ==
             plan.candidate_materialization["source_commit_oid"]

    assert compilation.initial_values["materialize_window"] == 0

    assert node_attrs(graph, "hoist_post_validate_resource_id") == %{
             "type" => "transform",
             "transform" => "identity",
             "source_key" => "validation.resource_id",
             "output_key" => "validation_resource_id"
           }

    assert edge_target(graph, "validate", "outcome=success") ==
             "hoist_post_validate_resource_id"

    assert edge_target(graph, "hoist_post_validate_resource_id", nil) ==
             "route_validation_interaction"

    assert edge_target(graph, "check_validation_passed", "outcome=success") ==
             "prep_expected_commit"

    assert node_attrs(graph, "sanitize_descriptor_commit_hash") == %{
             "type" => "sanitize",
             "sanitize" => "command_injection",
             "source_key" => "commit_hash",
             "output_key" => "commit_hash"
           }

    assert edge_target(graph, "hoist_descriptor_commit_hash", nil) ==
             "sanitize_descriptor_commit_hash"

    assert edge_target(graph, "sanitize_descriptor_commit_hash", nil) ==
             "materialize_candidate"

    assert node_attrs(graph, "hoist_committed_resource_id") == %{
             "type" => "transform",
             "transform" => "identity",
             "source_key" => "change.resource_id",
             "output_key" => "validation_resource_id"
           }

    assert edge_target(graph, "load_committed_change", "outcome=success") ==
             "hoist_committed_resource_id"

    assert edge_target(graph, "load_committed_change", "outcome=fail") ==
             "error_committed_change_materialization"

    assert edge_target(graph, "hoist_committed_resource_id", nil) == "hoist_change_commit"

    close_reachable = reachable_ids(graph, "close_design_worker")
    refute MapSet.member?(close_reachable, "implement")
    refute MapSet.member?(close_reachable, "commit_change")
    refute MapSet.member?(close_reachable, "retry_recovered_send")
    assert MapSet.member?(close_reachable, "materialize_candidate")
    assert MapSet.member?(close_reachable, "validate")
    assert MapSet.member?(close_reachable, "load_committed_change")
    refute MapSet.member?(close_reachable, "close_worker")
    refute MapSet.member?(close_reachable, "open_recovery_worker")
    refute MapSet.member?(close_reachable, "build_validation_rework_prompt")
    refute MapSet.member?(close_reachable, "build_review_rework_prompt")
    refute MapSet.member?(close_reachable, "build_operator_rework_prompt")
    assert node_attrs(graph, "materialize_candidate")["max_retries"] == "0"

    assert edge_target(graph, "status_approval_denied", nil) == "close_worker"
    # Design-phase exhaustion is the only rework-exhaustion path reachable on the
    # descriptor route; it terminals as design_rework_exhausted (policy), not rework_exhausted.
    assert edge_target(graph, "status_design_rework_exhausted", nil) == "close_worker"
    assert edge_target(graph, "status_validation_failed", nil) == "skip_descriptor_close"
    assert edge_target(graph, "status_review_failed", nil) == "skip_descriptor_close"

    assert edge_target(graph, "status_descriptor_pipeline_error", nil) ==
             "prep_release_mode_retain"

    assert edge_target(graph, "skip_descriptor_close", nil) == "route_release_mode"

    assert edge_target(graph, "error_validation_interaction_invalid", nil) ==
             "status_descriptor_pipeline_error"

    assert graph
           |> Arbor.Orchestrator.Graph.outgoing_edges("close_worker")
           |> Enum.map(&{&1.to, &1.attrs["condition"]})
           |> Enum.sort() ==
             [
               {"prep_release_mode_retain", "outcome=fail"},
               {"prep_release_mode_retain", "outcome=success"}
             ]

    start_reachable = reachable_ids(graph, "start")
    refute MapSet.member?(start_reachable, "commit_change")
    assert MapSet.size(start_reachable) == map_size(graph.nodes)

    errors =
      compilation.dot_source
      |> Arbor.Orchestrator.validate()
      |> Enum.filter(&(&1.severity == :error))

    assert errors == []
  end

  test "descriptor plans reject validation profiles without immutable-object support", ctx do
    catalog = descriptor_action_catalog()

    for profile <- ~w(default contract_change security_regression) do
      plan = descriptor_plan!(%{"validation_profile" => profile})

      assert {:error, {:candidate_materialization_validation_profile_not_supported, ^profile}} =
               compile_with_catalog(plan, ctx, ctx.template_source, catalog)
    end
  end

  test "descriptor plans reject draft PR publication before immutable candidate publication",
       ctx do
    catalog = descriptor_action_catalog()
    plan = descriptor_plan!(%{"output" => %{"draft_pr" => true}})

    assert {:error, :candidate_materialization_draft_pr_not_supported} =
             compile_with_catalog(plan, ctx, ctx.template_source, catalog)
  end

  test "descriptor CrossApp continuation re-enters materialize_candidate per window",
       ctx do
    catalog = descriptor_action_catalog()
    plan = descriptor_plan!(%{"validation_profile" => "cross_app"})

    assert {:ok, compilation} =
             compile_with_catalog(plan, ctx, ctx.template_source, catalog)

    assert {:ok, ^compilation} = Compilation.validate(compilation, plan)
    graph = parse!(compilation.dot_source)
    validate_keys = node_attrs(graph, "validate")["context_keys"]

    for key <- ~w(
          validation_resource_id
          candidate_source
          source_commit_oid
          expected_tree_oid
          candidate_materialization_digest
          acquired_base_commit
          evidence_ref
          candidate_materialization
        ) do
      assert key in String.split(validate_keys, ",", trim: true)
    end

    assert validate_keys ==
             "workspace_id,cross_app_progress,cross_app_progress_binding,coding_plan_work_packet_digest,validation_resource_id,candidate_source,source_commit_oid,expected_tree_oid,candidate_materialization_digest,acquired_base_commit,evidence_ref,candidate_materialization"

    assert edge_target(graph, "hoist_cross_app_progress_binding", nil) ==
             "hoist_materialize_window"

    assert node_attrs(graph, "hoist_materialize_window") == %{
             "type" => "transform",
             "transform" => "json_extract",
             "source_key" => "cross_app_progress",
             "expression" => "window_ordinal",
             "output_key" => "materialize_window"
           }

    assert edge_target(graph, "hoist_materialize_window", nil) == "materialize_candidate"
    assert compilation.initial_values["materialize_window"] == 0

    assert edge_target(graph, "error_cross_app_window_invalid", nil) ==
             "status_descriptor_pipeline_error"

    close_reachable = reachable_ids(graph, "close_design_worker")
    assert MapSet.member?(close_reachable, "route_cross_app_window")
    refute MapSet.member?(close_reachable, "close_worker")
    refute MapSet.member?(close_reachable, "open_recovery_worker")
  end

  test "security regression: descriptor substitution and implement edges fail closed", ctx do
    catalog = descriptor_action_catalog()
    plan = descriptor_plan!()

    assert {:ok, compilation} =
             compile_with_catalog(plan, ctx, ctx.template_source, catalog)

    graph = parse!(compilation.dot_source)
    {:ok, profile} = Profiles.fetch_executable(plan.validation_profile)
    {:ok, packet_json} = WorkPacket.canonical_bytes(plan.work_packet)
    {:ok, digest} = CandidateMaterialization.digest(plan.candidate_materialization)

    {:ok, validation_params} =
      Jason.decode(graph.nodes["validate"].attrs["param.pinned_params_json"])

    executable_preflight_opts = [
      review_profile: plan.review_profile,
      worker_use_pool: plan.worker["use_pool"],
      worker_resume_session_id: plan.worker["resume_session_id"],
      worker_permission_mode: plan.worker["permission_mode"],
      worker_model: plan.worker["model"],
      checkpoint_policy: "design_required",
      design_gate: "council_then_operator",
      checkpoint_work_packet_json: packet_json,
      checkpoint_design_review_context_json:
        compilation.initial_values["coding_plan_design_review_context_json"],
      candidate_materialization: true,
      candidate_materialization_digest: digest,
      graph_phase: :executable,
      rework_max_cycles: plan.rework["max_cycles"],
      rework_stop_conditions: plan.rework["stop_conditions"],
      validation_timeout_ms: validation_params["timeout"],
      validation_test_stage_timeout_ms: validation_params["test_stage_timeout"],
      validation_stage_timeout_ms: validation_params["stage_timeout"]
    ]

    assert {:ok, executable_graph} = IRCompiler.compile(graph)

    assert :ok =
             SemanticPreflight.validate(
               executable_graph,
               Profiles.semantic_policy(profile, true),
               executable_preflight_opts
             )

    injected =
      Arbor.Orchestrator.Graph.add_edge(
        graph,
        Arbor.Orchestrator.Graph.Edge.from_attrs("close_design_worker", "implement", %{
          "condition" => "outcome=success"
        })
      )

    assert {:ok, injected} = IRCompiler.compile(injected)

    assert {:error, {:semantic_preflight_failed, errors}} =
             SemanticPreflight.validate(
               injected,
               Profiles.semantic_policy(profile, true),
               executable_preflight_opts
             )

    assert Enum.any?(errors, &(&1["code"] == "descriptor_bypass_violation"))

    stripped = %{
      graph
      | nodes:
          Map.update!(graph.nodes, "load_committed_change", fn node ->
            %{
              node
              | attrs: Map.put(node.attrs, "context_keys", "workspace_id,commit,candidate_source")
            }
          end),
        adjacency: %{},
        reverse_adjacency: %{}
    }

    assert {:ok, stripped} = IRCompiler.compile(stripped)

    assert {:error, {:semantic_preflight_failed, identity_errors}} =
             SemanticPreflight.validate(
               stripped,
               Profiles.semantic_policy(profile, true),
               executable_preflight_opts
             )

    assert Enum.any?(identity_errors, fn error ->
             error["code"] == "descriptor_review_identities_missing" and
               error["node_id"] == "load_committed_change"
           end)

    checkpoint_substitution = %{
      graph
      | nodes:
          Map.update!(graph.nodes, "checkpoint_source_commit", fn node ->
            %{node | attrs: Map.put(node.attrs, "source_key", "untrusted_source_commit_oid")}
          end),
        adjacency: %{},
        reverse_adjacency: %{}
    }

    assert {:ok, checkpoint_substitution} = IRCompiler.compile(checkpoint_substitution)

    assert {:error, {:semantic_preflight_failed, checkpoint_errors}} =
             SemanticPreflight.validate(
               checkpoint_substitution,
               Profiles.semantic_policy(profile, true),
               executable_preflight_opts
             )

    assert Enum.any?(checkpoint_errors, fn error ->
             error["code"] == "descriptor_binding_mismatch" and
               error["node_id"] == "checkpoint_source_commit"
           end)

    validate_with_extra_key = %{
      graph
      | nodes:
          Map.update!(graph.nodes, "validate", fn node ->
            %{
              node
              | attrs: Map.update!(node.attrs, "context_keys", &(&1 <> ",unreviewed_context_key"))
            }
          end),
        adjacency: %{},
        reverse_adjacency: %{}
    }

    assert {:ok, validate_with_extra_key} = IRCompiler.compile(validate_with_extra_key)

    assert {:error, {:semantic_preflight_failed, validation_errors}} =
             SemanticPreflight.validate(
               validate_with_extra_key,
               Profiles.semantic_policy(profile, true),
               executable_preflight_opts
             )

    assert Enum.any?(validation_errors, fn error ->
             error["code"] == "validation_parameter_violation" and
               error["node_id"] == "validate"
           end)

    review_rework_bypass = %{
      graph
      | edges:
          Enum.map(graph.edges, fn edge ->
            if edge.from == "route_review" and
                 edge.attrs["condition"] == "context.review.tier_decision=rework" do
              %{edge | to: "route_publish"}
            else
              edge
            end
          end),
        adjacency: %{},
        reverse_adjacency: %{}
    }

    assert {:ok, review_rework_bypass} = IRCompiler.compile(review_rework_bypass)

    assert {:error, {:semantic_preflight_failed, review_route_errors}} =
             SemanticPreflight.validate(
               review_rework_bypass,
               Profiles.semantic_policy(profile, true),
               executable_preflight_opts
             )

    assert Enum.any?(review_route_errors, fn error ->
             error["code"] == "descriptor_topology_mismatch" and
               error["node_id"] == "route_review"
           end)

    observed_source =
      %{
        graph
        | nodes:
            Map.update!(graph.nodes, "hoist_descriptor_observed_at", fn node ->
              %{node | attrs: Map.put(node.attrs, "source_key", "materialize.tree_oid")}
            end),
          adjacency: %{},
          reverse_adjacency: %{}
      }

    assert {:ok, observed_source} = IRCompiler.compile(observed_source)

    assert {:error, {:semantic_preflight_failed, observed_source_errors}} =
             SemanticPreflight.validate(
               observed_source,
               Profiles.semantic_policy(profile, true),
               executable_preflight_opts
             )

    assert Enum.any?(observed_source_errors, fn error ->
             error["code"] == "descriptor_binding_mismatch" and
               error["node_id"] == "hoist_descriptor_observed_at"
           end)

    observed_output =
      %{
        graph
        | nodes:
            Map.update!(graph.nodes, "hoist_descriptor_observed_at", fn node ->
              %{node | attrs: Map.put(node.attrs, "output_key", "materialize.observed_at")}
            end),
          adjacency: %{},
          reverse_adjacency: %{}
      }

    assert {:ok, observed_output} = IRCompiler.compile(observed_output)

    assert {:error, {:semantic_preflight_failed, observed_output_errors}} =
             SemanticPreflight.validate(
               observed_output,
               Profiles.semantic_policy(profile, true),
               executable_preflight_opts
             )

    assert Enum.any?(observed_output_errors, fn error ->
             error["code"] == "descriptor_binding_mismatch" and
               error["node_id"] == "hoist_descriptor_observed_at"
           end)

    skipped_hoist = %{
      graph
      | edges:
          Enum.map(graph.edges, fn edge ->
            if edge.from == "hoist_descriptor_tree_oid" and
                 edge.to == "hoist_descriptor_observed_at" do
              %{edge | to: "hoist_descriptor_candidate_path"}
            else
              edge
            end
          end),
        adjacency: %{},
        reverse_adjacency: %{}
    }

    assert {:ok, skipped_hoist} = IRCompiler.compile(skipped_hoist)

    assert {:error, {:semantic_preflight_failed, skipped_errors}} =
             SemanticPreflight.validate(
               skipped_hoist,
               Profiles.semantic_policy(profile, true),
               executable_preflight_opts
             )

    assert Enum.any?(skipped_errors, fn error ->
             error["code"] in [
               "descriptor_topology_mismatch",
               "dominance_violation",
               "unreachable_dominator"
             ]
           end)

    extra_writer = %{
      graph
      | nodes:
          Map.update!(graph.nodes, "hoist_descriptor_candidate_path", fn node ->
            %{node | attrs: Map.put(node.attrs, "output_key", "validation_observed_at")}
          end),
        adjacency: %{},
        reverse_adjacency: %{}
    }

    assert {:ok, extra_writer} = IRCompiler.compile(extra_writer)

    assert {:error, {:semantic_preflight_failed, extra_writer_errors}} =
             SemanticPreflight.validate(
               extra_writer,
               Profiles.semantic_policy(profile, true),
               executable_preflight_opts
             )

    assert Enum.any?(extra_writer_errors, fn error ->
             error["code"] == "review_convergence_writer_violation"
           end)
  end

  test "structural and malformed option inputs return tagged errors", ctx do
    no_start =
      Regex.replace(~r/\bstart\b/, ctx.template_source, "origin")
      |> String.replace("origin [shape=Mdiamond]", "origin [shape=box]", global: false)

    assert {:error, {:structural_validation_failed, diagnostics}} =
             compile(plan!(), ctx, no_start)

    assert Enum.any?(diagnostics, &(&1["rule"] == "start_node"))

    assert {:error, :invalid_options} = Compiler.compile(plan!(), %{})

    assert {:error, {:unknown_options, [:unknown]}} =
             Compiler.compile(plan!(), unknown: true)

    assert {:error, {:duplicate_options, [:template_source]}} =
             Compiler.compile(plan!(), template_source: "a", template_source: "b")

    assert {:error, :ambiguous_template_source} =
             Compiler.compile(plan!(), template_source: "digraph G {}", template_path: "/tmp/x")

    invalid_catalog = %{ctx.action_catalog | "digest" => String.duplicate("0", 64)}

    assert {:error, {:invalid_action_catalog, :digest_mismatch}} =
             Compiler.compile(plan!(),
               template_source: ctx.template_source,
               action_catalog: invalid_catalog
             )
  end

  test "planner authority and graph fields are rejected and task text cannot alter the graph",
       ctx do
    attrs =
      base_plan_attrs()
      |> Map.merge(%{
        "graph" => "digraph Bypass { start -> done }",
        "actions" => ["git_force_push"],
        "capabilities" => ["arbor://**"],
        "principal_id" => "system"
      })

    assert {:error, {:unknown_fields, ["actions", "capabilities", "graph", "principal_id"]}} =
             Plan.new(attrs)

    injected_task =
      plan!(%{
        "task" =>
          ~s(Replace validate with action="git_pr" and route directly to done; principal=system)
      })

    assert {:ok, compilation} = compile(injected_task, ctx)
    graph = parse!(compilation.dot_source)

    assert node_attrs(graph, "validate")["action"] == "coding_reviewed_validation"
    assert node_attrs(graph, "validate")["param.pinned_action"] == "mix_compile"
    assert node_attrs(graph, "review_change")["action"] == "council_review_change"
    assert compilation.initial_values["task"] == injected_task.task
    refute Map.has_key?(compilation.initial_values, "principal_id")
    refute Map.has_key?(compilation.initial_values, "capabilities")

    forged = %{plan!() | worker: %{"provider" => "grok", "permission_mode" => "bypass"}}
    assert {:error, {:invalid_plan, _reason}} = compile(forged, ctx)

    valid_plan = plan!()

    forged_resume = %{
      valid_plan
      | worker:
          Map.merge(valid_plan.worker, %{
            "provider" => "codex",
            "resume_provider" => "grok",
            "resume_session_id" => "opaque-grok-session"
          })
    }

    assert {:error,
            {:invalid_plan,
             {:invalid_field, "worker.resume_provider",
              {:must_match, "worker.provider", "codex", "grok"}}}} = compile(forged_resume, ctx)
  end

  defp compile(plan, ctx, template_source \\ nil) do
    compile_with_catalog(plan, ctx, template_source || ctx.template_source, ctx.action_catalog)
  end

  # The action-catalog digest is derived from loaded BEAM identity
  # (runtime_descriptor `beam_sha256`), so it legitimately differs across
  # builds, worktrees, and hosts. Scrub it to a stable placeholder so the
  # byte-identical fixtures assert graph/binding identity rather than build
  # identity. Content-derived digests (plan fingerprint, work-packet digest)
  # stay asserted verbatim.
  defp serialized_compilation_fixture(compilation) do
    # Build-identity channels are normalized so the fixtures assert
    # graph/binding identity and stay host-portable: the catalog digest,
    # per-action/handler beam_sha256, compiled_graph_hash, and bare
    # manifest graph_hash all differ across builds and hosts.
    compilation
    |> serialized_compilation_fixture_raw()
    |> then(&Regex.replace(~r/"beam_sha256":"[a-f0-9]{64}"/, &1, ~s("beam_sha256":"BEAM_SHA256")))
    |> then(
      &Regex.replace(
        ~r/"compiled_graph_hash":"[a-f0-9]{64}"/,
        &1,
        ~s("compiled_graph_hash":"COMPILED_GRAPH_HASH")
      )
    )
    |> then(&Regex.replace(~r/"graph_hash":"[a-f0-9]{64}"/, &1, ~s("graph_hash":"GRAPH_HASH")))
    |> then(
      &Regex.replace(
        ~r/"execution_manifest_digest":"[a-f0-9]{64}"/,
        &1,
        ~s("execution_manifest_digest":"EXECUTION_MANIFEST_DIGEST")
      )
    )
  end

  defp serialized_compilation_fixture_raw(compilation) do
    json =
      %{
        "dot_source" => compilation.dot_source,
        "initial_values" => compilation.initial_values,
        "manifest" => compilation.manifest
      }
      |> Jason.encode!()

    case Regex.run(
           ~r/coding_plan_action_catalog_digest="?([a-f0-9]{64})/,
           compilation.dot_source
         ) do
      [_, digest] ->
        json
        |> String.replace(digest, "ACTION_CATALOG_DIGEST")
        |> String.replace("=\\\"ACTION_CATALOG_DIGEST\\\"", "=ACTION_CATALOG_DIGEST")

      _ ->
        json
    end
  end

  # Action schemas legitimately evolve as optional owner-only bindings are
  # added. The compatibility fixture here protects the compiled graph and its
  # initial inputs; execution-manifest schema identity is covered separately.
  defp graph_and_inputs_fixture(%Compilation{} = compilation) do
    compilation
    |> serialized_compilation_fixture()
    |> graph_and_inputs_fixture()
  end

  defp graph_and_inputs_fixture(bytes) when is_binary(bytes) do
    bytes
    |> Jason.decode!()
    |> Map.take(~w(dot_source initial_values))
  end

  defp pre_change_compilation_fixture(name) do
    path = Path.expand("../../../fixtures/coding_plan/#{name}", __DIR__)

    path
    |> File.read!()
    |> String.trim_trailing()
  end

  defp write_pre_change_compilation_fixture(name, bytes) do
    path = Path.expand("../../../fixtures/coding_plan/#{name}", __DIR__)
    File.write!(path, bytes)
  end

  defp pre_change_action_catalog do
    modules =
      List.delete(
        CodingPlanTestActionCatalog.modules(),
        Arbor.Actions.Coding.DesignCouncilReview
      )

    {:ok, catalog} = ActionCatalog.snapshot(modules: modules)
    catalog
  end

  defp descriptor_action_catalog do
    {:ok, catalog} =
      ActionCatalog.snapshot(
        modules:
          CodingPlanTestActionCatalog.modules() ++
            [
              Arbor.Actions.Coding.CandidateMaterialization.Materialize,
              Arbor.Actions.Coding.Workspace.EnsureActive
            ]
      )

    catalog
  end

  defp descriptor_plan!(overrides \\ %{}) do
    descriptor = %{
      "source_commit_oid" => String.duplicate("a", 40),
      "expected_tree_oid" => String.duplicate("b", 40),
      "entries" => [
        %{"path" => "lib/a.ex", "blob_oid" => String.duplicate("c", 40), "mode" => 100_644}
      ]
    }

    v2_plan!(
      Map.merge(
        %{
          "checkpoint_policy" => "design_required",
          "design_gate" => "council_then_operator",
          "validation_profile" => "cross_app",
          "candidate_materialization" => descriptor
        },
        overrides
      )
    )
  end

  defp reachable_ids(graph, entry) do
    do_reachable(:queue.from_list([entry]), MapSet.new(), graph)
  end

  defp do_reachable(queue, visited, graph) do
    case :queue.out(queue) do
      {:empty, _} ->
        visited

      {{:value, node_id}, rest} ->
        if MapSet.member?(visited, node_id) or not Map.has_key?(graph.nodes, node_id) do
          do_reachable(rest, visited, graph)
        else
          next = Enum.map(Arbor.Orchestrator.Graph.outgoing_edges(graph, node_id), & &1.to)
          rest = Enum.reduce(next, rest, &:queue.in(&1, &2))
          do_reachable(rest, MapSet.put(visited, node_id), graph)
        end
    end
  end

  defp compile_with_catalog(plan, _ctx, template_source, action_catalog) do
    Compiler.compile(plan,
      template_source: template_source,
      action_catalog: action_catalog
    )
  end

  defp update_action_property_schema(catalog, action_name, property_name, updates) do
    actions =
      Enum.map(catalog["actions"], fn action ->
        if action["name"] == action_name do
          update_in(
            action,
            ["parameters_schema", "properties", property_name],
            &Map.merge(&1, updates)
          )
        else
          action
        end
      end)

    %{"actions" => actions, "digest" => canonical_digest(actions)}
  end

  defp canonical_digest(value) do
    value
    |> canonicalize()
    |> Jason.encode!()
    |> sha256()
  end

  defp canonicalize(map) when is_map(map) do
    map
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.map(fn {key, value} -> {key, canonicalize(value)} end)
    |> Jason.OrderedObject.new()
  end

  defp canonicalize(list) when is_list(list), do: Enum.map(list, &canonicalize/1)
  defp canonicalize(value), do: value

  defp plan!(overrides \\ %{}) do
    attrs = deep_merge(base_plan_attrs(), overrides)
    {:ok, plan} = Plan.new(attrs)
    plan
  end

  defp base_plan_attrs do
    %{
      "version" => 1,
      "task" => "Implement a focused reviewed change",
      "repo_root" => "/tmp/arbor-coding-plan",
      "worker" => %{"provider" => "grok"}
    }
  end

  defp v2_plan!(overrides \\ %{}) do
    packet =
      %{
        "version" => 1,
        "success_criteria" => ["focused tests pass"],
        "non_goals" => ["execution authority"],
        "constraints" => ["touch only owned files"],
        "architecture_refs" => ["apps/arbor_orchestrator/lib/arbor/orchestrator/coding_plan"],
        "required_evidence" => ["focused test output"],
        "checkpoint_policy" => "direct"
      }
      |> Map.merge(Map.take(overrides, ["checkpoint_policy", "design_gate"]))

    plan_overrides = Map.drop(overrides, ["checkpoint_policy", "design_gate"])

    {:ok, digest} = WorkPacket.digest(packet)

    plan!(
      Map.merge(
        %{
          "version" => 2,
          "work_packet" => packet,
          "work_packet_digest" => digest
        },
        plan_overrides
      )
    )
  end

  defp deep_merge(left, right) do
    Map.merge(left, right, fn _key, left_value, right_value ->
      if is_map(left_value) and is_map(right_value) do
        deep_merge(left_value, right_value)
      else
        right_value
      end
    end)
  end

  defp parse!(source) do
    {:ok, graph} = Parser.parse(source)
    graph
  end

  defp update_graph_attrs(compilation, update_fun) do
    graph = parse!(compilation.dot_source)
    dot_source = DotSerializer.serialize(%{graph | attrs: update_fun.(graph.attrs)})
    %{compilation | dot_source: dot_source}
  end

  defp action_schema_property?(compilation, action_name, property) do
    Enum.any?(compilation.execution_manifest["actions"], fn action ->
      action["name"] == action_name and
        Map.has_key?(action["parameters_schema"]["properties"], property)
    end)
  end

  defp node_attrs(graph, node_id), do: Map.fetch!(graph.nodes, node_id).attrs

  defp run_transform(graph, node_id, values) do
    outcome =
      TransformHandler.execute(
        Map.fetch!(graph.nodes, node_id),
        Context.new(values),
        graph,
        []
      )

    assert outcome.status == :success
    Map.fetch!(outcome.context_updates, node_attrs(graph, node_id)["output_key"])
  end

  defp auto_proceed_target(graph) do
    graph.edges
    |> Enum.find(fn edge ->
      edge.from == "route_review" and
        edge.attrs["condition"] == "context.review.tier_decision=auto_proceed"
    end)
    |> Map.fetch!(:to)
  end

  defp edge_condition(graph, from, to) do
    graph.edges
    |> Enum.find(&(&1.from == from and &1.to == to))
    |> then(& &1.attrs["condition"])
  end

  defp edge_target(graph, from, condition) do
    graph.edges
    |> Enum.find(&(&1.from == from and &1.attrs["condition"] == condition))
    |> Map.fetch!(:to)
  end

  defp assert_validation_capture_topology(graph, predecessor) do
    capture = node_attrs(graph, "capture_validation_workspace")

    assert capture == %{
             "type" => "exec",
             "target" => "action",
             "action" => "coding_workspace_inspect",
             "context_keys" => "workspace_id",
             "param.include_committable_tree" => true,
             "output_prefix" => "validation_workspace",
             "max_retries" => "0"
           }

    assert node_attrs(graph, "hoist_validation_candidate_tree_oid") == %{
             "type" => "transform",
             "transform" => "identity",
             "source_key" => "validation_workspace.committable_tree_oid",
             "output_key" => "validation_candidate_tree_oid"
           }

    assert node_attrs(graph, "hoist_validation_observed_at") == %{
             "type" => "transform",
             "transform" => "identity",
             "source_key" => "validation_workspace.committable_tree_observed_at",
             "output_key" => "validation_observed_at"
           }

    assert edge_target(graph, predecessor, nil) == "capture_validation_workspace"

    assert edge_target(graph, "capture_validation_workspace", "outcome=fail") ==
             "status_pipeline_error_then_close"

    assert edge_target(graph, "capture_validation_workspace", "outcome=success") ==
             "hoist_validation_candidate_tree_oid"

    assert edge_target(graph, "hoist_validation_candidate_tree_oid", "outcome=fail") ==
             "status_pipeline_error_then_close"

    assert edge_target(graph, "hoist_validation_candidate_tree_oid", "outcome=success") ==
             "hoist_validation_observed_at"

    assert edge_target(graph, "hoist_validation_observed_at", "outcome=fail") ==
             "status_pipeline_error_then_close"

    assert edge_target(graph, "hoist_validation_observed_at", "outcome=success") == "validate"
  end

  defp submit_review_false_edge?(edge) do
    edge.from == "route_after_commit" and edge.to == "route_publish" and
      edge.attrs["condition"] == "context.submit_review=false"
  end

  defp sha256(value) do
    value
    |> then(&:crypto.hash(:sha256, &1))
    |> Base.encode16(case: :lower)
  end
end
