defmodule Arbor.RepoGuards.ActionRuntimeProductSurfaceTest do
  use ExUnit.Case, async: true

  @moduletag :fast
  @moves [
    admit_security_regression_operator_attestation:
      {Arbor.Actions.Host.Validation, :admit_security_regression_operator_attestation, [2, 3]},
    apply_coding_reconciliation_decision:
      {Arbor.Actions.Host.Reconciliation, :apply_coding_reconciliation_decision, [2]},
    audit_coding_branches: {Arbor.Actions.Host.Branches, :audit_coding_branches, [1, 2, 3]},
    coding_active_workspace_for_lineage:
      {Arbor.Actions.Host.Workspaces, :coding_active_workspace_for_lineage, [2]},
    coding_cross_app_admit_identities:
      {Arbor.Actions.Host.CrossApp, :coding_cross_app_admit_identities, [1]},
    coding_cross_app_compact_batch_plan:
      {Arbor.Actions.Host.CrossApp, :coding_cross_app_compact_batch_plan, [1]},
    coding_cross_app_configuration_digest:
      {Arbor.Actions.Host.CrossApp, :coding_cross_app_configuration_digest, [1]},
    coding_cross_app_digest: {Arbor.Actions.Host.CrossApp, :coding_cross_app_digest, [1]},
    coding_cross_app_identity_lineage_key:
      {Arbor.Actions.Host.CrossApp, :coding_cross_app_identity_lineage_key, [1]},
    coding_cross_app_passed_batch_receipt:
      {Arbor.Actions.Host.CrossApp, :coding_cross_app_passed_batch_receipt, [1]},
    coding_cross_app_progress_admit:
      {Arbor.Actions.Host.CrossApp, :coding_cross_app_progress_admit, [2]},
    coding_cross_app_progress_advance:
      {Arbor.Actions.Host.CrossApp, :coding_cross_app_progress_advance, [3]},
    coding_cross_app_progress_limits:
      {Arbor.Actions.Host.CrossApp, :coding_cross_app_progress_limits, [0]},
    coding_cross_app_progress_new:
      {Arbor.Actions.Host.CrossApp, :coding_cross_app_progress_new, [1]},
    coding_cross_app_progress_schema_version:
      {Arbor.Actions.Host.CrossApp, :coding_cross_app_progress_schema_version, [0]},
    coding_cross_app_progress_show:
      {Arbor.Actions.Host.CrossApp, :coding_cross_app_progress_show, [1]},
    coding_cross_app_static_receipt_admit:
      {Arbor.Actions.Host.CrossApp, :coding_cross_app_static_receipt_admit, [1]},
    coding_cross_app_static_receipt_digest:
      {Arbor.Actions.Host.CrossApp, :coding_cross_app_static_receipt_digest, [1]},
    coding_cross_app_static_receipt_limits:
      {Arbor.Actions.Host.CrossApp, :coding_cross_app_static_receipt_limits, [0]},
    coding_cross_app_static_receipt_new:
      {Arbor.Actions.Host.CrossApp, :coding_cross_app_static_receipt_new, [2]},
    coding_cross_app_static_receipt_schema_version:
      {Arbor.Actions.Host.CrossApp, :coding_cross_app_static_receipt_schema_version, [0]},
    coding_dependency_baseline_admission:
      {Arbor.Actions.Host.Validation, :coding_dependency_baseline_admission, [2]},
    coding_dependency_baseline_digest:
      {Arbor.Actions.Host.Validation, :coding_dependency_baseline_digest, [0]},
    coding_design_checkpoint_max_task_bytes:
      {Arbor.Actions.Host.Review, :coding_design_checkpoint_max_task_bytes, [0]},
    coding_design_checkpoint_max_timeout_ms:
      {Arbor.Actions.Host.Review, :coding_design_checkpoint_max_timeout_ms, [0]},
    coding_design_max_bytes: {Arbor.Actions.Host.Review, :coding_design_max_bytes, [0]},
    coding_mix_wrapper_digest: {Arbor.Actions.Host.Validation, :coding_mix_wrapper_digest, [0]},
    coding_resource_inventory:
      {Arbor.Actions.Host.Validation, :coding_resource_inventory, [0, 1]},
    coding_toolchain_identity: {Arbor.Actions.Host.Validation, :coding_toolchain_identity, [0]},
    coding_validation_runtime_admission:
      {Arbor.Actions.Host.Validation, :coding_validation_runtime_admission, [0]},
    coding_workspace_lifecycle_status:
      {Arbor.Actions.Host.Workspaces, :coding_workspace_lifecycle_status, [0, 1]},
    coding_worktree_path: {Arbor.Actions.Host.Workspaces, :coding_worktree_path, [2]},
    contract_change_maximum_stage_timeout_ms:
      {Arbor.Actions.Host.Validation, :contract_change_maximum_stage_timeout_ms, [0]},
    contract_change_maximum_timeout_ms:
      {Arbor.Actions.Host.Validation, :contract_change_maximum_timeout_ms, [0]},
    cross_app_max_original_batches_per_window:
      {Arbor.Actions.Host.CrossApp, :original_batch_pin, [0]},
    cross_app_maximum_original_batches_per_window:
      {Arbor.Actions.Host.CrossApp, :original_batch_ceiling, [0]},
    cross_app_maximum_stage_timeout_ms:
      {Arbor.Actions.Host.CrossApp, :cross_app_maximum_stage_timeout_ms, [0]},
    cross_app_maximum_test_stage_timeout_ms:
      {Arbor.Actions.Host.CrossApp, :cross_app_maximum_test_stage_timeout_ms, [0]},
    decode_coding_branch_manifest:
      {Arbor.Actions.Host.Branches, :decode_coding_branch_manifest, [1]},
    encode_coding_branch_manifest:
      {Arbor.Actions.Host.Branches, :encode_coding_branch_manifest, [1]},
    prepare_routine_request: {Arbor.Actions.Scheduler, :prepare_request, [3]},
    prove_coding_branch_adoption:
      {Arbor.Actions.Host.Branches, :prove_coding_branch_adoption, [2]},
    reactivate_retained_coding_workspace:
      {Arbor.Actions.Host.Workspaces, :reactivate_retained_coding_workspace, [3]},
    reviewed_pipeline: {Arbor.Actions.Host.Review, :reviewed_pipeline, [1]},
    security_regression_maximum_stage_timeout_ms:
      {Arbor.Actions.Host.Validation, :security_regression_maximum_stage_timeout_ms, [0]},
    security_regression_maximum_timeout_ms:
      {Arbor.Actions.Host.Validation, :security_regression_maximum_timeout_ms, [0]},
    settle_coding_branch_adoption:
      {Arbor.Actions.Host.Branches, :settle_coding_branch_adoption, [2, 3]},
    settle_coding_branches: {Arbor.Actions.Host.Branches, :settle_coding_branches, [2, 3]},
    settle_coding_workspaces: {Arbor.Actions.Host.Workspaces, :settle_coding_workspaces, [2, 3]}
  ]

  test "product operations have explicit host owners and no root forwarding aliases" do
    assert Code.ensure_loaded?(Arbor.Actions)

    for {old_name, {target, name, arities}} <- @moves do
      assert Code.ensure_loaded?(target), inspect(target)
      assert Application.get_application(target) == :arbor_actions

      for arity <- arities do
        assert function_exported?(target, name, arity), inspect({target, name, arity})
        refute function_exported?(Arbor.Actions, old_name, arity), inspect({old_name, arity})
      end
    end
  end

  test "the host facades expose only their named product operations" do
    expected =
      for {_old_name, {target, name, arities}} <- @moves,
          target != Arbor.Actions.Scheduler,
          arity <- arities,
          reduce: %{} do
        modules ->
          Map.update(modules, target, MapSet.new([{name, arity}]), &MapSet.put(&1, {name, arity}))
      end

    for {target, exports} <- expected do
      assert Code.ensure_loaded?(target), inspect(target)

      actual =
        target.module_info(:exports)
        |> Keyword.drop([:__info__, :module_info])
        |> MapSet.new()

      assert actual == exports
      assert actual |> Enum.map(&elem(&1, 0)) |> Enum.uniq() |> length() <= 24
    end
  end

  test "no composed runtime import reaches a retired root product operation" do
    paths = Path.wildcard(Path.join(Mix.Project.build_path(), "lib/*/ebin/Elixir.*.beam"))
    assert length(paths) > 500

    retired =
      for {name, {_target, _new_name, arities}} <- @moves,
          arity <- arities,
          into: MapSet.new(),
          do: {name, arity}

    leaks =
      for path <- paths,
          {:ok, {caller, [imports: imports]}} =
            :beam_lib.chunks(String.to_charlist(path), [:imports]),
          {Arbor.Actions, name, arity} <- imports,
          MapSet.member?(retired, {name, arity}),
          do: {caller, name, arity}

    assert leaks == []
  end
end
