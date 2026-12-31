defmodule Arbor.Orchestrator.CodingPlan.Compiler do
  @moduledoc """
  Deterministically compiles a versioned coding plan from a reviewed DOT template.

  The plan selects only reviewed policy choices. It cannot contribute nodes,
  edges, action names, capabilities, principals, or other execution authority.
  """

  alias Arbor.Contracts.Coding.{CandidateMaterialization, Plan, WorkPacket}
  alias Arbor.Contracts.Security.Classification

  alias Arbor.Orchestrator.CodingPlan.{
    ActionCatalog,
    Compilation,
    DeadlineBudget,
    DesignReviewContext,
    ExecutionManifest,
    Profiles,
    SemanticPreflight,
    ValidationProgram
  }

  alias Arbor.Orchestrator.Dot.Parser
  alias Arbor.Orchestrator.Graph
  alias Arbor.Orchestrator.Graph.Edge
  alias Arbor.Orchestrator.Graph.Node
  alias Arbor.Orchestrator.Handlers.Registry
  alias Arbor.Orchestrator.IR.Compiler, as: IRCompiler
  alias Arbor.Orchestrator.IR.HandlerSchema
  alias Arbor.Orchestrator.IR.Validator, as: IRValidator
  alias Arbor.Orchestrator.Validation.Validator, as: StructuralValidator
  alias Arbor.Orchestrator.Viz.DotSerializer

  @compiler_version "coding-plan-1"
  @commit_subject_max_bytes 72
  @commit_subject_min_word_bytes 40
  @commit_subject_fallback "Reviewed coding change"
  @security_dormant_nodes ~w[
    check_security_rework_fresh
    compare_security_rework_commit
    error_post_validation_committed_change
    error_security_rework_not_fresh
    hoist_review_attestation_id
    post_validation_committed_change
    post_validation_expected_commit
    prep_review_validation_profile
    remember_review_reviewed_commit
    remember_validation_reviewed_commit
    route_security_after_commit
    route_security_attested_auto
    route_security_attested_human
    route_validated_review
    snapshot_validation_prior_candidate_commit
    snapshot_validation_prior_commit
    inc_validation_review_cycle
  ]
  @security_dormant_roots ~w[
    route_security_after_commit
    prep_review_validation_profile
    remember_validation_reviewed_commit
    remember_review_reviewed_commit
    hoist_review_attestation_id
    post_validation_expected_commit
    route_security_attested_human
    route_security_attested_auto
    snapshot_validation_prior_commit
  ]
  @security_dormant_seed_condition "0=1"
  @cross_app_dormant_nodes ~w[
    clear_cross_app_progress
    clear_cross_app_progress_binding
    error_cross_app_window_invalid
    hoist_cross_app_progress
    hoist_cross_app_progress_binding
    route_cross_app_window
  ]
  @cross_app_dormant_roots @cross_app_dormant_nodes
  @descriptor_dormant_nodes ~w[
    check_design_worker_closed
    check_workspace_at_base
    checkpoint_acquired_base
    checkpoint_candidate_materialization
    checkpoint_candidate_materialization_digest
    checkpoint_expected_tree
    checkpoint_source_commit
    checkpoint_workspace
    close_design_worker
    compare_descriptor_workspace_base
    error_descriptor_materialization_failed
    error_descriptor_worker_close_failed
    error_descriptor_workspace_moved
    hoist_descriptor_candidate_path
    hoist_descriptor_commit_hash
    hoist_descriptor_evidence_ref
    hoist_descriptor_observed_at
    hoist_descriptor_tree_oid
    hoist_validation_resource_id
    mark_candidate_source_immutable
    materialize_candidate
    prove_workspace_at_base
    skip_descriptor_close
    status_descriptor_pipeline_error
  ]
  @descriptor_dormant_roots @descriptor_dormant_nodes
  @descriptor_review_context_keys "diff,files,branch,base_ref,intent,agent_id,workspace_id,commit_hash,review_cycle,finding_ledger,prior_candidate_commit,delta_diff,delta_files,delta_ranges,accepted_design,packet_constraints,packet_success_criteria,candidate_source,evidence_ref,acquired_base_commit,expected_tree_oid,candidate_materialization_digest,validation_resource_id,candidate_materialization"
  @descriptor_committed_change_keys "workspace_id,commit,candidate_source,acquired_base_commit,expected_tree_oid,candidate_materialization_digest,validation_resource_id,evidence_ref,candidate_materialization"
  @descriptor_publish_keys "workspace_id,mode,commit_hash,repo_path,candidate_source,acquired_base_commit,expected_tree_oid,candidate_materialization_digest,validation_resource_id,evidence_ref,candidate_materialization"
  @descriptor_validate_extra_keys "validation_resource_id,candidate_source,source_commit_oid,expected_tree_oid,candidate_materialization_digest,acquired_base_commit,evidence_ref,candidate_materialization"
  @descriptor_materialize_context_keys "workspace_id,candidate_materialization,candidate_materialization_digest,source_commit_oid,expected_tree_oid,acquired_base_commit,materialize_window,evidence_ref"
  @descriptor_close_terminals ~w[
    status_validation_failed
    status_validation_capacity_exceeded
    status_review_failed
    status_review_rejected
    status_human_review_required
    status_change_committed
    status_pr_failed
    status_pr_created
  ]
  @cross_app_capacity_condition "context.validation.interaction_outcome=\"\"&&context.validation.disposition_type=capacity_handoff&&context.validation.progress_status=in_progress"
  @cross_app_completed_condition "context.validation.interaction_outcome=\"\"&&context.validation.disposition_type=completed&&context.validation.progress_status=completed&&context.validation.passed=true"
  @cross_app_legacy_capacity_condition "context.validation.interaction_outcome=\"\"&&context.validation.reason=validation_capacity_exceeded&&context.validation.disposition_type!=capacity_handoff"
  @cross_app_domain_failure_condition "context.validation.interaction_outcome=\"\"&&context.validation.reason!=validation_capacity_exceeded&&context.validation.disposition_type!=capacity_handoff&&context.validation.passed=false"
  @design_checkpoint_seed_condition "context.coding_plan_version=2&&context.coding_plan_checkpoint_policy=design_required"
  @allowed_options [:template_path, :template_source, :action_catalog]
  @static_schema_types ~w(string boolean integer number array object)
  @numeric_schema_constraints ~w(minimum maximum exclusiveMinimum exclusiveMaximum)
  @string_schema_constraints ~w(minLength maxLength)
  @catalog_action_keys Enum.sort(~w(
                         beam_sha256
                         description
                         effect_class
                         egress_declared
                         egress_destination_resolver
                         egress_tier_resolver
                         execution_dependencies
                         execution_idempotency
                         module
                         name
                         parameters_schema
                         resource_uri
                       ))
  @catalog_action_keys_with_owner Enum.sort([
                                    "authorization_admission_owner" | @catalog_action_keys
                                  ])
  @effect_classes Classification.effect_classes()
                  |> Enum.map(&Atom.to_string/1)
                  |> Enum.sort()

  @graph_metadata_keys %{
    compiler_version: "coding_plan_compiler_version",
    template_version: "coding_plan_template_version",
    plan_version: "coding_plan_version",
    plan_fingerprint: "coding_plan_fingerprint",
    task_class: "coding_plan_task_class",
    validation_profile: "coding_plan_validation_profile",
    review_profile: "coding_plan_review_profile",
    action_catalog_digest: "coding_plan_action_catalog_digest",
    work_packet_digest: "coding_plan_work_packet_digest"
  }
  @initial_context_keys %{
    work_packet: "coding_plan_work_packet",
    work_packet_json: "coding_plan_work_packet_json",
    design_review_context_json: "coding_plan_design_review_context_json",
    checkpoint_policy: "coding_plan_checkpoint_policy",
    design_gate: "coding_plan_design_gate",
    candidate_materialization: "coding_plan_candidate_materialization",
    candidate_materialization_digest: "coding_plan_candidate_materialization_digest",
    source_commit_oid: "coding_plan_source_commit_oid",
    expected_tree_oid: "coding_plan_expected_tree_oid",
    packet_constraints: "packet_constraints",
    packet_success_criteria: "packet_success_criteria"
  }

  @type compile_error :: term()

  @doc "Compile a normalized coding plan into immutable DOT and execution inputs."
  @spec compile(Plan.t(), keyword()) ::
          {:ok, Compilation.t()} | {:error, compile_error()}
  def compile(plan, opts \\ [])

  def compile(%Plan{} = plan, opts) do
    with {:ok, plan} <- normalize_plan(plan),
         {:ok, opts} <- normalize_options(opts),
         {:ok, profile} <- Profiles.fetch_executable(plan.validation_profile),
         {:ok, validation_program} <-
           ValidationProgram.build(profile["validation_strategy"], plan.budgets),
         validation_timeout_ms = validation_program["static_parameters"]["timeout"],
         validation_test_stage_timeout_ms =
           validation_program["static_parameters"]["test_stage_timeout"],
         validation_stage_timeout_ms =
           validation_program["static_parameters"]["stage_timeout"],
         :ok <- validate_supported_features(plan),
         semantic_policy = Profiles.semantic_policy(profile, descriptor_activated?(plan)),
         execution_manifest_profile =
           Profiles.execution_manifest_profile(profile, descriptor_activated?(plan)),
         :ok <- validate_design_checkpoint_task(plan),
         {:ok, work_packet_json} <- canonical_work_packet_json(plan),
         plan_map = Plan.to_map(plan),
         {:ok, plan_fingerprint} <- fingerprint(plan_map, :plan),
         {:ok, design_review_context_json} <-
           DesignReviewContext.canonical_json(plan, plan_fingerprint),
         {:ok, semantic_preflight_opts} <-
           semantic_preflight_options(
             plan,
             validation_timeout_ms,
             validation_test_stage_timeout_ms,
             validation_stage_timeout_ms
           ),
         {:ok, action_catalog} <- resolve_action_catalog(opts),
         {:ok, template_source} <- resolve_template_source(opts),
         :ok <- SemanticPreflight.validate_source(template_source),
         {:ok, template_graph} <- parse_dot(template_source, :template_parse_failed),
         {:ok, generated_graph} <-
           apply_reviewed_mutations(
             template_graph,
             plan,
             validation_program,
             plan_fingerprint,
             work_packet_json,
             design_review_context_json,
             action_catalog
           ),
         reviewed_source = DotSerializer.serialize(generated_graph),
         :ok <- SemanticPreflight.validate_source(reviewed_source),
         {:ok, reviewed_graph} <- parse_dot(reviewed_source, :generated_dot_parse_failed),
         :ok <- verify_canonical_roundtrip(reviewed_graph, reviewed_source),
         :ok <- validate_known_handler_types(reviewed_graph),
         :ok <- validate_action_nodes(reviewed_graph, action_catalog),
         :ok <- Profiles.validate_requirements(profile, reviewed_graph),
         :ok <- validate_reviewed_structure(reviewed_graph, plan),
         {:ok, reviewed_compiled_graph} <- compile_ir(reviewed_graph),
         :ok <- validate_typed_graph(reviewed_compiled_graph),
         :ok <- Profiles.validate_requirements(profile, reviewed_compiled_graph),
         :ok <-
           SemanticPreflight.validate(
             reviewed_compiled_graph,
             semantic_policy,
             semantic_preflight_opts
           ),
         {:ok, executable_graph} <- prune_descriptor_unreachable_nodes(reviewed_graph, plan),
         dot_source = DotSerializer.serialize(executable_graph),
         :ok <- SemanticPreflight.validate_source(dot_source),
         {:ok, final_graph} <- parse_dot(dot_source, :generated_dot_parse_failed),
         :ok <- verify_canonical_roundtrip(final_graph, dot_source),
         :ok <- validate_known_handler_types(final_graph),
         :ok <- validate_action_nodes(final_graph, action_catalog),
         :ok <- validate_executable_requirements(profile, final_graph, plan),
         :ok <- validate_executable_structure(final_graph),
         {:ok, compiled_graph} <- compile_ir(final_graph),
         :ok <- validate_typed_graph(compiled_graph),
         :ok <- validate_executable_requirements(profile, compiled_graph, plan),
         :ok <-
           validate_executable_semantics(
             compiled_graph,
             plan,
             semantic_policy,
             semantic_preflight_opts
           ),
         graph_hash = sha256(dot_source),
         {:ok, {execution_manifest, execution_manifest_digest}} <-
           ExecutionManifest.build(compiled_graph, action_catalog, graph_hash),
         :ok <-
           Profiles.validate_execution_manifest(execution_manifest_profile, execution_manifest) do
      initial_values =
        build_initial_values(
          plan,
          validation_program,
          plan_fingerprint,
          action_catalog["digest"],
          work_packet_json,
          design_review_context_json
        )

      manifest =
        build_manifest(
          plan,
          final_graph,
          graph_hash,
          plan_fingerprint,
          action_catalog["digest"],
          execution_manifest,
          execution_manifest_digest
        )

      {:ok,
       %Compilation{
         plan_map: plan_map,
         dot_source: dot_source,
         graph_hash: graph_hash,
         compiler_version: @compiler_version,
         template_version: Profiles.template_version(),
         plan_fingerprint: plan_fingerprint,
         action_catalog_digest: action_catalog["digest"],
         execution_manifest: execution_manifest,
         execution_manifest_digest: execution_manifest_digest,
         initial_values: initial_values,
         manifest: manifest
       }}
    end
  end

  def compile(_plan, _opts), do: {:error, :invalid_plan}

  defp normalize_plan(%Plan{} = plan) do
    case plan |> Plan.to_map() |> Plan.new() do
      {:ok, normalized} -> {:ok, normalized}
      {:error, reason} -> {:error, {:invalid_plan, reason}}
    end
  rescue
    error -> {:error, {:invalid_plan, Exception.message(error)}}
  end

  defp normalize_options(opts) when is_list(opts) do
    if Keyword.keyword?(opts) do
      keys = Keyword.keys(opts)
      unknown = keys |> Enum.uniq() |> Enum.reject(&(&1 in @allowed_options)) |> Enum.sort()

      duplicates =
        keys
        |> Enum.frequencies()
        |> Enum.filter(fn {_key, count} -> count > 1 end)
        |> Enum.map(&elem(&1, 0))
        |> Enum.sort()

      cond do
        unknown != [] ->
          {:error, {:unknown_options, unknown}}

        duplicates != [] ->
          {:error, {:duplicate_options, duplicates}}

        Keyword.has_key?(opts, :template_path) and
            Keyword.has_key?(opts, :template_source) ->
          {:error, :ambiguous_template_source}

        true ->
          validate_option_values(Map.new(opts))
      end
    else
      {:error, :invalid_options}
    end
  end

  defp normalize_options(_opts), do: {:error, :invalid_options}

  defp validate_option_values(opts) do
    with :ok <- validate_optional_nonempty_string(opts, :template_path),
         :ok <- validate_optional_nonempty_string(opts, :template_source),
         :ok <- validate_optional_catalog(opts) do
      {:ok, opts}
    end
  end

  defp validate_optional_nonempty_string(opts, key) do
    case Map.fetch(opts, key) do
      :error ->
        :ok

      {:ok, value}
      when is_binary(value) and byte_size(value) > 0 ->
        if String.valid?(value) and String.trim(value) != "" and
             not String.contains?(value, <<0>>) do
          :ok
        else
          {:error, {:invalid_option, key}}
        end

      {:ok, _value} ->
        {:error, {:invalid_option, key}}
    end
  end

  defp validate_optional_catalog(opts) do
    case Map.fetch(opts, :action_catalog) do
      :error -> :ok
      {:ok, catalog} -> validate_action_catalog(catalog)
    end
  end

  defp resolve_action_catalog(%{action_catalog: catalog}), do: {:ok, catalog}

  defp resolve_action_catalog(_opts) do
    case ActionCatalog.snapshot() do
      {:ok, catalog} ->
        case validate_action_catalog(catalog) do
          :ok -> {:ok, catalog}
          {:error, reason} -> {:error, {:action_catalog_failed, reason}}
        end

      {:error, reason} ->
        {:error, {:action_catalog_failed, reason}}
    end
  end

  defp validate_action_catalog(%{"actions" => actions, "digest" => digest} = catalog)
       when map_size(catalog) == 2 and is_list(actions) and is_binary(digest) do
    with :ok <- validate_digest(digest),
         :ok <- validate_catalog_actions(actions),
         {:ok, expected_digest} <- fingerprint(actions, :action_catalog),
         true <- expected_digest == digest do
      :ok
    else
      false -> {:error, {:invalid_action_catalog, :digest_mismatch}}
      {:error, {:invalid_action_catalog, _reason}} = error -> error
      {:error, reason} -> {:error, {:invalid_action_catalog, reason}}
    end
  end

  defp validate_action_catalog(_catalog),
    do: {:error, {:invalid_action_catalog, :expected_normalized_snapshot}}

  defp validate_digest(digest) do
    if Regex.match?(~r/^[0-9a-f]{64}$/, digest) do
      :ok
    else
      {:error, {:invalid_action_catalog, :invalid_digest}}
    end
  end

  defp validate_catalog_actions(actions) do
    with :ok <- validate_catalog_action_entries(actions),
         names = Enum.map(actions, & &1["name"]),
         true <- names == Enum.sort(names),
         true <- length(names) == length(Enum.uniq(names)) do
      :ok
    else
      false -> {:error, {:invalid_action_catalog, :actions_not_sorted_or_unique}}
      {:error, _reason} = error -> error
    end
  end

  defp validate_catalog_action_entries(actions) do
    actions
    |> Enum.with_index()
    |> Enum.reduce_while(:ok, fn {action, index}, :ok ->
      case validate_catalog_action(action) do
        :ok -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, {:invalid_action_catalog, {index, reason}}}}
      end
    end)
  end

  defp validate_catalog_action(action) when is_map(action) do
    valid? =
      catalog_action_keys?(action) and
        is_binary(action["name"]) and String.trim(action["name"]) != "" and
        is_binary(action["description"]) and is_map(action["parameters_schema"]) and
        is_binary(action["module"]) and String.trim(action["module"]) != "" and
        is_binary(action["beam_sha256"]) and
        Regex.match?(~r/\A[0-9a-f]{64}\z/, action["beam_sha256"]) and
        is_binary(action["resource_uri"]) and String.trim(action["resource_uri"]) != "" and
        action["effect_class"] in @effect_classes and
        is_boolean(action["egress_declared"]) and
        is_boolean(action["egress_tier_resolver"]) and
        is_boolean(action["egress_destination_resolver"]) and
        valid_catalog_execution_dependencies?(action["execution_dependencies"]) and
        json_clean?(action)

    if valid?, do: :ok, else: {:error, :malformed_action}
  end

  defp validate_catalog_action(_action), do: {:error, :malformed_action}

  # The admission owner is optional. Only Comms.PublishConversationNotice
  # declares it, and the catalog digest must bind that declaration. Requiring
  # the key on every action would change every digest.
  defp catalog_action_keys?(action) do
    keys = action |> Map.keys() |> Enum.sort()

    cond do
      keys == @catalog_action_keys ->
        true

      keys == @catalog_action_keys_with_owner ->
        action["authorization_admission_owner"] == "actions_facade"

      true ->
        false
    end
  end

  defp valid_catalog_execution_dependencies?(dependencies) when is_list(dependencies) do
    Enum.all?(dependencies, fn
      name when is_binary(name) -> String.valid?(name) and String.trim(name) != ""
      _other -> false
    end) and dependencies == Enum.sort(Enum.uniq(dependencies))
  end

  defp valid_catalog_execution_dependencies?(_dependencies), do: false

  defp resolve_template_source(%{template_source: source}), do: {:ok, source}

  defp resolve_template_source(%{template_path: path}), do: read_template(path)

  defp resolve_template_source(_opts) do
    :arbor_orchestrator
    |> Application.app_dir("priv/pipelines/#{Profiles.template_version()}.dot")
    |> read_template()
  end

  defp read_template(path) do
    case File.read(path) do
      {:ok, source} ->
        if source != "" and String.valid?(source) do
          {:ok, source}
        else
          {:error, {:template_read_failed, :invalid_source}}
        end

      {:error, reason} ->
        {:error, {:template_read_failed, reason}}
    end
  end

  defp validate_supported_features(%Plan{} = plan) do
    cond do
      descriptor_activated?(plan) and plan.validation_profile != "cross_app" ->
        {:error,
         {:candidate_materialization_validation_profile_not_supported, plan.validation_profile}}

      descriptor_activated?(plan) and plan.output["draft_pr"] ->
        {:error, :candidate_materialization_draft_pr_not_supported}

      plan.validation_profile == "security_regression" and plan.review_profile == "none" ->
        {:error, {:security_regression_review_profile_not_allowed, "none"}}

      plan.task_class != "default" and plan.task_class != plan.validation_profile ->
        {:error, {:unsupported_v1_profile_mismatch, plan.task_class, plan.validation_profile}}

      plan.overlays != [] ->
        {:error, {:unsupported_v1_feature, "overlays"}}

      not is_nil(plan.budgets["model_cost_usd"]) ->
        {:error, {:unsupported_v1_feature, "budgets.model_cost_usd"}}

      plan.budgets["parallelism"] != 1 ->
        {:error, {:unsupported_v1_feature, "budgets.parallelism"}}

      true ->
        :ok
    end
  end

  defp validate_design_checkpoint_task(%Plan{task: task} = plan) do
    max_bytes = Arbor.Actions.Host.Review.coding_design_checkpoint_max_task_bytes()

    if checkpoint_policy(plan) == "design_required" and byte_size(task) > max_bytes do
      {:error,
       {:design_checkpoint_task_too_large,
        %{"actual_bytes" => byte_size(task), "max_bytes" => max_bytes}}}
    else
      :ok
    end
  end

  defp parse_dot(source, tag) do
    case Parser.parse(source) do
      {:ok, graph} -> {:ok, graph}
      {:ok, _graph, errors} -> {:error, {tag, errors}}
      {:error, reason} -> {:error, {tag, reason}}
    end
  end

  defp apply_reviewed_mutations(
         graph,
         plan,
         validation_program,
         plan_fingerprint,
         work_packet_json,
         design_review_context_json,
         action_catalog
       ) do
    with {:ok, graph} <- rewrite_classification(graph, plan.task_class),
         {:ok, graph} <- rewrite_commit_message(graph, plan),
         {:ok, graph} <- rewrite_worker_open(graph, plan.worker),
         {:ok, graph} <-
           rewrite_worker_recovery_open(graph, plan.worker, checkpoint_policy(plan)),
         {:ok, graph} <- rewrite_worker_close(graph, plan.worker),
         {:ok, graph} <- rewrite_prompt_budgets(graph),
         {:ok, graph} <- rewrite_rework_budget(graph, plan.rework["max_cycles"]),
         {:ok, graph} <-
           rewrite_design_checkpoint(
             graph,
             plan,
             work_packet_json,
             design_review_context_json
           ),
         {:ok, graph} <- rewrite_validation(graph, validation_program),
         {:ok, graph} <- rewrite_profile_flow(graph, plan),
         {:ok, graph} <- rewrite_validation_stop_conditions(graph, plan),
         {:ok, graph} <- activate_descriptor_route(graph, plan),
         {:ok, graph} <- rewrite_design_rework_prompts(graph, plan),
         {:ok, graph} <-
           rewrite_review_route(graph, plan.review_profile, plan.validation_profile),
         :ok <- require_action_node(graph, "review_change", "council_review_change") do
      {:ok, put_graph_metadata(graph, plan, plan_fingerprint, action_catalog["digest"])}
    end
  end

  defp rewrite_classification(graph, task_class) do
    update_node(graph, "classify_profile", fn attrs ->
      with :ok <- require_attrs(attrs, %{"type" => "transform", "transform" => "constant"}) do
        {:ok, Map.put(attrs, "expression", task_class)}
      end
    end)
  end

  defp rewrite_commit_message(graph, %Plan{task: task}) do
    rewrite_constant_node(graph, "prep_commit_message", "message", commit_subject(task))
  end

  defp rewrite_worker_open(graph, worker) do
    update_node(graph, "open_worker", fn attrs ->
      with :ok <- require_action_attrs(attrs, "acp_start_session") do
        context_keys =
          if is_nil(worker["model"]),
            do: "provider,cwd,workspace_id",
            else: "provider,cwd,workspace_id,model"

        attrs =
          attrs
          |> Map.put("context_keys", context_keys)
          |> Map.put("param.permission_mode", worker["permission_mode"])
          |> Map.put("param.use_pool", bool_string(worker["use_pool"]))
          |> Map.put("output_prefix", "worker")
          |> Map.put("max_retries", "0")
          |> put_optional_static_param("param.session_id", worker["resume_session_id"])

        # Explicit provider-session resume may hit FS_NOT_FOUND when the prior
        # workspace path is gone. Enable one fresh-conversation recovery only
        # for that reviewed resume path; ordinary fresh starts omit the flag.
        attrs =
          if is_nil(worker["resume_session_id"]) do
            Map.delete(attrs, "param.fallback_to_fresh_on_resume_unavailable")
          else
            Map.put(attrs, "param.fallback_to_fresh_on_resume_unavailable", true)
          end

        {:ok, attrs}
      end
    end)
  end

  defp rewrite_worker_recovery_open(graph, worker, checkpoint_policy) do
    update_node(graph, "open_recovery_worker", fn attrs ->
      with :ok <- require_action_attrs(attrs, "acp_start_session") do
        context_keys =
          if is_nil(worker["model"]),
            do: "provider,cwd,workspace_id,session_id",
            else: "provider,cwd,workspace_id,session_id,model"

        attrs =
          attrs
          |> Map.put("context_keys", context_keys)
          |> Map.put("param.permission_mode", worker["permission_mode"])
          |> Map.put("param.use_pool", bool_string(worker["use_pool"]))
          |> Map.put("output_prefix", "worker")
          |> Map.put("max_retries", "0")
          |> Map.delete("param.session_id")

        attrs =
          if checkpoint_policy == "design_required" do
            Map.delete(attrs, "param.fallback_to_fresh_on_resume_unavailable")
          else
            Map.put(attrs, "param.fallback_to_fresh_on_resume_unavailable", true)
          end

        {:ok, attrs}
      end
    end)
  end

  defp rewrite_worker_close(graph, worker) do
    update_node(graph, "close_worker", fn attrs ->
      with :ok <- require_action_attrs(attrs, "acp_close_session") do
        {:ok, Map.put(attrs, "param.return_to_pool", worker["use_pool"])}
      end
    end)
  end

  defp rewrite_prompt_budgets(graph) do
    Enum.reduce_while(
      ["implement", "retry_recovered_send"],
      {:ok, graph},
      fn node_id, {:ok, graph} ->
        case rewrite_prompt_budget_node(graph, node_id) do
          {:ok, graph} -> {:cont, {:ok, graph}}
          {:error, reason} -> {:halt, {:error, reason}}
        end
      end
    )
  end

  defp rewrite_prompt_budget_node(graph, node_id) do
    update_node(graph, node_id, fn attrs ->
      with :ok <- require_action_attrs(attrs, "acp_send_message") do
        {:ok,
         Map.put(
           attrs,
           "context_keys",
           "worker_session_id,prompt,timeout,inactivity_timeout_ms," <>
             "session.run_deadline_unix_ms,coding_budget.worker_completion_reserve_ms"
         )
         |> Map.put("param.failure_mode", "delivery_receipt")
         |> Map.put("max_retries", "0")}
      end
    end)
  end

  defp rewrite_profile_flow(graph, %Plan{validation_profile: "default"}) do
    with {:ok, graph} <- drop_security_dormant_nodes(graph) do
      drop_cross_app_dormant_nodes(graph)
    end
  end

  defp rewrite_profile_flow(graph, %Plan{validation_profile: "cross_app"}) do
    with {:ok, graph} <- drop_security_dormant_nodes(graph) do
      activate_cross_app_window_loop(graph)
    end
  end

  defp rewrite_profile_flow(graph, %Plan{validation_profile: "contract_change"}) do
    with {:ok, graph} <- drop_security_dormant_nodes(graph) do
      drop_cross_app_dormant_nodes(graph)
    end
  end

  defp rewrite_profile_flow(
         graph,
         %Plan{validation_profile: "security_regression"} = plan
       ) do
    max_cycles = plan.rework["max_cycles"]

    with :ok <- validate_security_test_paths(plan.requested_paths),
         {:ok, graph} <- remove_security_dormant_seed_edges(graph),
         {:ok, graph} <- rewrite_security_review(graph),
         {:ok, graph} <- rewrite_security_rework_prompt(graph),
         {:ok, graph} <-
           rewrite_edge(
             graph,
             "check_validation_total_budget",
             "inc_validation_rework_count",
             "context.total_rework_count<#{max_cycles}",
             "snapshot_validation_prior_commit",
             "context.total_rework_count<#{max_cycles}"
           ),
         {:ok, graph} <-
           rewrite_edge(
             graph,
             "route_turn_progress",
             "prep_validation_path",
             "context.turn_progressed=true",
             "prep_commit_path",
             "context.turn_progressed=true"
           ),
         {:ok, graph} <-
           rewrite_edge(
             graph,
             "check_validation_passed",
             "prep_commit_path",
             "outcome=success",
             "post_validation_expected_commit",
             "outcome=success"
           ),
         {:ok, graph} <-
           rewrite_edge(
             graph,
             "check_validation_passed",
             "check_validation_category_budget",
             "outcome=fail",
             "remember_validation_reviewed_commit",
             "outcome=fail"
           ),
         # Validation-approval rework must record prior_reviewed_commit before
         # the freshness/rework-budget path (same as soft-fail validation rework).
         {:ok, graph} <-
           rewrite_unconditional_edge(
             graph,
             "hoist_validation_approval_note",
             "check_validation_category_budget",
             "remember_validation_reviewed_commit"
           ),
         {:ok, graph} <-
           rewrite_edge(
             graph,
             "route_review",
             "check_review_category_budget",
             "context.review.tier_decision=rework",
             "remember_review_reviewed_commit",
             "context.review.tier_decision=rework"
           ),
         {:ok, graph} <-
           rewrite_unconditional_edge(
             graph,
             "route_prepared_review",
             "review_change",
             "prep_review_validation_profile"
           ),
         {:ok, graph} <-
           rewrite_unconditional_edge(
             graph,
             "hoist_commit_hash",
             "route_after_commit",
             "route_security_after_commit"
           ),
         # Commit runs before the two-revision validator, so there is no
         # validation.validated_tree_oid yet. Keep hoist_expected_tree_oid on
         # the path for reachability, but omit expected_tree_oid from
         # commit_change context_keys so coding_reviewed_commit computes and
         # freezes the exact committable tree before authorization.
         {:ok, graph} <-
           update_node(graph, "commit_change", fn attrs ->
             with :ok <- require_action_attrs(attrs, "coding_reviewed_commit") do
               {:ok,
                Map.put(
                  attrs,
                  "context_keys",
                  "path,message,workspace_dirty,head_commit,workspace_id,expected_workspace_fingerprint,prior_commit"
                )}
             end
           end) do
      # adopt_head_commit was removed: clean self-commit adoption is performed
      # inside coding_reviewed_commit so rework cannot bypass a fresh gate.
      with {:ok, graph} <-
             remove_replaced_status_node(
               graph,
               "prep_validation_path",
               "capture_validation_workspace"
             ) do
        drop_cross_app_dormant_nodes(graph)
      end
    end
  end

  # Soft validation failure only. Hard validate outcome=fail and operator
  # interaction_outcome=rework keep their existing targets. Runs after profile
  # flow so security_regression has already moved the fail edge to
  # remember_validation_reviewed_commit.
  defp rewrite_validation_stop_conditions(graph, %Plan{} = plan) do
    if "validation_failed" in plan.rework["stop_conditions"] do
      current_fail_to =
        case plan.validation_profile do
          "security_regression" -> "remember_validation_reviewed_commit"
          _other -> "check_validation_category_budget"
        end

      rewrite_edge(
        graph,
        "check_validation_passed",
        current_fail_to,
        "outcome=fail",
        "status_validation_failed",
        "outcome=fail"
      )
    else
      {:ok, graph}
    end
  end

  defp rewrite_validation(graph, validation_program) do
    expected_action = validation_program["action"]

    update_node(graph, "validate", fn attrs ->
      # Template may still name the profile's underlying validator or already
      # use the reviewed gate. Reject every other action — never accept an
      # arbitrary nonblank string that does not match the compiled program.
      case attrs["action"] do
        "coding_reviewed_validation" ->
          ValidationProgram.project_onto(validation_program, attrs)

        ^expected_action when is_binary(expected_action) and expected_action != "" ->
          ValidationProgram.project_onto(validation_program, attrs)

        other ->
          {:error, {:invalid_validation_node_action, other, expected_action}}
      end
    end)
  end

  defp rewrite_security_review(graph) do
    update_node(graph, "review_change", fn attrs ->
      with :ok <- require_action_attrs(attrs, "council_review_change") do
        {:ok,
         Map.put(
           attrs,
           "context_keys",
           "diff,files,branch,base_ref,intent,agent_id,workspace_id,commit_hash,review_cycle,finding_ledger,prior_candidate_commit,delta_diff,delta_files,delta_ranges,accepted_design,packet_constraints,packet_success_criteria,test_paths,validation_profile"
         )}
      end
    end)
  end

  defp rewrite_security_rework_prompt(graph) do
    update_node(graph, "build_validation_rework_prompt", fn attrs ->
      with :ok <-
             require_attrs(attrs, %{
               "type" => "transform",
               "transform" => "template",
               "source_key" => "task",
               "output_key" => "prompt"
             }) do
        {:ok,
         Map.put(
           attrs,
           "expression",
           "Security regression validation rework required after your previous commit. " <>
             "Task: {value}. Validation reason (may be empty on operator approval rework): " <>
             "{ctx.validation.reason}. Structured validation feedback JSON (may be empty on " <>
             "operator approval rework): {ctx.validation.feedback_json}. Operator approval " <>
             "note (when present): {ctx.approval_note}. Approval request id (when present): " <>
             "{ctx.approval_request_id}. Fix the issue in the same worktree and leave a fresh " <>
             "commit or uncommitted change without fabricating missing validator evidence. " <>
             "Respond with a concise implementation summary of what you changed."
         )}
      end
    end)
  end

  defp validate_security_test_paths([]),
    do: {:error, {:invalid_security_regression_paths, :empty}}

  defp validate_security_test_paths(paths) do
    case Enum.reject(paths, &String.ends_with?(&1, "_test.exs")) do
      [] -> :ok
      invalid -> {:error, {:invalid_security_regression_paths, invalid}}
    end
  end

  defp rewrite_rework_budget(graph, max_cycles) do
    rewrites = [
      {"check_validation_total_budget", "status_validation_failed",
       "context.total_rework_count>=2", "context.total_rework_count>=#{max_cycles}"},
      {"check_validation_total_budget", "inc_validation_rework_count",
       "context.total_rework_count<2", "context.total_rework_count<#{max_cycles}"},
      {"check_review_total_budget", "legacy_status_review_requires_rework",
       "context.total_rework_count>=2", "context.total_rework_count>=#{max_cycles}"},
      {"check_review_total_budget", "snapshot_review_prior_commit",
       "context.total_rework_count<2", "context.total_rework_count<#{max_cycles}"},
      {"check_operator_rework_total_budget", "mark_operator_rework_exhausted_error",
       "context.total_rework_count>=2", "context.total_rework_count>=#{max_cycles}"},
      {"check_operator_rework_total_budget", "inc_operator_rework_count",
       "context.total_rework_count<2", "context.total_rework_count<#{max_cycles}"},
      {"check_design_rework_total_budget", "mark_design_rework_exhausted_error",
       "context.design_rework_count>=2", "context.design_rework_count>=#{max_cycles}"},
      {"check_design_rework_total_budget", "inc_design_rework_count",
       "context.design_rework_count<2", "context.design_rework_count<#{max_cycles}"}
    ]

    Enum.reduce_while(rewrites, {:ok, graph}, fn {from, to, old, new}, {:ok, graph} ->
      case rewrite_edge(graph, from, to, old, to, new) do
        {:ok, graph} -> {:cont, {:ok, graph}}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
  end

  defp rewrite_design_checkpoint(
         graph,
         plan,
         work_packet_json,
         design_review_context_json
       ) do
    policy = checkpoint_policy(plan)
    initial_phase = if policy == "design_required", do: "design", else: "implement"

    with {:ok, graph} <-
           rewrite_constant_node(graph, "init_worker_phase", "worker_phase", initial_phase),
         {:ok, graph} <-
           rewrite_constant_node(
             graph,
             "freeze_coding_plan_work_packet_json",
             "coding_plan_work_packet_json",
             work_packet_json
           ),
         {:ok, graph} <-
           rewrite_constant_node(
             graph,
             "freeze_coding_plan_design_review_context_json",
             "coding_plan_design_review_context_json",
             design_review_context_json
           ),
         {:ok, graph} <-
           update_node(graph, "open_design_checkpoint", fn attrs ->
             with :ok <- require_action_attrs(attrs, "coding_design_checkpoint_open") do
               # Plan interaction_wait is capacity; the action-owned maximum is the
               # requested operation timeout. DeadlineBudget still clamps by cap,
               # owner deadline, and worker completion reserve.
               {:ok,
                attrs
                |> Map.put(
                  "param.timeout",
                  Arbor.Actions.Host.Review.coding_design_checkpoint_max_timeout_ms()
                )
                |> Map.put("max_retries", "0")}
             end
           end),
         :ok <-
           require_action_node(
             graph,
             "open_design_checkpoint",
             "coding_design_checkpoint_open"
           ),
         {:ok, graph} <- activate_design_checkpoint(graph, plan, policy) do
      apply_design_gate(graph, plan, policy)
    end
  end

  @council_gate_nodes ~w(
    route_design_gate
    council_review_design
    route_design_council_outcome
    hoist_design_council_run_id
    error_design_council_failed
    error_design_council_outcome_invalid
  )

  defp apply_design_gate(graph, plan, "design_required") do
    case design_gate(plan) do
      gate when gate in ["council", "council_then_operator"] ->
        activate_council_gate(graph, gate)

      _operator ->
        strip_council_gate(graph)
    end
  end

  defp apply_design_gate(graph, _plan, _direct), do: strip_council_gate(graph)

  defp design_gate(%Plan{version: 2, work_packet: packet}) when is_map(packet) do
    case Map.get(packet, "design_gate") || Map.get(packet, :design_gate) do
      gate when gate in ["council", "council_then_operator"] -> gate
      _ -> "operator"
    end
  end

  defp design_gate(_plan), do: "operator"

  # design_gate is meaningful only with design_required. Direct plans ignore
  # the packet field so preflight expects today's operator-less topology.
  defp effective_design_gate(plan) do
    case checkpoint_policy(plan) do
      "design_required" -> design_gate(plan)
      _direct -> "operator"
    end
  end

  defp strip_council_gate(%Graph{} = graph) do
    present = Enum.filter(@council_gate_nodes, &Map.has_key?(graph.nodes, &1))
    drop = MapSet.new(present)

    {:ok,
     %{
       graph
       | nodes: Map.drop(graph.nodes, present),
         edges:
           Enum.reject(graph.edges, fn edge ->
             MapSet.member?(drop, edge.from) or MapSet.member?(drop, edge.to)
           end),
         adjacency: %{},
         reverse_adjacency: %{}
     }}
  end

  defp activate_council_gate(graph, gate) do
    missing = Enum.reject(@council_gate_nodes, &Map.has_key?(graph.nodes, &1))

    if missing != [] do
      {:error, {:missing_council_gate_nodes, missing}}
    else
      with {:ok, graph} <-
             update_node(graph, "council_review_design", fn attrs ->
               with :ok <- require_action_attrs(attrs, "coding_design_council_review") do
                 {:ok,
                  attrs
                  |> Map.put(
                    "param.timeout",
                    Arbor.Actions.Host.Review.coding_design_checkpoint_max_timeout_ms()
                  )
                  |> Map.put("max_retries", "0")}
               end
             end),
           :ok <-
             require_action_node(
               graph,
               "council_review_design",
               "coding_design_council_review"
             ),
           {:ok, graph} <-
             rewrite_unconditional_edge(
               graph,
               "prep_checkpoint_plan_fingerprint",
               "open_design_checkpoint",
               "route_design_gate"
             ),
           {:ok, graph} <- remove_council_dormant_seed_edges(graph) do
        maybe_bind_council_run_id_on_checkpoint(graph, gate)
      end
    end
  end

  defp remove_council_dormant_seed_edges(%Graph{} = graph) do
    {:ok,
     %{
       graph
       | edges:
           Enum.reject(graph.edges, fn edge ->
             edge.from == "start" and edge.to == "route_design_gate" and
               Map.get(edge.attrs, "condition") == "0=1"
           end)
     }}
  end

  defp maybe_bind_council_run_id_on_checkpoint(graph, "council_then_operator") do
    with {:ok, graph} <-
           append_context_key(graph, "open_design_checkpoint", "design_council_run_id") do
      append_context_key(graph, "await_design_checkpoint", "design_council_run_id")
    end
  end

  defp maybe_bind_council_run_id_on_checkpoint(graph, _council_only), do: {:ok, graph}

  defp append_context_key(graph, node_id, key) do
    update_node(graph, node_id, fn attrs ->
      case Map.get(attrs, "context_keys") do
        keys when is_binary(keys) ->
          present? =
            keys
            |> String.split(",", trim: true)
            |> Enum.member?(key)

          if present? do
            {:ok, attrs}
          else
            {:ok, Map.put(attrs, "context_keys", keys <> "," <> key)}
          end

        _ ->
          {:error, :invalid_context_keys}
      end
    end)
  end

  defp activate_design_checkpoint(graph, %Plan{version: 2}, "direct"),
    do: rewrite_template_node(graph, "build_implement_prompt", direct_implementation_prompt())

  defp activate_design_checkpoint(graph, %Plan{}, "direct"), do: {:ok, graph}

  defp activate_design_checkpoint(graph, %Plan{}, "design_required") do
    with {:ok, graph} <- remove_design_checkpoint_seed_edges(graph),
         {:ok, graph} <-
           rewrite_unconditional_edge(
             graph,
             "hoist_worker_provider_session_id",
             "build_implement_prompt",
             "init_design_defaults"
           ),
         {:ok, graph} <-
           rewrite_unconditional_edge(
             graph,
             "hoist_workspace_fingerprint",
             "route_turn_progress",
             "route_worker_phase"
           ),
         {:ok, graph} <-
           rewrite_template_node(graph, "build_design_prompt", design_prompt()),
         {:ok, graph} <-
           rewrite_template_node(
             graph,
             "build_design_envelope_repair_prompt",
             design_envelope_repair_prompt()
           ),
         {:ok, graph} <-
           rewrite_template_node(graph, "build_design_rework_prompt", design_rework_prompt()) do
      rewrite_template_node(graph, "build_implement_prompt", approved_implementation_prompt())
    end
  end

  defp rewrite_design_rework_prompts(graph, %Plan{} = plan) do
    if checkpoint_policy(plan) == "design_required" do
      validation_prompt =
        approved_validation_rework_prompt(plan.validation_profile)

      with {:ok, graph} <-
             rewrite_template_node(
               graph,
               "build_validation_rework_prompt",
               validation_prompt
             ),
           {:ok, graph} <-
             rewrite_template_node(
               graph,
               "build_review_rework_prompt",
               approved_review_rework_prompt()
             ) do
        rewrite_template_node(
          graph,
          "build_operator_rework_prompt",
          approved_operator_rework_prompt()
        )
      end
    else
      rewrite_direct_rework_prompts(graph, plan)
    end
  end

  defp rewrite_direct_rework_prompts(graph, %Plan{version: 2}) do
    with {:ok, graph} <-
           rewrite_template_node(
             graph,
             "build_validation_rework_prompt",
             direct_validation_rework_prompt()
           ),
         {:ok, graph} <-
           rewrite_template_node(
             graph,
             "build_review_rework_prompt",
             direct_review_rework_prompt()
           ) do
      rewrite_template_node(
        graph,
        "build_operator_rework_prompt",
        direct_operator_rework_prompt()
      )
    end
  end

  defp rewrite_direct_rework_prompts(graph, %Plan{}), do: {:ok, graph}

  defp rewrite_constant_node(graph, node_id, output_key, expression) do
    update_node(graph, node_id, fn attrs ->
      with :ok <-
             require_attrs(attrs, %{
               "type" => "transform",
               "transform" => "constant",
               "output_key" => output_key
             }) do
        {:ok, Map.put(attrs, "expression", expression)}
      end
    end)
  end

  # One-line Git subject from the reviewed plan task. Worker output is not
  # consulted. The full Unicode C category is stripped so bidi and zero-width
  # format controls cannot enter the subject. Invalid UTF-8, empty, or
  # control-only input uses the stable DOT fallback.
  defp commit_subject(task) when is_binary(task) do
    if String.valid?(task) do
      case normalize_commit_subject(task) do
        "" ->
          @commit_subject_fallback

        normalized when byte_size(normalized) <= @commit_subject_max_bytes ->
          normalized

        normalized ->
          truncate_commit_subject(normalized, @commit_subject_max_bytes)
      end
    else
      @commit_subject_fallback
    end
  end

  defp commit_subject(_task), do: @commit_subject_fallback

  defp normalize_commit_subject(task) do
    task
    |> String.replace(~r/[\p{C}\p{Z}]+/u, " ")
    |> String.trim()
  end

  defp truncate_commit_subject(text, max_bytes) do
    prefix = utf8_byte_prefix(text, max_bytes)

    case last_ascii_space(prefix) do
      offset when is_integer(offset) and offset >= @commit_subject_min_word_bytes ->
        prefix
        |> binary_part(0, offset)
        |> String.trim()
        |> nonempty_commit_subject(prefix)

      _ ->
        nonempty_commit_subject(String.trim(prefix), prefix)
    end
  end

  defp nonempty_commit_subject("", prefix) do
    case String.trim(prefix) do
      "" -> @commit_subject_fallback
      trimmed -> trimmed
    end
  end

  defp nonempty_commit_subject(subject, _prefix), do: subject

  defp last_ascii_space(binary) when is_binary(binary) do
    case List.last(:binary.matches(binary, " ")) do
      {offset, 1} -> offset
      _ -> nil
    end
  end

  defp utf8_byte_prefix(text, max_bytes) when is_binary(text) and max_bytes > 0 do
    do_utf8_byte_prefix(text, max_bytes, [])
  end

  defp do_utf8_byte_prefix(<<>>, _remaining, acc) do
    acc |> Enum.reverse() |> :erlang.iolist_to_binary()
  end

  defp do_utf8_byte_prefix(<<cp::utf8, rest::binary>>, remaining, acc) do
    encoded = <<cp::utf8>>
    size = byte_size(encoded)

    if size <= remaining do
      do_utf8_byte_prefix(rest, remaining - size, [encoded | acc])
    else
      acc |> Enum.reverse() |> :erlang.iolist_to_binary()
    end
  end

  defp do_utf8_byte_prefix(_invalid, _remaining, acc) do
    acc |> Enum.reverse() |> :erlang.iolist_to_binary()
  end

  defp rewrite_template_node(graph, node_id, expression) do
    update_node(graph, node_id, fn attrs ->
      with :ok <-
             require_attrs(attrs, %{
               "type" => "transform",
               "transform" => "template",
               "source_key" => "task",
               "output_key" => "prompt"
             }) do
        {:ok, Map.put(attrs, "expression", expression)}
      end
    end)
  end

  defp remove_design_checkpoint_seed_edges(%Graph{} = graph) do
    seeds =
      MapSet.new([
        {"route_commit_interaction", "init_design_defaults"},
        {"route_commit_interaction", "route_worker_phase"}
      ])

    matches =
      Enum.filter(graph.edges, fn edge ->
        MapSet.member?(seeds, {edge.from, edge.to}) and
          Map.get(edge.attrs, "condition") == @design_checkpoint_seed_condition
      end)

    if MapSet.new(Enum.map(matches, &{&1.from, &1.to})) == seeds and
         length(matches) == MapSet.size(seeds) do
      edges =
        Enum.reject(graph.edges, fn edge ->
          MapSet.member?(seeds, {edge.from, edge.to}) and
            Map.get(edge.attrs, "condition") == @design_checkpoint_seed_condition
        end)

      {:ok, %{graph | edges: edges, adjacency: %{}, reverse_adjacency: %{}}}
    else
      {:error,
       {:unexpected_design_checkpoint_seed_edges,
        Enum.sort(Enum.map(matches, &{&1.from, &1.to, Map.get(&1.attrs, "condition")}))}}
    end
  end

  defp design_prompt do
    "DESIGN PHASE ONLY. Exact reviewed task: {value}. " <>
      "Frozen canonical work packet JSON: {ctx.coding_plan_work_packet_json}. " <>
      "Frozen compiler-owned plan review context JSON: " <>
      "{ctx.coding_plan_design_review_context_json}. " <>
      "Produce a concrete implementation design satisfying that packet. " <>
      design_size_instruction() <>
      "You MUST NOT edit, create, delete, or rename files; MUST NOT run commands that modify " <>
      "the worktree; and MUST NOT create commits or otherwise change HEAD. " <>
      "Return ONLY one valid JSON object with exactly one string field: " <>
      "{\"design\":\"the exact design text\"}. " <>
      "Arbor computes the digest after admission."
  end

  defp design_rework_prompt do
    "DESIGN REWORK PHASE ONLY. Exact reviewed task: {value}. " <>
      "Frozen canonical work packet JSON: {ctx.coding_plan_work_packet_json}. " <>
      "Frozen compiler-owned plan review context JSON: " <>
      "{ctx.coding_plan_design_review_context_json}. " <>
      "Design attempt: {ctx.design_attempt}. Operator correction note: {ctx.approval_note}. " <>
      "Correct the design to satisfy the packet and operator note. " <>
      design_size_instruction() <>
      "You MUST NOT edit, create, delete, or rename files; MUST NOT run commands that modify " <>
      "the worktree; and MUST NOT create commits or otherwise change HEAD. " <>
      "Return ONLY one valid JSON object with exactly one string field: " <>
      "{\"design\":\"the exact corrected design text\"}. " <>
      "Arbor computes the digest after admission."
  end

  defp design_envelope_repair_prompt do
    "DESIGN ENVELOPE REPAIR ONLY. Your preceding response could not be admitted as the " <>
      "required checkpoint envelope. Exact reviewed task: {value}. " <>
      "Frozen canonical work packet JSON: {ctx.coding_plan_work_packet_json}. " <>
      "Frozen compiler-owned plan review context JSON: " <>
      "{ctx.coding_plan_design_review_context_json}. " <>
      "Design attempt: {ctx.design_attempt}. Preserve the preceding design's meaning while " <>
      "correcting every admission defect: remove prose outside the JSON object, use only the " <>
      "required field, and condense an oversized design. " <>
      design_size_instruction() <>
      "You MUST NOT edit, create, delete, or rename files; MUST " <>
      "NOT run commands that modify the worktree; and MUST NOT create commits or otherwise " <>
      "change HEAD. Return ONLY one valid JSON object with exactly one string field: " <>
      "{\"design\":\"the exact design text\"}. " <>
      "Arbor computes the digest after admission."
  end

  defp design_size_instruction do
    "The hard admission limit is #{Arbor.Actions.Host.Review.coding_design_max_bytes()} bytes. "
  end

  defp approved_implementation_prompt do
    "IMPLEMENTATION PHASE. You are implementing an Arbor code change inside worktree " <>
      "{ctx.worktree_path}. Exact reviewed task: {value}. " <>
      "Frozen canonical work packet JSON: {ctx.coding_plan_work_packet_json}. " <>
      "Frozen compiler-owned plan review context JSON: " <>
      "{ctx.coding_plan_design_review_context_json}. " <>
      "Approved design (exact): {ctx.accepted_design}. " <>
      "Approved design digest: {ctx.accepted_design_digest}. " <>
      "Approval request ID: {ctx.accepted_design_request_id}. " <>
      "Approved evidence JSON: {ctx.accepted_design_evidence_json}. " <>
      "Implement the approved design in the same worktree and worker session; produce a " <>
      "reviewable diff; do not merge, push, or open a PR. Respond with ONLY one valid JSON " <>
      "object and no prose or Markdown: {\"status\":\"implemented\",\"summary\":\"what changed\"} " <>
      "or {\"status\":\"declined\",\"summary\":\"why no change was made\"}. Arbor treats this " <>
      "object as advisory only and decides the outcome from the owned workspace."
  end

  defp direct_implementation_prompt do
    direct_scope_prompt("IMPLEMENTATION PHASE", "{value}") <>
      "Implement the reviewed task in the worktree; produce a reviewable diff; do not merge, " <>
      "push, or open a PR. " <> implementation_response_contract()
  end

  defp direct_validation_rework_prompt do
    direct_scope_prompt("VALIDATION REWORK", "{value}") <>
      "Structured validation feedback JSON (may be empty on operator approval rework): " <>
      "{ctx.validation.feedback_json}. " <>
      "Operator approval note (when present): {ctx.approval_note}. " <>
      "Approval request id (when present): {ctx.approval_request_id}. " <>
      "Fix the validation issues in the same worktree without fabricating missing validator " <>
      "evidence. " <> implementation_response_contract()
  end

  defp direct_review_rework_prompt do
    direct_scope_prompt("COUNCIL REVIEW REWORK", "{value}") <>
      "Structured review feedback JSON: {ctx.review.feedback_json}. " <>
      "Address the council review feedback in the same worktree. " <>
      implementation_response_contract()
  end

  defp direct_operator_rework_prompt do
    direct_scope_prompt("OPERATOR REWORK", "{value}") <>
      "Operator note: {ctx.approval_note}. " <>
      "Address the operator feedback in the same worktree. " <>
      implementation_response_contract()
  end

  defp direct_scope_prompt(phase, task_placeholder) do
    "#{phase}. You are implementing an Arbor code change inside worktree " <>
      "{ctx.worktree_path}. Exact reviewed task: #{task_placeholder}. " <>
      "Frozen canonical work packet JSON: {ctx.coding_plan_work_packet_json}. " <>
      "Frozen compiler-owned plan review context JSON: " <>
      "{ctx.coding_plan_design_review_context_json}. "
  end

  defp approved_validation_rework_prompt("security_regression") do
    approved_scope_prompt("SECURITY REGRESSION VALIDATION REWORK", "{value}") <>
      "Structured validation feedback JSON (may be empty on operator approval rework): " <>
      "{ctx.validation.feedback_json}. " <>
      "Operator approval note (when present): {ctx.approval_note}. " <>
      "Approval request id (when present): {ctx.approval_request_id}. " <>
      "Fix the security regression validation issues in the same worktree and leave a fresh " <>
      "commit or uncommitted change without fabricating missing validator evidence. " <>
      implementation_response_contract()
  end

  defp approved_validation_rework_prompt(_validation_profile) do
    approved_scope_prompt("VALIDATION REWORK", "{value}") <>
      "Structured validation feedback JSON (may be empty on operator approval rework): " <>
      "{ctx.validation.feedback_json}. " <>
      "Operator approval note (when present): {ctx.approval_note}. " <>
      "Approval request id (when present): {ctx.approval_request_id}. " <>
      "Fix the validation issues in the same worktree without fabricating missing validator " <>
      "evidence. " <> implementation_response_contract()
  end

  defp approved_review_rework_prompt do
    approved_scope_prompt("COUNCIL REVIEW REWORK", "{value}") <>
      "Structured review feedback JSON: {ctx.review.feedback_json}. " <>
      "Address the council review feedback in the same worktree. " <>
      implementation_response_contract()
  end

  defp approved_operator_rework_prompt do
    approved_scope_prompt("OPERATOR REWORK", "{value}") <>
      "Operator note: {ctx.approval_note}. " <>
      "Address the operator feedback in the same worktree. " <>
      implementation_response_contract()
  end

  defp approved_scope_prompt(phase, task_placeholder) do
    "#{phase}. Exact reviewed task: #{task_placeholder}. " <>
      "Frozen canonical work packet JSON: {ctx.coding_plan_work_packet_json}. " <>
      "Frozen compiler-owned plan review context JSON: " <>
      "{ctx.coding_plan_design_review_context_json}. " <>
      "Approved design (exact): {ctx.accepted_design}. " <>
      "Approved design digest: {ctx.accepted_design_digest}. " <>
      "Approval request ID: {ctx.accepted_design_request_id}. " <>
      "Approved evidence JSON: {ctx.accepted_design_evidence_json}. "
  end

  defp implementation_response_contract do
    "For compatibility with archived graphs, respond with ONLY one valid JSON object and no " <>
      "prose or Markdown: {\"status\":\"implemented\",\"summary\":\"what changed\"} or " <>
      "{\"status\":\"declined\",\"summary\":\"why no change was made\"}. Arbor treats this " <>
      "object as advisory only and decides the outcome from the owned workspace."
  end

  defp rewrite_review_route(graph, "none", "default") do
    # Legacy submit_review=false keeps the structural skip-review edge so
    # no-review publication remains possible. Binding/human remove that edge.
    rewrite_edge(
      graph,
      "route_review",
      "route_publish",
      "context.review.tier_decision=auto_proceed",
      "route_publish",
      "context.review.tier_decision=auto_proceed"
    )
  end

  defp rewrite_review_route(graph, "binding", "default") do
    with {:ok, graph} <- remove_submit_review_false_edge(graph) do
      rewrite_edge(
        graph,
        "route_review",
        "route_publish",
        "context.review.tier_decision=auto_proceed",
        "route_publish",
        "context.review.tier_decision=auto_proceed"
      )
    end
  end

  defp rewrite_review_route(graph, "human_required", "default") do
    with {:ok, graph} <- remove_submit_review_false_edge(graph),
         {:ok, graph} <-
           rewrite_edge(
             graph,
             "route_review",
             "route_publish",
             "context.review.tier_decision=auto_proceed",
             "route_human_review",
             "context.review.tier_decision=auto_proceed"
           ),
         {:ok, graph} <-
           rewrite_edge(
             graph,
             "open_draft_pr",
             "status_pr_created",
             "outcome=success",
             "status_human_review_required",
             "outcome=success"
           ),
         {:ok, graph} <- remove_replaced_status_node(graph, "status_pr_created", "close_worker") do
      # Auto-proceed no longer reaches route_publish, and the skip-review edge
      # is gone, so the unattended publication terminals are dead. Drop them so
      # structural reachability stays sound while review remains mandatory.
      remove_unattended_publication_nodes(graph)
    end
  end

  # cross_app keeps default review-route semantics (does not weaken review).
  defp rewrite_review_route(graph, "none", "cross_app"),
    do: rewrite_review_route(graph, "none", "default")

  defp rewrite_review_route(graph, "binding", "cross_app"),
    do: rewrite_review_route(graph, "binding", "default")

  defp rewrite_review_route(graph, "human_required", "cross_app"),
    do: rewrite_review_route(graph, "human_required", "default")

  # contract_change keeps default review-route semantics (does not weaken review).
  defp rewrite_review_route(graph, "none", "contract_change"),
    do: rewrite_review_route(graph, "none", "default")

  defp rewrite_review_route(graph, "binding", "contract_change"),
    do: rewrite_review_route(graph, "binding", "default")

  defp rewrite_review_route(graph, "human_required", "contract_change"),
    do: rewrite_review_route(graph, "human_required", "default")

  defp rewrite_review_route(_graph, "none", "security_regression"),
    do: {:error, {:security_regression_review_profile_not_allowed, "none"}}

  defp rewrite_review_route(graph, "binding", "security_regression") do
    with {:ok, graph} <- remove_submit_review_false_edge(graph),
         {:ok, graph} <- route_security_eligible_review_to_attestation(graph) do
      {:ok, graph}
    end
  end

  defp rewrite_review_route(graph, "human_required", "security_regression") do
    with {:ok, graph} <- remove_submit_review_false_edge(graph),
         {:ok, graph} <- route_security_eligible_review_to_attestation(graph),
         {:ok, graph} <-
           rewrite_edge(
             graph,
             "route_validated_review",
             "route_publish",
             "context.review.tier_decision=auto_proceed",
             "route_human_review",
             "context.review.tier_decision=auto_proceed"
           ),
         {:ok, graph} <-
           rewrite_edge(
             graph,
             "open_draft_pr",
             "status_pr_created",
             "outcome=success",
             "status_human_review_required",
             "outcome=success"
           ),
         {:ok, graph} <- remove_replaced_status_node(graph, "status_pr_created", "close_worker") do
      remove_unattended_publication_nodes(graph)
    end
  end

  # Security regression may only claim a review attestation after Council issues
  # one. Tier routing stays on simple single-clause edges; attestation presence
  # is decided by the dormant branch nodes route_security_attested_{human,auto}.
  # Unattested human_review terminates at status_human_review_required (not
  # route_human_review, which can open a draft PR). Unattested auto_proceed
  # fails closed via error_review_tier_invalid.
  defp route_security_eligible_review_to_attestation(graph) do
    with {:ok, graph} <-
           rewrite_edge(
             graph,
             "route_review",
             "route_human_review",
             "context.review.tier_decision=human_review",
             "route_security_attested_human",
             "context.review.tier_decision=human_review"
           ) do
      rewrite_edge(
        graph,
        "route_review",
        "route_publish",
        "context.review.tier_decision=auto_proceed",
        "route_security_attested_auto",
        "context.review.tier_decision=auto_proceed"
      )
    end
  end

  defp activate_cross_app_window_loop(%Graph{} = graph) do
    with {:ok, graph} <- remove_cross_app_dormant_seed_edges(graph),
         {:ok, graph} <-
           rewrite_edge(
             graph,
             "route_validation_interaction",
             "status_validation_capacity_exceeded",
             "context.validation.interaction_outcome=\"\"&&context.validation.reason=validation_capacity_exceeded",
             "status_validation_capacity_exceeded",
             @cross_app_legacy_capacity_condition
           ),
         {:ok, graph} <-
           rewrite_edge(
             graph,
             "route_validation_interaction",
             "check_validation_passed",
             "context.validation.interaction_outcome=\"\"&&context.validation.reason!=validation_capacity_exceeded",
             "check_validation_passed",
             @cross_app_completed_condition
           ),
         {:ok, graph} <-
           add_conditional_edge(
             graph,
             "route_validation_interaction",
             "route_cross_app_window",
             @cross_app_capacity_condition
           ),
         {:ok, graph} <-
           rewrite_edge(
             graph,
             "route_cross_app_window",
             "hoist_cross_app_progress",
             nil,
             "hoist_cross_app_progress",
             @cross_app_capacity_condition
           ),
         {:ok, graph} <-
           add_unconditional_edge(
             graph,
             "route_cross_app_window",
             "error_cross_app_window_invalid"
           ),
         {:ok, graph} <-
           add_conditional_edge(
             graph,
             "route_validation_interaction",
             "check_validation_passed",
             @cross_app_domain_failure_condition
           ),
         {:ok, graph} <-
           rewrite_unconditional_edge(
             graph,
             "build_validation_rework_prompt",
             "capture_pre_turn_workspace",
             "clear_cross_app_progress"
           ),
         {:ok, graph} <-
           add_unconditional_edge(
             graph,
             "clear_cross_app_progress_binding",
             "capture_pre_turn_workspace"
           ) do
      {:ok, graph}
    end
  end

  defp drop_cross_app_dormant_nodes(%Graph{} = graph) do
    missing = Enum.reject(@cross_app_dormant_nodes, &Map.has_key?(graph.nodes, &1))

    if missing == [] do
      drop_ids = MapSet.new(@cross_app_dormant_nodes)

      nodes = Map.drop(graph.nodes, @cross_app_dormant_nodes)

      edges =
        Enum.reject(graph.edges, fn edge ->
          MapSet.member?(drop_ids, edge.from) or MapSet.member?(drop_ids, edge.to)
        end)

      {:ok, %{graph | nodes: nodes, edges: edges, adjacency: %{}, reverse_adjacency: %{}}}
    else
      {:error, {:missing_template_nodes, Enum.sort(missing)}}
    end
  end

  defp activate_descriptor_route(graph, %Plan{} = plan) do
    if descriptor_activated?(plan) do
      activate_descriptor_nodes(graph, plan)
    else
      drop_descriptor_dormant_nodes(graph)
    end
  end

  defp descriptor_activated?(%Plan{version: 2, candidate_materialization: descriptor} = plan)
       when is_map(descriptor) do
    checkpoint_policy(plan) == "design_required"
  end

  defp descriptor_activated?(_plan), do: false

  defp prune_descriptor_unreachable_nodes(%Graph{} = graph, %Plan{} = plan) do
    if descriptor_activated?(plan) do
      prune_unreachable_nodes(graph, "start")
    else
      {:ok, graph}
    end
  end

  defp prune_unreachable_nodes(%Graph{} = graph, entry_id) do
    if Map.has_key?(graph.nodes, entry_id) do
      adjacency =
        Enum.reduce(graph.edges, %{}, fn edge, acc ->
          Map.update(acc, edge.from, [edge.to], &[edge.to | &1])
        end)

      reachable = collect_reachable_ids([entry_id], adjacency, MapSet.new())

      nodes = Map.take(graph.nodes, MapSet.to_list(reachable))

      edges =
        Enum.filter(graph.edges, fn edge ->
          MapSet.member?(reachable, edge.from) and MapSet.member?(reachable, edge.to)
        end)

      subgraphs =
        Enum.map(graph.subgraphs, &retain_reachable_subgraph_nodes(&1, reachable))

      {:ok,
       %{
         graph
         | nodes: nodes,
           edges: edges,
           subgraphs: subgraphs,
           adjacency: %{},
           reverse_adjacency: %{}
       }}
    else
      {:error, {:missing_template_node, entry_id}}
    end
  end

  defp collect_reachable_ids([], _adjacency, visited), do: visited

  defp collect_reachable_ids([node_id | rest], adjacency, visited) do
    if MapSet.member?(visited, node_id) do
      collect_reachable_ids(rest, adjacency, visited)
    else
      next = Map.get(adjacency, node_id, [])
      collect_reachable_ids(next ++ rest, adjacency, MapSet.put(visited, node_id))
    end
  end

  defp retain_reachable_subgraph_nodes(subgraph, reachable) do
    cond do
      Map.has_key?(subgraph, :nodes) ->
        Map.update!(
          subgraph,
          :nodes,
          &Enum.filter(&1, fn id -> MapSet.member?(reachable, id) end)
        )

      Map.has_key?(subgraph, "nodes") ->
        Map.update!(
          subgraph,
          "nodes",
          &Enum.filter(&1, fn id -> MapSet.member?(reachable, id) end)
        )

      true ->
        subgraph
    end
  end

  defp activate_descriptor_nodes(graph, plan) do
    with {:ok, digest} <- CandidateMaterialization.digest(plan.candidate_materialization),
         {:ok, graph} <- remove_descriptor_dormant_seed_edges(graph),
         {:ok, graph} <- remove_descriptor_implementation_phase_edge(graph),
         {:ok, graph} <- rewrite_descriptor_pre_materialization_cleanup(graph),
         {:ok, graph} <-
           rewrite_unconditional_edge(
             graph,
             "format_accepted_design_evidence",
             "mark_implementation_phase",
             "close_design_worker"
           ),
         {:ok, graph} <- pin_materialize_digest(graph, digest),
         {:ok, graph} <- insert_descriptor_commit_hash_sanitizer(graph),
         {:ok, graph} <- rewrite_descriptor_cross_app_continuation(graph, plan),
         {:ok, graph} <- rewrite_descriptor_worker_close(graph, plan),
         {:ok, graph} <- insert_post_validate_resource_hoist(graph),
         {:ok, graph} <-
           rewrite_outgoing_condition(
             graph,
             "validate",
             "outcome=success",
             "hoist_post_validate_resource_id"
           ),
         {:ok, graph} <-
           rewrite_outgoing_condition(
             graph,
             "check_validation_passed",
             "outcome=success",
             "prep_expected_commit"
           ),
         {:ok, graph} <-
           rewrite_outgoing_condition(
             graph,
             "check_validation_passed",
             "outcome=fail",
             "status_validation_failed"
           ),
         {:ok, graph} <- insert_post_committed_resource_hoist(graph),
         {:ok, graph} <-
           rewrite_outgoing_condition(
             graph,
             "load_committed_change",
             "outcome=success",
             "hoist_committed_resource_id"
           ),
         {:ok, graph} <-
           rewrite_outgoing_condition(
             graph,
             "route_review",
             "context.review.tier_decision=rework",
             "status_review_failed"
           ),
         {:ok, graph} <-
           rewrite_outgoing_condition(
             graph,
             "route_validation_interaction",
             "context.validation.interaction_outcome=rework",
             "status_validation_failed"
           ),
         {:ok, graph} <- rewrite_descriptor_action_bindings(graph, plan),
         {:ok, graph} <- rewrite_descriptor_close_terminals(graph),
         {:ok, graph} <- rewrite_descriptor_post_close_pipeline_errors(graph) do
      {:ok, graph}
    end
  end

  defp pin_materialize_digest(graph, digest) do
    update_node(graph, "materialize_candidate", fn attrs ->
      with :ok <- require_action_attrs(attrs, "coding_candidate_materialize") do
        {:ok,
         attrs
         |> Map.put("param.pinned_descriptor_digest", digest)
         |> Map.put("context_keys", @descriptor_materialize_context_keys)}
      end
    end)
  end

  defp insert_descriptor_commit_hash_sanitizer(graph) do
    node =
      Node.from_attrs("sanitize_descriptor_commit_hash", %{
        "type" => "sanitize",
        "sanitize" => "command_injection",
        "source_key" => "commit_hash",
        "output_key" => "commit_hash"
      })

    graph = Graph.add_node(graph, node)

    with {:ok, graph} <-
           rewrite_unconditional_edge(
             graph,
             "hoist_descriptor_commit_hash",
             "materialize_candidate",
             "sanitize_descriptor_commit_hash"
           ) do
      add_unconditional_edge(graph, "sanitize_descriptor_commit_hash", "materialize_candidate")
    end
  end

  defp rewrite_descriptor_cross_app_continuation(graph, %Plan{validation_profile: "cross_app"}) do
    node =
      Node.from_attrs("hoist_materialize_window", %{
        "type" => "transform",
        "transform" => "json_extract",
        "source_key" => "cross_app_progress",
        "expression" => "window_ordinal",
        "output_key" => "materialize_window"
      })

    graph = Graph.add_node(graph, node)

    with {:ok, graph} <-
           rewrite_unconditional_edge(
             graph,
             "hoist_cross_app_progress_binding",
             "validate",
             "hoist_materialize_window"
           ) do
      add_unconditional_edge(graph, "hoist_materialize_window", "materialize_candidate")
    end
  end

  defp rewrite_descriptor_cross_app_continuation(graph, _plan), do: {:ok, graph}

  defp insert_post_validate_resource_hoist(graph) do
    node =
      Node.from_attrs("hoist_post_validate_resource_id", %{
        "type" => "transform",
        "transform" => "identity",
        "source_key" => "validation.resource_id",
        "output_key" => "validation_resource_id"
      })

    graph = Graph.add_node(graph, node)

    add_unconditional_edge(
      graph,
      "hoist_post_validate_resource_id",
      "route_validation_interaction"
    )
  end

  defp insert_post_committed_resource_hoist(graph) do
    node =
      Node.from_attrs("hoist_committed_resource_id", %{
        "type" => "transform",
        "transform" => "identity",
        "source_key" => "change.resource_id",
        "output_key" => "validation_resource_id"
      })

    graph = Graph.add_node(graph, node)
    add_unconditional_edge(graph, "hoist_committed_resource_id", "hoist_change_commit")
  end

  defp remove_descriptor_implementation_phase_edge(%Graph{} = graph) do
    condition = "context.worker_phase=implement"

    matches =
      Enum.count(graph.edges, fn edge ->
        edge.from == "route_worker_phase" and edge.to == "route_turn_progress" and
          Map.get(edge.attrs, "condition") == condition
      end)

    if matches == 1 do
      edges =
        Enum.reject(graph.edges, fn edge ->
          edge.from == "route_worker_phase" and edge.to == "route_turn_progress" and
            Map.get(edge.attrs, "condition") == condition
        end)

      {:ok, %{graph | edges: edges, adjacency: %{}, reverse_adjacency: %{}}}
    else
      {:error,
       {:unexpected_template_edge, "route_worker_phase", "route_turn_progress", condition,
        matches}}
    end
  end

  defp rewrite_descriptor_pre_materialization_cleanup(graph) do
    with {:ok, graph} <-
           rewrite_edge(
             graph,
             "close_worker",
             "route_release_mode",
             "outcome=success",
             "prep_release_mode_retain",
             "outcome=success"
           ),
         {:ok, graph} <-
           rewrite_edge(
             graph,
             "close_worker",
             "route_release_mode",
             "outcome=fail",
             "prep_release_mode_retain",
             "outcome=fail"
           ) do
      rewrite_unconditional_edge(
        graph,
        "status_descriptor_pipeline_error",
        "skip_descriptor_close",
        "prep_release_mode_retain"
      )
    end
  end

  defp rewrite_descriptor_post_close_pipeline_errors(graph) do
    with {:ok, graph} <-
           rewrite_unconditional_edge(
             graph,
             "error_validation_interaction_invalid",
             "status_pipeline_error_then_close",
             "status_descriptor_pipeline_error"
           ) do
      if Map.has_key?(graph.nodes, "error_cross_app_window_invalid") do
        rewrite_unconditional_edge(
          graph,
          "error_cross_app_window_invalid",
          "status_pipeline_error_then_close",
          "status_descriptor_pipeline_error"
        )
      else
        {:ok, graph}
      end
    end
  end

  defp rewrite_descriptor_worker_close(graph, _plan) do
    update_node(graph, "close_design_worker", fn attrs ->
      with :ok <- require_action_attrs(attrs, "acp_close_session") do
        # Candidate materialization needs proof that no delegated worker can
        # continue writing the workspace. Returning a pooled session is not a
        # quiescence boundary even when the current provider usually closes
        # tool-bound sessions on check-in.
        {:ok, Map.put(attrs, "param.return_to_pool", false)}
      end
    end)
  end

  defp rewrite_descriptor_action_bindings(graph, plan) do
    with {:ok, graph} <-
           update_node(graph, "load_committed_change", fn attrs ->
             with :ok <- require_action_attrs(attrs, "coding_workspace_committed_change") do
               {:ok, Map.put(attrs, "context_keys", @descriptor_committed_change_keys)}
             end
           end),
         {:ok, graph} <-
           update_node(graph, "review_change", fn attrs ->
             with :ok <- require_action_attrs(attrs, "council_review_change") do
               keys =
                 if plan.validation_profile == "security_regression" do
                   @descriptor_review_context_keys <> ",test_paths,validation_profile"
                 else
                   @descriptor_review_context_keys
                 end

               {:ok, Map.put(attrs, "context_keys", keys)}
             end
           end),
         {:ok, graph} <-
           update_node(graph, "publish_workspace", fn attrs ->
             with :ok <- require_action_attrs(attrs, "coding_workspace_release") do
               {:ok,
                attrs
                |> Map.put("context_keys", @descriptor_publish_keys)
                |> Map.put("param.require_candidate_binding", true)}
             end
           end) do
      append_validate_identity_keys(graph)
    end
  end

  defp append_validate_identity_keys(graph) do
    update_node(graph, "validate", fn attrs ->
      case Map.get(attrs, "context_keys") do
        keys when is_binary(keys) ->
          extras =
            @descriptor_validate_extra_keys
            |> String.split(",", trim: true)
            |> Enum.reject(&(&1 in String.split(keys, ",", trim: true)))
            |> Enum.join(",")

          if extras == "" do
            {:ok, attrs}
          else
            {:ok, Map.put(attrs, "context_keys", keys <> "," <> extras)}
          end

        _ ->
          {:error, :invalid_context_keys}
      end
    end)
  end

  defp rewrite_descriptor_close_terminals(graph) do
    Enum.reduce_while(@descriptor_close_terminals, {:ok, graph}, fn node_id, {:ok, graph} ->
      has_close? =
        Map.has_key?(graph.nodes, node_id) and
          Enum.any?(graph.edges, fn edge ->
            edge.from == node_id and edge.to == "close_worker" and
              is_nil(Map.get(edge.attrs, "condition"))
          end)

      cond do
        not has_close? ->
          {:cont, {:ok, graph}}

        true ->
          case rewrite_unconditional_edge(graph, node_id, "close_worker", "skip_descriptor_close") do
            {:ok, graph} -> {:cont, {:ok, graph}}
            {:error, reason} -> {:halt, {:error, reason}}
          end
      end
    end)
  end

  defp drop_descriptor_dormant_nodes(%Graph{} = graph) do
    missing = Enum.reject(@descriptor_dormant_nodes, &Map.has_key?(graph.nodes, &1))

    if missing == [] do
      drop_ids = MapSet.new(@descriptor_dormant_nodes)

      nodes = Map.drop(graph.nodes, @descriptor_dormant_nodes)

      edges =
        Enum.reject(graph.edges, fn edge ->
          MapSet.member?(drop_ids, edge.from) or MapSet.member?(drop_ids, edge.to)
        end)

      {:ok, %{graph | nodes: nodes, edges: edges, adjacency: %{}, reverse_adjacency: %{}}}
    else
      {:error, {:missing_template_nodes, Enum.sort(missing)}}
    end
  end

  defp remove_descriptor_dormant_seed_edges(%Graph{} = graph) do
    counts =
      Map.new(@descriptor_dormant_roots, fn root ->
        count =
          Enum.count(graph.edges, fn edge ->
            edge.from == "start" and edge.to == root and
              Map.get(edge.attrs, "condition") == @security_dormant_seed_condition
          end)

        {root, count}
      end)

    unexpected = Enum.reject(counts, fn {_root, count} -> count == 1 end)

    if unexpected == [] do
      roots = MapSet.new(@descriptor_dormant_roots)

      edges =
        Enum.reject(graph.edges, fn edge ->
          edge.from == "start" and MapSet.member?(roots, edge.to) and
            Map.get(edge.attrs, "condition") == @security_dormant_seed_condition
        end)

      {:ok, %{graph | edges: edges, adjacency: %{}, reverse_adjacency: %{}}}
    else
      {:error, {:unexpected_descriptor_dormant_seed_edges, Enum.sort(unexpected)}}
    end
  end

  defp remove_cross_app_dormant_seed_edges(%Graph{} = graph) do
    counts =
      Map.new(@cross_app_dormant_roots, fn root ->
        count =
          Enum.count(graph.edges, fn edge ->
            edge.from == "start" and edge.to == root and
              Map.get(edge.attrs, "condition") == @security_dormant_seed_condition
          end)

        {root, count}
      end)

    unexpected = Enum.reject(counts, fn {_root, count} -> count == 1 end)

    if unexpected == [] do
      roots = MapSet.new(@cross_app_dormant_roots)

      edges =
        Enum.reject(graph.edges, fn edge ->
          edge.from == "start" and MapSet.member?(roots, edge.to) and
            Map.get(edge.attrs, "condition") == @security_dormant_seed_condition
        end)

      {:ok, %{graph | edges: edges, adjacency: %{}, reverse_adjacency: %{}}}
    else
      {:error, {:unexpected_cross_app_dormant_seed_edges, Enum.sort(unexpected)}}
    end
  end

  defp add_conditional_edge(%Graph{} = graph, from, to, condition) do
    add_graph_edge(graph, from, to, %{"condition" => condition})
  end

  defp add_unconditional_edge(%Graph{} = graph, from, to) do
    add_graph_edge(graph, from, to, %{})
  end

  defp add_graph_edge(%Graph{} = graph, from, to, attrs) do
    cond do
      not Map.has_key?(graph.nodes, from) ->
        {:error, {:missing_template_node, from}}

      not Map.has_key?(graph.nodes, to) ->
        {:error, {:missing_template_node, to}}

      true ->
        edge = Edge.from_attrs(from, to, attrs)
        {:ok, %{Graph.add_edge(graph, edge) | adjacency: %{}, reverse_adjacency: %{}}}
    end
  end

  defp drop_security_dormant_nodes(%Graph{} = graph) do
    missing = Enum.reject(@security_dormant_nodes, &Map.has_key?(graph.nodes, &1))

    if missing == [] do
      drop_ids = MapSet.new(@security_dormant_nodes)

      nodes = Map.drop(graph.nodes, @security_dormant_nodes)

      edges =
        Enum.reject(graph.edges, fn edge ->
          MapSet.member?(drop_ids, edge.from) or MapSet.member?(drop_ids, edge.to)
        end)

      {:ok, %{graph | nodes: nodes, edges: edges, adjacency: %{}, reverse_adjacency: %{}}}
    else
      {:error, {:missing_template_nodes, Enum.sort(missing)}}
    end
  end

  defp remove_security_dormant_seed_edges(%Graph{} = graph) do
    counts =
      Map.new(@security_dormant_roots, fn root ->
        count =
          Enum.count(graph.edges, fn edge ->
            edge.from == "start" and edge.to == root and
              Map.get(edge.attrs, "condition") == @security_dormant_seed_condition
          end)

        {root, count}
      end)

    unexpected = Enum.reject(counts, fn {_root, count} -> count == 1 end)

    if unexpected == [] do
      roots = MapSet.new(@security_dormant_roots)

      edges =
        Enum.reject(graph.edges, fn edge ->
          edge.from == "start" and MapSet.member?(roots, edge.to) and
            Map.get(edge.attrs, "condition") == @security_dormant_seed_condition
        end)

      {:ok, %{graph | edges: edges, adjacency: %{}, reverse_adjacency: %{}}}
    else
      {:error, {:unexpected_security_dormant_seed_edges, Enum.sort(unexpected)}}
    end
  end

  # For binding/human plans submit_review is always true, so the template's
  # submit_review=false bypass is infeasible. Removing it makes review
  # dominance structural rather than a runtime context assumption.
  defp remove_submit_review_false_edge(%Graph{} = graph) do
    matches =
      Enum.count(graph.edges, fn edge ->
        edge.from == "route_after_commit" and edge.to == "route_publish" and
          Map.get(edge.attrs, "condition") == "context.submit_review=false"
      end)

    if matches == 1 do
      edges =
        Enum.reject(graph.edges, fn edge ->
          edge.from == "route_after_commit" and edge.to == "route_publish" and
            Map.get(edge.attrs, "condition") == "context.submit_review=false"
        end)

      {:ok, %{graph | edges: edges, adjacency: %{}, reverse_adjacency: %{}}}
    else
      {:error,
       {:unexpected_template_edge, "route_after_commit", "route_publish",
        "context.submit_review=false", matches}}
    end
  end

  defp remove_unattended_publication_nodes(%Graph{} = graph) do
    # route_publish must already be unreachable (no external predecessors). Its
    # only dependents (status_change_committed, optional PR prep edge) drop with it.
    route_incoming =
      Enum.filter(graph.edges, fn edge ->
        edge.to == "route_publish" and edge.from != "route_publish"
      end)

    cond do
      not Map.has_key?(graph.nodes, "route_publish") ->
        {:error, {:missing_template_node, "route_publish"}}

      not Map.has_key?(graph.nodes, "status_change_committed") ->
        {:error, {:missing_template_node, "status_change_committed"}}

      route_incoming != [] ->
        {:error,
         {:unexpected_template_node, "route_publish",
          {:remaining_incoming_edges, length(route_incoming)}}}

      true ->
        drop_ids = MapSet.new(["route_publish", "status_change_committed"])

        nodes =
          Enum.reduce(drop_ids, graph.nodes, fn id, acc ->
            Map.delete(acc, id)
          end)

        edges =
          Enum.reject(graph.edges, fn edge ->
            MapSet.member?(drop_ids, edge.from) or MapSet.member?(drop_ids, edge.to)
          end)

        {:ok, %{graph | nodes: nodes, edges: edges, adjacency: %{}, reverse_adjacency: %{}}}
    end
  end

  defp remove_replaced_status_node(%Graph{} = graph, node_id, expected_successor) do
    incoming = Enum.filter(graph.edges, &(&1.to == node_id))
    outgoing = Enum.filter(graph.edges, &(&1.from == node_id))

    expected_outgoing? =
      match?([%{to: ^expected_successor, attrs: attrs}] when map_size(attrs) == 0, outgoing)

    cond do
      not Map.has_key?(graph.nodes, node_id) ->
        {:error, {:missing_template_node, node_id}}

      incoming != [] ->
        {:error,
         {:unexpected_template_node, node_id, {:remaining_incoming_edges, length(incoming)}}}

      not expected_outgoing? ->
        {:error,
         {:unexpected_template_node, node_id, {:unexpected_outgoing_edges, length(outgoing)}}}

      true ->
        {:ok,
         %{
           graph
           | nodes: Map.delete(graph.nodes, node_id),
             edges: Enum.reject(graph.edges, &(&1.from == node_id)),
             adjacency: %{},
             reverse_adjacency: %{}
         }}
    end
  end

  defp update_node(%Graph{} = graph, node_id, update_fun) do
    case Map.fetch(graph.nodes, node_id) do
      {:ok, node} ->
        case update_fun.(node.attrs) do
          {:ok, attrs} ->
            {:ok, %{graph | nodes: Map.put(graph.nodes, node_id, %{node | attrs: attrs})}}

          {:error, reason} ->
            {:error, {:unexpected_template_node, node_id, reason}}
        end

      :error ->
        {:error, {:missing_template_node, node_id}}
    end
  end

  defp require_action_node(%Graph{} = graph, node_id, action) do
    case Map.fetch(graph.nodes, node_id) do
      {:ok, node} ->
        case require_action_attrs(node.attrs, action) do
          :ok -> :ok
          {:error, reason} -> {:error, {:unexpected_template_node, node_id, reason}}
        end

      :error ->
        {:error, {:missing_template_node, node_id}}
    end
  end

  defp require_action_attrs(attrs, action) do
    require_attrs(attrs, %{"type" => "exec", "target" => "action", "action" => action})
  end

  defp require_attrs(attrs, expected) do
    case Enum.find(expected, fn {key, value} -> Map.get(attrs, key) != value end) do
      nil -> :ok
      {key, value} -> {:error, {:expected_attribute, key, value, Map.get(attrs, key)}}
    end
  end

  defp rewrite_outgoing_condition(%Graph{} = graph, from, condition, new_to) do
    matches =
      Enum.filter(graph.edges, fn edge ->
        edge.from == from and Map.get(edge.attrs, "condition") == condition
      end)

    case matches do
      [%{to: to}] ->
        rewrite_edge(graph, from, to, condition, new_to, condition)

      _other ->
        {:error, {:unexpected_template_edge, from, condition, length(matches)}}
    end
  end

  defp rewrite_edge(%Graph{} = graph, from, to, condition, new_to, new_condition) do
    matches =
      Enum.count(graph.edges, fn edge ->
        edge.from == from and edge.to == to and Map.get(edge.attrs, "condition") == condition
      end)

    if matches == 1 do
      edges =
        Enum.map(graph.edges, fn edge ->
          if edge.from == from and edge.to == to and Map.get(edge.attrs, "condition") == condition do
            attrs =
              if is_nil(new_condition),
                do: Map.delete(edge.attrs, "condition"),
                else: Map.put(edge.attrs, "condition", new_condition)

            %{edge | to: new_to, attrs: attrs}
          else
            edge
          end
        end)

      {:ok, %{graph | edges: edges, adjacency: %{}, reverse_adjacency: %{}}}
    else
      {:error, {:unexpected_template_edge, from, to, condition, matches}}
    end
  end

  defp rewrite_unconditional_edge(graph, from, to, new_to) do
    rewrite_edge(graph, from, to, nil, new_to, nil)
  end

  defp put_graph_metadata(graph, plan, plan_fingerprint, catalog_digest) do
    metadata = %{
      @graph_metadata_keys.compiler_version => @compiler_version,
      @graph_metadata_keys.template_version => Profiles.template_version(),
      @graph_metadata_keys.plan_version => Integer.to_string(plan.version),
      @graph_metadata_keys.plan_fingerprint => plan_fingerprint,
      @graph_metadata_keys.task_class => plan.task_class,
      @graph_metadata_keys.validation_profile => plan.validation_profile,
      @graph_metadata_keys.review_profile => plan.review_profile,
      @graph_metadata_keys.action_catalog_digest => catalog_digest
    }

    metadata = maybe_put_graph_work_packet_digest(metadata, plan)

    attrs =
      graph.attrs
      |> Map.delete(@graph_metadata_keys.work_packet_digest)
      |> Map.merge(metadata)

    %{graph | attrs: attrs}
  end

  defp maybe_put_graph_work_packet_digest(metadata, %Plan{version: 2} = plan),
    do: Map.put(metadata, @graph_metadata_keys.work_packet_digest, plan.work_packet_digest)

  defp maybe_put_graph_work_packet_digest(metadata, _plan),
    do: Map.delete(metadata, @graph_metadata_keys.work_packet_digest)

  defp verify_canonical_roundtrip(graph, source) do
    if DotSerializer.serialize(graph) == source do
      :ok
    else
      {:error, :generated_dot_not_canonical}
    end
  end

  defp validate_known_handler_types(%Graph{} = graph) do
    known = MapSet.new(HandlerSchema.known_types())

    unknown =
      graph.nodes
      |> Enum.flat_map(fn {node_id, node} ->
        handler_type = Registry.node_type(node)
        if MapSet.member?(known, handler_type), do: [], else: [[node_id, handler_type]]
      end)
      |> Enum.sort()

    if unknown == [], do: :ok, else: {:error, {:unknown_handler_types, unknown}}
  end

  defp validate_action_nodes(%Graph{} = graph, action_catalog) do
    graph.nodes
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.reduce_while(:ok, fn {node_id, node}, :ok ->
      if Registry.node_type(node) == "exec" and Map.get(node.attrs, "target") == "action" do
        case validate_action_node(node_id, node.attrs, action_catalog) do
          :ok -> {:cont, :ok}
          {:error, _reason} = error -> {:halt, error}
        end
      else
        {:cont, :ok}
      end
    end)
  end

  defp validate_action_node(node_id, attrs, action_catalog) do
    action = Map.get(attrs, "action")

    if not is_binary(action) or action == "" do
      {:error, {:invalid_action_node, node_id, :missing_action}}
    else
      case ActionCatalog.fetch(action_catalog, action) do
        {:ok, spec} -> validate_action_parameters(node_id, action, attrs, spec)
        :error -> {:error, {:unknown_action, node_id, action}}
      end
    end
  end

  defp validate_action_parameters(node_id, action, attrs, spec) do
    with {:ok, properties, required} <- normalize_parameter_schema(node_id, action, spec),
         {:ok, context_names} <- parse_context_keys(node_id, attrs),
         {:ok, static_params} <- parse_static_params(node_id, attrs),
         {:ok, timeout_param} <- parse_timeout_budget_parameter(node_id, attrs),
         :ok <- reject_duplicate_parameter_sources(node_id, context_names, static_params),
         supplied =
           Enum.uniq(context_names ++ Map.keys(static_params) ++ List.wrap(timeout_param)),
         :ok <- reject_unknown_parameters(node_id, action, supplied, properties),
         :ok <- reject_missing_parameters(node_id, action, supplied, required) do
      validate_static_parameter_types(node_id, action, static_params, properties)
    end
  end

  defp normalize_parameter_schema(node_id, action, %{"parameters_schema" => schema})
       when is_map(schema) do
    properties = Map.get(schema, "properties", %{})
    required = Map.get(schema, "required", [])
    root_type = Map.get(schema, "type", "object")

    cond do
      root_type != "object" ->
        {:error, {:invalid_action_schema, node_id, action, :expected_object}}

      not is_map(properties) or
          not Enum.all?(properties, fn {key, value} ->
            is_binary(key) and is_map(value)
          end) ->
        {:error, {:invalid_action_schema, node_id, action, :invalid_properties}}

      not is_list(required) or not Enum.all?(required, &is_binary/1) ->
        {:error, {:invalid_action_schema, node_id, action, :invalid_required}}

      length(required) != length(Enum.uniq(required)) ->
        {:error, {:invalid_action_schema, node_id, action, :duplicate_required}}

      Enum.any?(required, &(not Map.has_key?(properties, &1))) ->
        {:error, {:invalid_action_schema, node_id, action, :required_property_missing}}

      true ->
        {:ok, properties, required}
    end
  end

  defp normalize_parameter_schema(node_id, action, _spec),
    do: {:error, {:invalid_action_schema, node_id, action, :missing_parameters_schema}}

  defp parse_context_keys(node_id, attrs) do
    case Map.get(attrs, "context_keys") do
      nil ->
        {:ok, []}

      value when is_binary(value) ->
        source_keys = value |> String.split(",", trim: true) |> Enum.map(&String.trim/1)
        names = Enum.map(source_keys, &context_parameter_name/1)

        cond do
          Enum.any?(source_keys, &(&1 == "")) ->
            {:error, {:invalid_action_node, node_id, :empty_context_key}}

          length(names) != length(Enum.uniq(names)) ->
            {:error, {:invalid_action_node, node_id, :duplicate_context_keys}}

          true ->
            {:ok, names}
        end

      _value ->
        {:error, {:invalid_action_node, node_id, :invalid_context_keys}}
    end
  end

  defp context_parameter_name(context_key) do
    context_key
    |> String.split(".")
    |> List.last()
  end

  defp parse_static_params(node_id, attrs) do
    attrs
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.reduce_while({:ok, %{}}, fn {key, value}, {:ok, params} ->
      case static_parameter_name(key) do
        nil ->
          {:cont, {:ok, params}}

        "" ->
          {:halt, {:error, {:invalid_action_node, node_id, :empty_static_parameter}}}

        name ->
          if Map.has_key?(params, name) do
            {:halt,
             {:error, {:invalid_action_node, node_id, {:duplicate_static_parameter, name}}}}
          else
            {:cont, {:ok, Map.put(params, name, value)}}
          end
      end
    end)
  end

  defp static_parameter_name("param." <> name), do: name
  defp static_parameter_name("arg." <> name), do: name
  defp static_parameter_name(_key), do: nil

  defp parse_timeout_budget_parameter(node_id, attrs) do
    case DeadlineBudget.binding_parameter(attrs) do
      {:ok, param_name} ->
        {:ok, param_name}

      {:error, reason} ->
        {:error, {:invalid_action_node, node_id, reason}}
    end
  end

  defp reject_duplicate_parameter_sources(node_id, context_names, static_params) do
    duplicates = context_names |> Enum.filter(&Map.has_key?(static_params, &1)) |> Enum.sort()

    if duplicates == [] do
      :ok
    else
      {:error, {:invalid_action_node, node_id, {:duplicate_parameter_sources, duplicates}}}
    end
  end

  defp reject_unknown_parameters(node_id, action, supplied, properties) do
    unknown = supplied |> Enum.reject(&Map.has_key?(properties, &1)) |> Enum.sort()

    if unknown == [] do
      :ok
    else
      {:error, {:unknown_action_parameters, node_id, action, unknown}}
    end
  end

  defp reject_missing_parameters(node_id, action, supplied, required) do
    supplied = MapSet.new(supplied)
    missing = required |> Enum.reject(&MapSet.member?(supplied, &1)) |> Enum.sort()

    if missing == [] do
      :ok
    else
      {:error, {:missing_action_parameters, node_id, action, missing}}
    end
  end

  defp validate_static_parameter_types(node_id, action, static_params, properties) do
    static_params
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.reduce_while(:ok, fn {name, value}, :ok ->
      schema = Map.fetch!(properties, name)

      case normalize_static_parameter_schema(node_id, action, name, schema) do
        {:ok, normalized_schema} ->
          if static_parameter_valid?(value, normalized_schema) do
            {:cont, :ok}
          else
            expected = static_type_descriptor(normalized_schema.types)

            {:halt,
             {:error, {:invalid_static_action_parameter, node_id, action, name, expected, value}}}
          end

        {:error, _reason} = error ->
          {:halt, error}
      end
    end)
  end

  defp normalize_static_parameter_schema(node_id, action, name, schema) do
    with {:ok, types} <- normalize_static_schema_types(schema),
         {:ok, enum} <- normalize_static_enum(schema),
         {:ok, numeric_constraints} <- normalize_numeric_constraints(schema),
         {:ok, string_constraints} <- normalize_string_constraints(schema) do
      {:ok,
       %{
         types: types,
         enum: enum,
         numeric_constraints: numeric_constraints,
         string_constraints: string_constraints
       }}
    else
      {:error, reason} ->
        {:error,
         {:invalid_action_schema, node_id, action, {:invalid_parameter_schema, name, reason}}}
    end
  end

  defp normalize_static_schema_types(schema) do
    case Map.fetch(schema, "type") do
      :error ->
        {:ok, nil}

      {:ok, type} when type in @static_schema_types ->
        {:ok, [type]}

      {:ok, types} when is_list(types) ->
        cond do
          types == [] ->
            {:error, :empty_type_union}

          not Enum.all?(types, &is_binary/1) ->
            {:error, :invalid_type_union}

          length(types) != length(Enum.uniq(types)) ->
            {:error, :duplicate_type_union}

          true ->
            unsupported = Enum.reject(types, &(&1 in @static_schema_types))

            if unsupported == [] do
              {:ok, types}
            else
              {:error, {:unsupported_types, Enum.sort(unsupported)}}
            end
        end

      {:ok, type} when is_binary(type) ->
        {:error, {:unsupported_type, type}}

      {:ok, _type} ->
        {:error, :invalid_type}
    end
  end

  defp normalize_static_enum(schema) do
    case Map.fetch(schema, "enum") do
      :error ->
        {:ok, nil}

      {:ok, values} when is_list(values) and values != [] ->
        if length(values) == length(Enum.uniq(values)) do
          {:ok, values}
        else
          {:error, :duplicate_enum_values}
        end

      {:ok, _values} ->
        {:error, :invalid_enum}
    end
  end

  defp normalize_numeric_constraints(schema) do
    normalize_constraints(schema, @numeric_schema_constraints, fn value -> is_number(value) end)
  end

  defp normalize_string_constraints(schema) do
    normalize_constraints(schema, @string_schema_constraints, fn value ->
      is_integer(value) and value >= 0
    end)
  end

  defp normalize_constraints(schema, keys, valid?) do
    Enum.reduce_while(keys, {:ok, %{}}, fn key, {:ok, constraints} ->
      case Map.fetch(schema, key) do
        :error ->
          {:cont, {:ok, constraints}}

        {:ok, value} ->
          if valid?.(value) do
            {:cont, {:ok, Map.put(constraints, key, value)}}
          else
            {:halt, {:error, {:invalid_constraint, key}}}
          end
      end
    end)
  end

  defp static_type_descriptor(nil), do: nil
  defp static_type_descriptor([type]), do: type
  defp static_type_descriptor(types), do: types

  defp static_parameter_valid?(value, %{types: nil} = schema) do
    type = infer_static_type(value)
    static_candidate_valid?(type, value, schema)
  end

  defp static_parameter_valid?(value, %{types: types} = schema) do
    Enum.any?(types, fn type ->
      case coerce_static_value(value, type) do
        {:ok, coerced} -> static_candidate_valid?(type, coerced, schema)
        :error -> false
      end
    end)
  end

  defp infer_static_type(value) when is_binary(value), do: "string"
  defp infer_static_type(value) when is_boolean(value), do: "boolean"
  defp infer_static_type(value) when is_integer(value), do: "integer"
  defp infer_static_type(value) when is_float(value), do: "number"
  defp infer_static_type(value) when is_list(value), do: "array"
  defp infer_static_type(value) when is_map(value) and not is_struct(value), do: "object"
  defp infer_static_type(_value), do: nil

  defp coerce_static_value(value, "string") when is_binary(value), do: {:ok, value}
  defp coerce_static_value(value, "boolean") when is_boolean(value), do: {:ok, value}
  defp coerce_static_value("true", "boolean"), do: {:ok, true}
  defp coerce_static_value("false", "boolean"), do: {:ok, false}
  defp coerce_static_value(value, "integer") when is_integer(value), do: {:ok, value}

  defp coerce_static_value(value, "integer") when is_binary(value) do
    case Integer.parse(value) do
      {integer, ""} -> {:ok, integer}
      _other -> :error
    end
  end

  defp coerce_static_value(value, "number") when is_number(value), do: {:ok, value}

  defp coerce_static_value(value, "number") when is_binary(value) do
    case Integer.parse(value) do
      {integer, ""} ->
        {:ok, integer}

      _other ->
        case Float.parse(value) do
          {number, ""} -> {:ok, number}
          _other -> :error
        end
    end
  end

  defp coerce_static_value(value, "array") when is_list(value), do: {:ok, value}

  defp coerce_static_value(value, "object") when is_map(value) and not is_struct(value),
    do: {:ok, value}

  defp coerce_static_value(_value, _type), do: :error

  defp static_candidate_valid?(type, value, schema) do
    enum_valid?(value, schema.enum) and
      numeric_constraints_valid?(type, value, schema.numeric_constraints) and
      string_constraints_valid?(type, value, schema.string_constraints)
  end

  defp enum_valid?(_value, nil), do: true
  defp enum_valid?(value, enum), do: Enum.any?(enum, &(&1 == value))

  defp numeric_constraints_valid?(type, value, constraints)
       when type in ["integer", "number"] do
    Enum.all?(constraints, fn
      {"minimum", minimum} -> value >= minimum
      {"maximum", maximum} -> value <= maximum
      {"exclusiveMinimum", minimum} -> value > minimum
      {"exclusiveMaximum", maximum} -> value < maximum
    end)
  end

  defp numeric_constraints_valid?(_type, _value, _constraints), do: true

  defp string_constraints_valid?("string", value, constraints) do
    if String.valid?(value) do
      length = String.length(value)

      Enum.all?(constraints, fn
        {"minLength", minimum} -> length >= minimum
        {"maxLength", maximum} -> length <= maximum
      end)
    else
      false
    end
  end

  defp string_constraints_valid?(_type, _value, _constraints), do: true

  defp validate_reviewed_structure(graph, %Plan{} = plan) do
    opts = if descriptor_activated?(plan), do: [exclude: ["reachability"]], else: []

    graph
    |> StructuralValidator.validate(opts)
    |> reject_error_diagnostics(:structural_validation_failed)
  end

  defp validate_executable_structure(graph) do
    graph
    |> StructuralValidator.validate()
    |> reject_error_diagnostics(:structural_validation_failed)
  end

  # Descriptor specialization starts from a template whose complete profile
  # inventory was admitted above, then removes only nodes unreachable from the
  # canonical start after the reviewed edge rewrites. The descriptor semantic
  # preflight owns the surviving route's exact nodes, actions, bindings, and
  # dominance; applying the unspecialized profile inventory here would require
  # dead implementation and rework code to remain in the executable graph.
  defp validate_executable_requirements(profile, graph, %Plan{} = plan) do
    if descriptor_activated?(plan) do
      :ok
    else
      Profiles.validate_requirements(profile, graph)
    end
  end

  defp validate_executable_semantics(graph, %Plan{} = plan, policy, opts) do
    if descriptor_activated?(plan) do
      SemanticPreflight.validate(graph, policy, Keyword.put(opts, :graph_phase, :executable))
    else
      :ok
    end
  end

  defp compile_ir(graph) do
    case IRCompiler.compile(graph) do
      {:ok, compiled_graph} -> {:ok, compiled_graph}
      {:error, reason} -> {:error, {:ir_compile_failed, reason}}
    end
  end

  defp validate_typed_graph(graph) do
    graph
    |> IRValidator.validate()
    |> reject_error_diagnostics(:typed_validation_failed)
  end

  defp reject_error_diagnostics(diagnostics, tag) do
    errors =
      diagnostics
      |> Enum.filter(&(&1.severity == :error))
      |> Enum.map(&diagnostic_to_map/1)
      |> Enum.sort_by(&{&1["rule"], &1["node_id"] || "", &1["message"]})

    if errors == [], do: :ok, else: {:error, {tag, errors}}
  end

  defp diagnostic_to_map(diagnostic) do
    %{
      "rule" => diagnostic.rule,
      "severity" => Atom.to_string(diagnostic.severity),
      "message" => diagnostic.message,
      "node_id" => diagnostic.node_id,
      "edge" => diagnostic_edge(diagnostic.edge),
      "fix" => diagnostic.fix
    }
  end

  defp diagnostic_edge(nil), do: nil
  defp diagnostic_edge({from, to}), do: [from, to]

  defp build_initial_values(
         plan,
         validation_program,
         plan_fingerprint,
         catalog_digest,
         work_packet_json,
         design_review_context_json
       ) do
    submit_review = plan.review_profile != "none"

    %{
      "task" => plan.task,
      "repo_path" => plan.repo_root,
      "base_ref" => plan.base_ref,
      "acp_agent" => plan.worker["provider"],
      "open_pr" => bool_string(plan.output["draft_pr"]),
      "retain_workspace" => bool_string(plan.output["retain_workspace"]),
      "submit_review" => bool_string(submit_review),
      "timeout" => plan.budgets["wall_clock_ms"],
      "inactivity_timeout_ms" => plan.budgets["inactivity_timeout_ms"],
      "coding_plan_validation_program" => validation_program,
      @graph_metadata_keys.compiler_version => @compiler_version,
      @graph_metadata_keys.template_version => Profiles.template_version(),
      @graph_metadata_keys.plan_version => plan.version,
      @graph_metadata_keys.plan_fingerprint => plan_fingerprint,
      @graph_metadata_keys.task_class => plan.task_class,
      @graph_metadata_keys.validation_profile => plan.validation_profile,
      @graph_metadata_keys.review_profile => plan.review_profile,
      @graph_metadata_keys.action_catalog_digest => catalog_digest
    }
    |> maybe_put("branch_name", plan.workspace_policy["branch_name"])
    |> maybe_put("worktree_base_dir", plan.workspace_policy["worktree_base_dir"])
    |> maybe_put("model", plan.worker["model"])
    |> maybe_put_initial_work_packet(plan, work_packet_json, design_review_context_json)
    |> maybe_put_initial_work_packet_digest(plan)
    |> maybe_put_test_paths(plan)
    |> maybe_put_initial_descriptor(plan)
  end

  defp maybe_put_initial_descriptor(values, %Plan{} = plan) do
    if descriptor_activated?(plan) do
      descriptor = plan.candidate_materialization

      case CandidateMaterialization.digest(descriptor) do
        {:ok, digest} ->
          Map.merge(values, %{
            @initial_context_keys.candidate_materialization => descriptor,
            @initial_context_keys.candidate_materialization_digest => digest,
            @initial_context_keys.source_commit_oid => descriptor["source_commit_oid"],
            @initial_context_keys.expected_tree_oid => descriptor["expected_tree_oid"],
            "materialize_window" => 0
          })

        {:error, _reason} ->
          values
      end
    else
      values
      |> Map.delete(@initial_context_keys.candidate_materialization)
      |> Map.delete(@initial_context_keys.candidate_materialization_digest)
      |> Map.delete(@initial_context_keys.source_commit_oid)
      |> Map.delete(@initial_context_keys.expected_tree_oid)
    end
  end

  # LOCKSTEP: Compilation.maybe_put_initial_work_packet/3 deliberately
  # recomputes this same materialization (including the design_gate
  # condition) as an independent cross-check of compiler output. Change
  # the two functions together or the verifier will reject compilations.
  defp maybe_put_initial_work_packet(
         values,
         %Plan{version: 2} = plan,
         work_packet_json,
         design_review_context_json
       ) do
    values =
      Map.merge(values, %{
        @initial_context_keys.work_packet => plan.work_packet,
        @initial_context_keys.work_packet_json => work_packet_json,
        @initial_context_keys.design_review_context_json => design_review_context_json,
        @initial_context_keys.checkpoint_policy =>
          Map.fetch!(plan.work_packet, "checkpoint_policy"),
        @initial_context_keys.packet_constraints =>
          packet_claim_list(plan.work_packet, "constraints"),
        @initial_context_keys.packet_success_criteria =>
          packet_claim_list(plan.work_packet, "success_criteria")
      })

    case {checkpoint_policy(plan), design_gate(plan)} do
      {"design_required", gate} when gate in ["council", "council_then_operator"] ->
        Map.put(values, @initial_context_keys.design_gate, gate)

      _ ->
        Map.delete(values, @initial_context_keys.design_gate)
    end
  end

  defp maybe_put_initial_work_packet(
         values,
         _plan,
         _work_packet_json,
         _design_review_context_json
       ) do
    values
    |> Map.delete(@initial_context_keys.work_packet)
    |> Map.delete(@initial_context_keys.work_packet_json)
    |> Map.delete(@initial_context_keys.design_review_context_json)
    |> Map.delete(@initial_context_keys.checkpoint_policy)
    |> Map.delete(@initial_context_keys.design_gate)
    |> Map.delete(@initial_context_keys.packet_constraints)
    |> Map.delete(@initial_context_keys.packet_success_criteria)
  end

  defp packet_claim_list(work_packet, key) when is_map(work_packet) do
    case Map.get(work_packet, key, []) do
      list when is_list(list) -> list
      _other -> []
    end
  end

  defp packet_claim_list(_work_packet, _key), do: []

  defp maybe_put_initial_work_packet_digest(values, %Plan{version: 2} = plan),
    do: Map.put(values, @graph_metadata_keys.work_packet_digest, plan.work_packet_digest)

  defp maybe_put_initial_work_packet_digest(values, _plan),
    do: Map.delete(values, @graph_metadata_keys.work_packet_digest)

  defp maybe_put_test_paths(values, %Plan{validation_profile: "security_regression"} = plan),
    do: Map.put(values, "test_paths", plan.requested_paths)

  defp maybe_put_test_paths(values, _plan), do: values

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  defp put_optional_static_param(attrs, key, nil), do: Map.delete(attrs, key)
  defp put_optional_static_param(attrs, key, value), do: Map.put(attrs, key, value)

  defp bool_string(true), do: "true"
  defp bool_string(false), do: "false"

  defp checkpoint_policy(%Plan{version: 2, work_packet: work_packet}),
    do: Map.fetch!(work_packet, "checkpoint_policy")

  defp checkpoint_policy(_plan), do: "direct"

  @doc false
  @spec semantic_preflight_options(
          Plan.t(),
          pos_integer(),
          pos_integer() | nil,
          pos_integer() | nil
        ) ::
          {:ok, keyword()} | {:error, term()}
  def semantic_preflight_options(
        %Plan{} = plan,
        validation_timeout_ms,
        validation_test_stage_timeout_ms,
        validation_stage_timeout_ms \\ nil
      ) do
    with {:ok, work_packet_json} <- canonical_work_packet_json(plan),
         {:ok, plan_fingerprint} <- fingerprint(Plan.to_map(plan), :plan),
         {:ok, design_review_context_json} <-
           DesignReviewContext.canonical_json(plan, plan_fingerprint) do
      {:ok,
       [
         review_profile: plan.review_profile,
         worker_use_pool: plan.worker["use_pool"],
         worker_resume_session_id: plan.worker["resume_session_id"],
         worker_permission_mode: plan.worker["permission_mode"],
         worker_model: plan.worker["model"],
         checkpoint_policy: checkpoint_policy(plan),
         design_gate: effective_design_gate(plan),
         checkpoint_work_packet_json: work_packet_json,
         checkpoint_design_review_context_json: design_review_context_json,
         rework_max_cycles: plan.rework["max_cycles"],
         rework_stop_conditions: plan.rework["stop_conditions"],
         validation_timeout_ms: validation_timeout_ms,
         validation_test_stage_timeout_ms: validation_test_stage_timeout_ms,
         validation_stage_timeout_ms: validation_stage_timeout_ms,
         candidate_materialization: descriptor_activated?(plan),
         candidate_materialization_digest: descriptor_digest(plan)
       ]}
    end
  end

  defp descriptor_digest(%Plan{} = plan) do
    if descriptor_activated?(plan) do
      case CandidateMaterialization.digest(plan.candidate_materialization) do
        {:ok, digest} -> digest
        {:error, _reason} -> nil
      end
    else
      nil
    end
  end

  defp canonical_work_packet_json(%Plan{version: 2, work_packet: work_packet}),
    do: WorkPacket.canonical_bytes(work_packet)

  defp canonical_work_packet_json(_plan), do: {:ok, "{}"}

  defp build_manifest(
         plan,
         graph,
         graph_hash,
         plan_fingerprint,
         catalog_digest,
         execution_manifest,
         execution_manifest_digest
       ) do
    %{
      "compiler_version" => @compiler_version,
      "template_version" => Profiles.template_version(),
      "graph_hash" => graph_hash,
      "plan_fingerprint" => plan_fingerprint,
      "plan_version" => plan.version,
      "task_class" => plan.task_class,
      "validation_profile" => plan.validation_profile,
      "review_profile" => plan.review_profile,
      "overlays" => plan.overlays,
      "action_catalog_digest" => catalog_digest,
      "execution_manifest" => execution_manifest,
      "execution_manifest_digest" => execution_manifest_digest,
      "action_names" => generated_action_names(graph),
      "handler_types" => generated_handler_types(graph)
    }
    |> maybe_put_manifest_work_packet_digest(plan)
  end

  defp maybe_put_manifest_work_packet_digest(manifest, %Plan{version: 2} = plan),
    do: Map.put(manifest, "work_packet_digest", plan.work_packet_digest)

  defp maybe_put_manifest_work_packet_digest(manifest, _plan),
    do: Map.delete(manifest, "work_packet_digest")

  defp generated_action_names(%Graph{} = graph) do
    graph.nodes
    |> Map.values()
    |> Enum.flat_map(fn node ->
      case Registry.node_type(node) do
        "exec" ->
          if Map.get(node.attrs, "target") == "action" do
            [Map.fetch!(node.attrs, "action")]
          else
            []
          end

        "compute" ->
          if Map.get(node.attrs, "use_tools") in [true, "true"] do
            node.attrs
            |> Map.get("tools", "")
            |> String.split(",", trim: true)
            |> Enum.map(&String.trim/1)
          else
            []
          end

        _other ->
          []
      end
    end)
    |> Enum.uniq()
    |> Enum.sort()
  end

  defp generated_handler_types(%Graph{} = graph) do
    graph.nodes
    |> Map.values()
    |> Enum.map(&Registry.node_type/1)
    |> Enum.uniq()
    |> Enum.sort()
  end

  defp fingerprint(term, _label) do
    case canonical_json(term) do
      {:ok, encoded} -> {:ok, sha256(encoded)}
      {:error, reason} -> {:error, {:canonical_json_failed, reason}}
    end
  end

  defp canonical_json(term) do
    term
    |> canonicalize()
    |> Jason.encode()
  rescue
    error -> {:error, Exception.message(error)}
  end

  defp canonicalize(map) when is_map(map) and not is_struct(map) do
    map
    |> Enum.sort_by(fn {key, _value} -> key end)
    |> Enum.map(fn {key, value} -> {key, canonicalize(value)} end)
    |> Jason.OrderedObject.new()
  end

  defp canonicalize(list) when is_list(list), do: Enum.map(list, &canonicalize/1)
  defp canonicalize(value), do: value

  defp sha256(value) do
    value
    |> then(&:crypto.hash(:sha256, &1))
    |> Base.encode16(case: :lower)
  end

  defp json_clean?(value)
       when is_binary(value) or is_integer(value) or is_float(value) or is_boolean(value) or
              is_nil(value),
       do: true

  defp json_clean?(value) when is_list(value), do: Enum.all?(value, &json_clean?/1)

  defp json_clean?(value) when is_map(value) and not is_struct(value) do
    Enum.all?(value, fn {key, item} -> is_binary(key) and json_clean?(item) end)
  end

  defp json_clean?(_value), do: false
end
