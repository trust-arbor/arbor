defmodule Arbor.Actions.Coding.CrossApp.CoreTest do
  use ExUnit.Case, async: true

  alias Arbor.Actions.Coding.CrossApp.Core
  alias Arbor.Actions.Coding.CrossApp.EvidenceCore
  alias Arbor.Actions.Mix, as: MixAction

  @moduletag :fast

  test "accepts only bounded workspace_id and validation timeout controls" do
    assert {:ok, input} =
             Core.new(%{
               workspace_id: "ws_opaque",
               timeout: 10_000,
               stage_timeout: 15_000,
               test_stage_timeout: 20_000
             })

    assert input.workspace_id == "ws_opaque"
    assert input.timeout == 10_000
    assert input.stage_timeout == 15_000
    assert input.test_stage_timeout == 20_000

    assert {:ok, %{timeout: 300_000, stage_timeout: nil, test_stage_timeout: 300_000}} =
             Core.new(%{workspace_id: "ws_opaque"})

    assert {:ok, intensive_ceiling} = Arbor.Shell.spawn_capable_max_timeout_ms(:intensive)
    assert intensive_ceiling == 1_200_000
    standard_ceiling = Arbor.Shell.spawn_capable_max_timeout_ms()
    assert standard_ceiling == 600_000
    test_stage_ceiling = Core.maximum_test_stage_timeout()
    whole_stage_ceiling = Core.maximum_stage_timeout()
    assert test_stage_ceiling == 4_200_000

    assert test_stage_ceiling ==
             Arbor.Actions.Host.CrossApp.cross_app_maximum_test_stage_timeout_ms()

    assert whole_stage_ceiling == Arbor.Actions.Host.CrossApp.cross_app_maximum_stage_timeout_ms()

    # Per-op derives from intensive Shell; aggregate stage is a separate Actions max.
    assert Core.maximum_timeout() == intensive_ceiling
    assert Core.maximum_test_stage_timeout() == test_stage_ceiling
    assert Core.maximum_test_stage_timeout() > Core.maximum_timeout()
    assert Core.maximum_stage_timeout() > Core.maximum_test_stage_timeout()
    assert Core.maximum_timeout() > standard_ceiling

    assert {:ok, %{timeout: ^intensive_ceiling}} =
             Core.new(%{
               workspace_id: "ws_opaque",
               timeout: Integer.to_string(intensive_ceiling)
             })

    assert {:ok, %{test_stage_timeout: 4_200_000}} =
             Core.new(%{workspace_id: "ws_opaque", test_stage_timeout: "4200000"})

    # Values above the standard ceiling are valid for cross_app (intensive).
    assert {:ok, %{timeout: 900_000}} =
             Core.new(%{workspace_id: "ws_opaque", timeout: 900_000})

    # Aggregate stage may exceed the intensive per-process ceiling.
    assert {:ok, %{test_stage_timeout: 1_800_000}} =
             Core.new(%{workspace_id: "ws_opaque", test_stage_timeout: 1_800_000})

    for invalid <- [
          Integer.to_string(intensive_ceiling + 1),
          "999",
          "01200000",
          "1200000ms",
          " 1200000"
        ] do
      assert {:error, :invalid_timeout} =
               Core.new(%{workspace_id: "ws_opaque", timeout: invalid})
    end

    assert {:error, :invalid_test_stage_timeout} =
             Core.new(%{workspace_id: "ws_opaque", test_stage_timeout: 4_200_001})

    assert {:error, :invalid_test_stage_timeout} =
             Core.new(%{workspace_id: "ws_opaque", test_stage_timeout: "999"})

    assert {:ok, %{stage_timeout: 4_200_000}} =
             Core.new(%{workspace_id: "ws_opaque", stage_timeout: "4200000"})

    assert {:ok, %{stage_timeout: ^whole_stage_ceiling}} =
             Core.new(%{
               workspace_id: "ws_opaque",
               stage_timeout: Integer.to_string(whole_stage_ceiling)
             })

    for invalid <- [999, whole_stage_ceiling + 1, "04200000", "4200000ms"] do
      assert {:error, :invalid_stage_timeout} =
               Core.new(%{workspace_id: "ws_opaque", stage_timeout: invalid})
    end

    assert {:error, :unsupported_parameter} =
             Core.new(%{workspace_id: "ws_opaque", path: "/tmp/repo"})

    assert {:error, :unsupported_parameter} =
             Core.new(%{workspace_id: "ws_opaque", base_commit: "abc"})

    assert {:error, :unsupported_parameter} =
             Core.new(%{workspace_id: "ws_opaque", test_paths: ["apps/a/test"]})

    assert {:error, :invalid_workspace_id} = Core.new(%{})

    assert {:ok, %{max_original_batches_per_window: nil}} =
             Core.new(%{workspace_id: "ws_opaque"})

    assert Core.max_original_batches_per_window() == 20

    assert Core.max_original_batches_per_window() ==
             Arbor.Actions.Host.CrossApp.cross_app_max_original_batches_per_window()

    assert Core.minimum_original_batches_per_window() == 1
    ceiling = Core.maximum_original_batches_per_window()

    assert ceiling == Arbor.Actions.Host.CrossApp.cross_app_max_original_batches_per_window()

    assert {:ok, %{max_original_batches_per_window: 20}} =
             Core.new(%{workspace_id: "ws_opaque", max_original_batches_per_window: 20})

    assert {:ok, %{max_original_batches_per_window: 20}} =
             Core.new(%{workspace_id: "ws_opaque", max_original_batches_per_window: "20"})

    assert {:ok, %{max_original_batches_per_window: 1}} =
             Core.new(%{workspace_id: "ws_opaque", max_original_batches_per_window: 1})

    assert {:ok, %{max_original_batches_per_window: ^ceiling}} =
             Core.new(%{
               workspace_id: "ws_opaque",
               max_original_batches_per_window: ceiling
             })

    for invalid <- [0, -1, ceiling + 1, 1.5, "020", "20ms", "", " 20", [20], %{n: 20}] do
      assert {:error, :invalid_max_original_batches_per_window} =
               Core.new(%{workspace_id: "ws_opaque", max_original_batches_per_window: invalid})
    end

    assert {:error, :invalid_cross_app_input} =
             Core.new(%{
               "max_original_batches_per_window" => 20,
               workspace_id: "ws_opaque",
               max_original_batches_per_window: 20
             })

    assert {:error, :unsupported_parameter} =
             Core.new(%{workspace_id: "ws_opaque", max_batches: 20})

    assert {:error, :unsupported_parameter} =
             Core.new(%{workspace_id: "ws_opaque", original_batches_per_window: 20})
  end

  test "configuration digest uses normalized budgets and compact helpers bind full batches" do
    params = %{
      workspace_id: "ws_digest",
      timeout: "10000",
      stage_timeout: "15000",
      test_stage_timeout: "20000"
    }

    assert {:ok, digest} = Core.configuration_digest(params)

    assert {:ok, ^digest} =
             Core.configuration_digest(%{
               workspace_id: "different-workspace",
               timeout: 10_000,
               stage_timeout: 15_000,
               test_stage_timeout: 20_000
             })

    subject = %{
      "domain" => "arbor.actions.coding.cross_app.continuation.configuration",
      "schema_version" => 1,
      "timeout" => 10_000,
      "stage_timeout" => 15_000,
      "test_stage_timeout" => 20_000
    }

    assert {:ok, ^digest} = EvidenceCore.digest(subject)

    for {key, value} <- [
          {"timeout", 10_001},
          {"stage_timeout", 15_001},
          {"test_stage_timeout", 20_001},
          {"schema_version", 2},
          {"domain", "arbor.actions.coding.cross_app.configuration"}
        ] do
      assert {:ok, changed} = EvidenceCore.digest(Map.put(subject, key, value))
      refute changed == digest
    end

    present_params = Map.put(params, :max_original_batches_per_window, 20)
    assert {:ok, present_digest} = Core.configuration_digest(present_params)
    refute present_digest == digest

    present_subject = Map.put(subject, "max_original_batches_per_window", 20)
    assert {:ok, ^present_digest} = EvidenceCore.digest(present_subject)

    assert {:ok, nineteen} =
             Core.configuration_digest(Map.put(params, :max_original_batches_per_window, 19))

    refute nineteen == present_digest
    refute nineteen == digest

    files =
      for i <- 1..(Core.max_test_batch_files() + 1) do
        "apps/alpha/test/f#{String.pad_leading(Integer.to_string(i), 3, "0")}_test.exs"
      end

    assert {:ok, batches} = Core.partition_test_batches(files)
    assert {:ok, compact} = Core.compact_batch_plan(batches)
    refute Jason.encode!(compact) =~ "\"paths\""
    assert Enum.map(compact, & &1["index"]) == [1, 2]

    assert {:ok, receipt} = Core.passed_batch_receipt(hd(batches))
    assert receipt == Map.put(hd(compact), "outcome", "passed")
    refute Map.has_key?(receipt, "paths")

    assert {:error, :invalid_test_batch_plan} =
             Core.compact_batch_plan(Enum.reverse(batches))
  end

  test "work-unit window validates the full suffix then executes only the admitted prefix" do
    assert {:ok, twenty_one} = Core.partition_test_batches(singleton_app_files(21))
    assert length(twenty_one) == 21

    assert {:error, :invalid_test_batch_plan} =
             Core.partition_original_window(Enum.reverse(twenty_one), 20)

    assert {:error, :invalid_max_original_batches_per_window} =
             Core.partition_original_window(twenty_one, 0)

    assert {:ok, %{admitted: ^twenty_one, deferred: []}} =
             Core.partition_original_window(twenty_one, nil)

    assert {:ok, %{admitted: admitted, deferred: deferred}} =
             Core.partition_original_window(twenty_one, 20)

    assert admitted == Enum.take(twenty_one, 20)
    assert deferred == [List.last(twenty_one)]
    assert hd(admitted).index == 1
    assert hd(deferred).index == 21
    assert hd(deferred).total == 21

    assert {:ok, five} = Core.partition_test_batches(singleton_app_files(5))

    assert {:ok, %{admitted: ^five, deferred: []}} =
             Core.partition_original_window(five, 20)

    assert {:ok, exact} = Core.new_test_execution(twenty_one, 10_000, 0, 20)
    assert exact.max_original_batches_per_window == 20
    assert exact.original_batches == admitted
    assert exact.deferred_originals == deferred
    refute Enum.any?(exact.work_queue, &(&1.original_index == 21))

    exact = pass_admitted_originals(exact)
    assert {:capacity, completed, nil, unstarted} = Core.next_test_execution_step(exact, 20_000)
    assert completed == admitted
    assert unstarted == deferred

    assert {:ok, below} = Core.new_test_execution(five, 10_000, 0, 20)
    below = pass_admitted_originals(below)
    assert {:complete, passed_check} = Core.next_test_execution_step(below, 20_000)
    assert passed_check["passed"]

    assert {:ok, twenty} = Core.partition_test_batches(singleton_app_files(20))
    assert {:ok, final_window} = Core.new_test_execution(twenty, 10_000, 0, 20)
    assert final_window.deferred_originals == []
    final_window = pass_admitted_originals(final_window)
    assert {:complete, final_check} = Core.next_test_execution_step(final_window, 20_000)
    assert final_check["passed"]

    assert {:ok, fifty} = Core.partition_test_batches(singleton_app_files(50))
    assert {:ok, timed} = Core.new_test_execution(fifty, 10_000, 0, 20)
    timed = pass_admitted_originals(timed, 3)

    assert {:capacity, timed_completed, nil, timed_unstarted} =
             Core.next_test_execution_step(timed, 0)

    assert length(timed_completed) == 3
    assert Enum.map(timed_unstarted, & &1.index) == Enum.to_list(4..50)
    assert List.last(timed_unstarted) == List.last(fifty)

    paths =
      for i <- 1..(Core.max_test_batch_files() + 1) do
        "apps/alpha/test/f#{String.pad_leading(Integer.to_string(i), 2, "0")}_test.exs"
      end

    assert {:ok, [original, suffix]} = Core.partition_test_batches(paths)
    assert {:ok, refined_exec} = Core.new_test_execution([original, suffix], 10_000, 0, 1)
    assert refined_exec.deferred_originals == [suffix]
    assert {:run, root, 10_000} = Core.next_test_execution_step(refined_exec, 20_000)

    assert {:continue, refined} =
             Core.record_test_execution_attempt(
               refined_exec,
               root,
               test_feedback(nil, "root timeout"),
               true,
               10_000,
               10_000
             )

    assert {:run, left, 10_000} = Core.next_test_execution_step(refined, 10_000)

    assert {:continue, after_left} =
             Core.record_test_execution_attempt(
               refined,
               left,
               test_feedback(0, "left pass"),
               false,
               10_000,
               9_000
             )

    assert {:run, right, 9_000} = Core.next_test_execution_step(after_left, 9_000)

    assert {:continue, after_right} =
             Core.record_test_execution_attempt(
               after_left,
               right,
               test_feedback(0, "right pass"),
               false,
               9_000,
               8_000
             )

    assert after_right.completed_originals == [original]

    assert {:capacity, [^original], nil, [^suffix]} =
             Core.next_test_execution_step(after_right, 8_000)

    assert {:ok, frontier} = Core.compact_refinement_frontier(after_left)
    assert {:ok, resumed} = Core.new_test_execution([original, suffix], 10_000, 0, 1)
    assert {:ok, resumed} = Core.resume_test_execution(resumed, frontier)
    assert resumed.deferred_originals == [suffix]
    assert {:run, resume_right, 8_000} = Core.next_test_execution_step(resumed, 8_000)

    assert {:continue, resumed_done} =
             Core.record_test_execution_attempt(
               resumed,
               resume_right,
               test_feedback(0, "right pass"),
               false,
               8_000,
               7_000
             )

    assert {:capacity, [^original], nil, [^suffix]} =
             Core.next_test_execution_step(resumed_done, 7_000)

    assert {:ok, unlimited} = Core.new_test_execution(twenty_one, 10_000)
    assert unlimited.deferred_originals == []
    assert is_nil(unlimited.max_original_batches_per_window)
    unlimited = pass_admitted_originals(unlimited)
    assert {:complete, unlimited_check} = Core.next_test_execution_step(unlimited, 20_000)
    assert unlimited_check["passed"]
  end

  test "selects directly changed apps plus every downstream in-umbrella dependent" do
    assert {:ok, graph} =
             Core.build_graph([
               %{dir: "alpha", app: "alpha", deps: []},
               %{dir: "beta", app: "beta", deps: ["alpha"]},
               %{dir: "gamma", app: "gamma", deps: ["beta"]},
               %{dir: "delta", app: "delta", deps: []}
             ])

    assert {:ok, selection} =
             Core.select(["apps/alpha/lib/alpha.ex", "docs/readme.md"], graph)

    assert selection.changed_apps == ["alpha"]
    assert selection.affected_apps == ["alpha", "beta", "gamma"]
    assert selection.test_paths == ["apps/alpha/test", "apps/beta/test", "apps/gamma/test"]
    refute selection.root_wide
    assert "docs/readme.md" in selection.changed_files
  end

  test "root build-impact files select all apps; unrelated docs do not widen app-scoped change" do
    assert {:ok, graph} =
             Core.build_graph([
               %{dir: "alpha", app: "alpha", deps: []},
               %{dir: "beta", app: "beta", deps: ["alpha"]},
               %{dir: "delta", app: "delta", deps: []}
             ])

    assert {:ok, root_selection} = Core.select(["mix.lock", "docs/guide.md"], graph)
    assert root_selection.root_wide
    assert root_selection.changed_apps == []
    assert root_selection.affected_apps == ["alpha", "beta", "delta"]

    assert {:ok, docs_only} = Core.select(["README.md", "docs/guide.md"], graph)
    refute docs_only.root_wide
    assert docs_only.changed_apps == []
    assert docs_only.affected_apps == []
    assert docs_only.test_paths == []

    assert {:ok, scoped} =
             Core.select(["apps/beta/lib/beta.ex", "docs/guide.md"], graph)

    assert scoped.changed_apps == ["beta"]
    # docs do not add other apps
    assert scoped.affected_apps == ["beta"]
  end

  test "shared Kernel package changes select all consumer suites without admitting lookalikes" do
    assert {:ok, graph} =
             Core.build_graph([
               %{dir: "alpha", app: "alpha", deps: []},
               %{dir: "beta", app: "beta", deps: ["alpha"]},
               %{dir: "delta", app: "delta", deps: []}
             ])

    path = "packages/arbor_kernel/lib/arbor/contracts/security/signing_authority.ex"

    for selector <- [
          fn -> Core.select([path], graph) end,
          fn -> Core.select_revisions([path], graph, graph) end
        ] do
      assert {:ok, selection} = selector.()
      assert selection.root_wide
      assert selection.changed_apps == []
      assert selection.affected_apps == ["alpha", "beta", "delta"]
      assert selection.test_paths == ["apps/alpha/test", "apps/beta/test", "apps/delta/test"]
    end

    for lookalike <- [
          "packages/arbor_kernel_extra/lib/arbor/contracts/security/signing_authority.ex",
          "packages/other_package/lib/arbor/contracts/security/signing_authority.ex"
        ] do
      assert {:ok, selection} = Core.select([lookalike], graph)
      refute selection.root_wide
      assert selection.affected_apps == []
      assert selection.test_paths == []
    end
  end

  test "fails closed for malformed or ambiguous dependency metadata" do
    assert {:error, :app_dir_name_mismatch} =
             Core.build_graph([%{dir: "alpha", app: "other", deps: []}])

    assert {:error, :duplicate_app_dir} =
             Core.build_graph([
               %{dir: "alpha", app: "alpha", deps: []},
               %{dir: "alpha", app: "alpha", deps: []}
             ])

    assert {:error, {:unknown_in_umbrella_dep, _}} =
             Core.build_graph([
               %{dir: "alpha", app: "alpha", deps: ["missing"]}
             ])

    assert {:ok, graph} =
             Core.build_graph([%{dir: "alpha", app: "alpha", deps: []}])

    assert {:error, {:changed_unknown_app, "ghost"}} =
             Core.select(["apps/ghost/lib/x.ex"], graph)
  end

  test "diff_blob_manifests reports adds, deletes, and mode/oid edits only" do
    base = [
      %{path: "apps/alpha/lib/a.ex", mode: "100644", oid: String.duplicate("a", 40)},
      %{path: "apps/beta/lib/b.ex", mode: "100644", oid: String.duplicate("b", 40)},
      %{path: "mix.lock", mode: "100644", oid: String.duplicate("c", 40)}
    ]

    candidate = [
      %{path: "apps/alpha/lib/a.ex", mode: "100644", oid: String.duplicate("d", 40)},
      %{path: "apps/gamma/lib/g.ex", mode: "100644", oid: String.duplicate("e", 40)},
      %{path: "mix.lock", mode: "100644", oid: String.duplicate("c", 40)}
    ]

    assert {:ok, changed} = Core.diff_blob_manifests(base, candidate)

    assert changed == [
             "apps/alpha/lib/a.ex",
             "apps/beta/lib/b.ex",
             "apps/gamma/lib/g.ex"
           ]

    assert {:ok, []} = Core.diff_blob_manifests(base, base)

    assert {:error, :invalid_blob_manifest_oid} =
             Core.diff_blob_manifests(
               [%{path: "x", mode: "100644", oid: "short"}],
               []
             )
  end

  test "select_revisions: deletion/merge classifies via union and forces full candidate" do
    assert {:ok, base} =
             Core.build_graph([
               %{dir: "alpha", app: "alpha", deps: []},
               %{dir: "beta", app: "beta", deps: ["alpha"]}
             ])

    assert {:ok, candidate} =
             Core.build_graph([
               %{dir: "alpha", app: "alpha", deps: []}
             ])

    assert {:ok, selection} =
             Core.select_revisions(["apps/beta/lib/x.ex", "apps/alpha/lib/a.ex"], base, candidate)

    assert selection.topology_change.changed?
    assert selection.topology_change.removed_apps == ["beta"]
    assert selection.topology_change.added_apps == []
    assert selection.changed_apps == ["alpha"]
    assert selection.affected_apps == ["alpha"]
    assert selection.test_paths == ["apps/alpha/test"]
    refute "apps/beta/test" in selection.test_paths
  end

  test "select_revisions: app addition forces full candidate including new app" do
    assert {:ok, base} = Core.build_graph([%{dir: "alpha", app: "alpha", deps: []}])

    assert {:ok, candidate} =
             Core.build_graph([
               %{dir: "alpha", app: "alpha", deps: []},
               %{dir: "omega", app: "omega", deps: []}
             ])

    assert {:ok, selection} =
             Core.select_revisions(["apps/omega/lib/o.ex"], base, candidate)

    assert selection.topology_change.changed?
    assert selection.topology_change.added_apps == ["omega"]
    assert selection.affected_apps == ["alpha", "omega"]
    assert selection.test_paths == ["apps/alpha/test", "apps/omega/test"]
  end

  test "select_revisions: dependency-edge change forces full candidate" do
    assert {:ok, base} =
             Core.build_graph([
               %{dir: "alpha", app: "alpha", deps: []},
               %{dir: "gamma", app: "gamma", deps: []},
               %{dir: "delta", app: "delta", deps: []}
             ])

    assert {:ok, candidate} =
             Core.build_graph([
               %{dir: "alpha", app: "alpha", deps: []},
               %{dir: "gamma", app: "gamma", deps: ["alpha"]},
               %{dir: "delta", app: "delta", deps: []}
             ])

    assert {:ok, selection} =
             Core.select_revisions(["apps/gamma/mix.exs"], base, candidate)

    assert selection.topology_change.changed?
    assert selection.topology_change.edge_changed_apps == ["gamma"]
    assert selection.affected_apps == ["alpha", "delta", "gamma"]
    assert length(selection.test_paths) == 3
  end

  test "select_revisions: path unknown to both revisions fails closed" do
    assert {:ok, base} = Core.build_graph([%{dir: "alpha", app: "alpha", deps: []}])
    assert {:ok, candidate} = Core.build_graph([%{dir: "alpha", app: "alpha", deps: []}])

    assert {:error, {:changed_unknown_app, "ghost"}} =
             Core.select_revisions(["apps/ghost/lib/x.ex"], base, candidate)
  end

  test "select_revisions: unchanged topology preserves focused downstream closure" do
    assert {:ok, graph} =
             Core.build_graph([
               %{dir: "alpha", app: "alpha", deps: []},
               %{dir: "beta", app: "beta", deps: ["alpha"]},
               %{dir: "gamma", app: "gamma", deps: ["beta"]},
               %{dir: "delta", app: "delta", deps: []}
             ])

    assert {:ok, selection} =
             Core.select_revisions(["apps/alpha/lib/alpha.ex"], graph, graph)

    refute selection.topology_change.changed?
    assert selection.topology_change.added_apps == []
    assert selection.topology_change.removed_apps == []
    assert selection.topology_change.edge_changed_apps == []
    assert selection.changed_apps == ["alpha"]
    assert selection.affected_apps == ["alpha", "beta", "gamma"]
    assert selection.test_paths == ["apps/alpha/test", "apps/beta/test", "apps/gamma/test"]
    refute "delta" in selection.affected_apps
  end

  test "show emits bounded topology_change evidence without sources" do
    selection = %{
      changed_files: ["apps/beta/lib/x.ex"],
      changed_apps: ["alpha"],
      affected_apps: ["alpha"],
      test_paths: ["apps/alpha/test"],
      root_wide: false,
      topology_change: %{
        changed?: true,
        added_apps: [],
        removed_apps: ["beta"],
        edge_changed_apps: []
      }
    }

    pass =
      Core.completed_check(%{
        "exit_code" => 0,
        "passed" => true,
        "stdout_excerpt" => "ok",
        "stderr_excerpt" => "",
        "stdout_truncated" => false,
        "stderr_truncated" => false,
        "stdout_sha256" => String.duplicate("1", 64),
        "stderr_sha256" => String.duplicate("2", 64)
      })

    evidence =
      Core.show(%{
        selection: selection,
        checks: %{compile: pass, xref: pass, test_compile: pass, test: pass},
        base_commit: "abc123"
      })

    assert evidence.topology_change["changed"] == true
    assert evidence.topology_change["removed_apps"] == ["beta"]
    assert evidence.topology_change["added_apps"] == []
    assert evidence.topology_change["edge_changed_apps"] == []
    refute Map.has_key?(evidence, :app_mix_exs)
    assert {:ok, _} = Jason.encode(evidence)
  end

  test "show assembles domain failure evidence without claiming zero cycles" do
    selection = %{
      changed_files: ["apps/alpha/lib/a.ex"],
      changed_apps: ["alpha"],
      affected_apps: ["alpha", "beta"],
      test_paths: ["apps/alpha/test", "apps/beta/test"],
      root_wide: false
    }

    compile_fail =
      Core.completed_check(%{
        "exit_code" => 1,
        "passed" => false,
        "stdout_excerpt" => "error",
        "stderr_excerpt" => "",
        "stdout_truncated" => false,
        "stderr_truncated" => false,
        "stdout_sha256" => String.duplicate("a", 64),
        "stderr_sha256" => String.duplicate("b", 64)
      })

    evidence =
      Core.show(%{
        selection: selection,
        checks: %{
          compile: compile_fail,
          xref: Core.skipped_check("compile_failed"),
          test_compile: Core.skipped_check("compile_failed"),
          test: Core.skipped_check("compile_failed")
        },
        base_commit: "abc123"
      })

    refute evidence.passed
    assert evidence.reason == "compile_failed"
    assert evidence.xref["status"] == "skipped"
    assert evidence.test_compile["status"] == "skipped"
    assert evidence.test["status"] == "skipped"
    assert evidence.affected_apps == ["alpha", "beta"]
    assert {:ok, _} = Jason.encode(evidence)
  end

  test "show requires test_compile and surfaces test_compile_failed as default reason" do
    selection = %{
      changed_files: ["apps/alpha/lib/a.ex"],
      changed_apps: ["alpha"],
      affected_apps: ["alpha"],
      test_paths: ["apps/alpha/test"],
      root_wide: false
    }

    pass_check =
      Core.completed_check(%{
        "exit_code" => 0,
        "passed" => true,
        "stdout_excerpt" => "ok",
        "stderr_excerpt" => "",
        "stdout_truncated" => false,
        "stderr_truncated" => false,
        "stdout_sha256" => String.duplicate("1", 64),
        "stderr_sha256" => String.duplicate("2", 64)
      })

    test_compile_fail =
      Core.completed_check(
        %{
          "exit_code" => 1,
          "passed" => false,
          "stdout_excerpt" => "test env compile error",
          "stderr_excerpt" => "",
          "stdout_truncated" => false,
          "stderr_truncated" => false,
          "stdout_sha256" => String.duplicate("3", 64),
          "stderr_sha256" => String.duplicate("4", 64)
        },
        reason: "test_compile_failed"
      )

    failed =
      Core.show(%{
        selection: selection,
        checks: %{
          compile: pass_check,
          xref: pass_check,
          test_compile: test_compile_fail,
          test: Core.skipped_check("test_compile_failed")
        },
        base_commit: "abc123"
      })

    refute failed.passed
    assert failed.reason == "test_compile_failed"
    assert failed.test_compile["passed"] == false
    assert failed.test["status"] == "skipped"
    assert failed.test["reason"] == "test_compile_failed"

    # Missing test_compile is not a pass — overall requires the stage.
    missing_stage =
      Core.show(%{
        selection: selection,
        checks: %{
          compile: pass_check,
          xref: pass_check,
          test: pass_check
        },
        base_commit: "abc123"
      })

    refute missing_stage.passed
    assert missing_stage.reason == "test_compile_failed"
    refute missing_stage.test_compile["passed"]

    all_pass =
      Core.show(%{
        selection: selection,
        checks: %{
          compile: pass_check,
          xref: pass_check,
          test_compile: pass_check,
          test: pass_check
        },
        base_commit: "abc123"
      })

    assert all_pass.passed
    assert all_pass.reason == "cross_app_validated"
    assert all_pass.test_compile["passed"]
    assert {:ok, _} = Jason.encode(all_pass)
  end

  test "next_test_step caps each child by min(operation ceiling, remaining aggregate)" do
    assert :complete = Core.next_test_step(10_000, [], 600_000)

    # Two exact files from different apps pack into separate children
    # because the app test root boundary forces a batch reset.
    assert {:ok, [_alpha_batch, _beta_batch] = pair_batches} =
             Core.partition_test_batches([
               "apps/alpha/test/a_test.exs",
               "apps/beta/test/b_test.exs"
             ])

    assert length(pair_batches) == 2

    assert [pair_alpha, pair_beta] = pair_batches
    assert pair_alpha.paths == ["apps/alpha/test/a_test.exs"]
    assert pair_alpha.count == 1
    assert pair_beta.paths == ["apps/beta/test/b_test.exs"]
    assert pair_beta.count == 1

    # Remaining aggregate above operation ceiling still yields the operation cap.
    assert {:run, ^pair_alpha, 30_000, [^pair_beta]} =
             Core.next_test_step(900_000, pair_batches, 30_000)

    # Force two batches (full + final partial) so timeout/rest shapes can be asserted.
    many =
      for i <- 1..(Core.max_test_batch_files() + 1) do
        "apps/alpha/test/f#{String.pad_leading(Integer.to_string(i), 4, "0")}_test.exs"
      end

    assert {:ok, [first, second] = batches} = Core.partition_test_batches(many)
    assert length(batches) == 2
    assert first.count == Core.max_test_batch_files()
    assert second.count == 1

    assert {:run, ^first, 5_000, [^second]} =
             Core.next_test_step(5_000, batches, 600_000)

    assert {:timeout, ^second, []} =
             Core.next_test_step(0, [second], 600_000)

    assert {:timeout, ^first, [^second]} =
             Core.next_test_step(-3, [first, second], 10_000)
  end

  test "timed-out 20-file root refines deterministically before its untouched suffix" do
    paths =
      for i <- 1..(Core.max_test_batch_files() + 1) do
        "apps/alpha/test/f#{String.pad_leading(Integer.to_string(i), 2, "0")}_test.exs"
      end

    assert {:ok, [original, suffix] = batches} = Core.partition_test_batches(paths)
    assert original.count == 20
    assert suffix.count == 1
    assert {:ok, execution} = Core.new_test_execution(batches, 10_000)
    assert {:run, root, 10_000} = Core.next_test_execution_step(execution, 20_000)
    assert root.paths == original.paths

    assert {:continue, refined} =
             Core.record_test_execution_attempt(
               execution,
               root,
               test_feedback(nil, "root timeout"),
               true,
               10_000,
               10_000
             )

    assert {:run, left, 10_000} = Core.next_test_execution_step(refined, 10_000)
    split_at = div(original.count + 1, 2)
    assert left.paths == Enum.take(original.paths, split_at)
    assert left.count == 10

    assert {:continue, after_left} =
             Core.record_test_execution_attempt(
               refined,
               left,
               test_feedback(0, "left pass"),
               false,
               10_000,
               9_000
             )

    assert {:run, right, 9_000} = Core.next_test_execution_step(after_left, 9_000)
    assert right.paths == Enum.drop(original.paths, split_at)
    assert right.count == 10

    assert {:continue, next_original} =
             Core.record_test_execution_attempt(
               after_left,
               right,
               test_feedback(0, "right pass"),
               false,
               9_000,
               8_000
             )

    assert next_original.completed_originals == [original]

    assert {:run, suffix_attempt, 8_000} =
             Core.next_test_execution_step(next_original, 8_000)

    assert suffix_attempt.paths == suffix.paths

    assert {:continue, complete} =
             Core.record_test_execution_attempt(
               next_original,
               suffix_attempt,
               test_feedback(0, "suffix pass"),
               false,
               8_000,
               7_000
             )

    inconsistent_completed =
      put_in(
        complete,
        [:original_results, Access.at(0), :refinement, :refined_child_count],
        4
      )

    oversized_completed =
      put_in(
        complete,
        [:original_results, Access.at(0), :refinement, :refined_child_count],
        10
      )

    odd_completed =
      complete
      |> put_in(
        [:original_results, Access.at(0), :refinement, :attempt_count],
        4
      )
      |> put_in(
        [:original_results, Access.at(0), :refinement, :refined_child_count],
        3
      )
      |> Map.put(:total_attempt_count, 5)

    for malformed <- [inconsistent_completed, oversized_completed, odd_completed] do
      assert {:error, :invalid_refinement_state} =
               Core.next_test_execution_step(malformed, 7_000)
    end

    assert {:complete, check} = Core.next_test_execution_step(complete, 7_000)
    assert check["passed"]
    assert check["reason"] == nil
    assert String.contains?(check["stdout_excerpt"], "cross_app_refinement")
    assert String.contains?(check["stdout_excerpt"], "attempted_outputs_sha256=")
    assert byte_size(check["stdout_excerpt"]) <= Core.max_aggregate_excerpt()
    refute String.contains?(check["stdout_excerpt"], hd(paths))

    expected_attempt_digest =
      [
        [
          original.label,
          root.label,
          1,
          root.count,
          root.inventory_sha256,
          true,
          nil,
          test_feedback(nil, "root timeout")["stdout_sha256"],
          test_feedback(nil, "root timeout")["stderr_sha256"]
        ],
        [
          original.label,
          left.label,
          2,
          left.count,
          left.inventory_sha256,
          false,
          0,
          test_feedback(0, "left pass")["stdout_sha256"],
          test_feedback(0, "left pass")["stderr_sha256"]
        ],
        [
          original.label,
          right.label,
          3,
          right.count,
          right.inventory_sha256,
          false,
          0,
          test_feedback(0, "right pass")["stdout_sha256"],
          test_feedback(0, "right pass")["stderr_sha256"]
        ]
      ]
      |> Jason.encode!()
      |> then(&:crypto.hash(:sha256, "cross_app_refinement_attempts_v1\0" <> &1))
      |> Base.encode16(case: :lower)

    assert String.contains?(check["stdout_excerpt"], expected_attempt_digest)
    assert {:ok, _} = Jason.encode(check)
  end

  test "public API recursively times out a 20-file left branch through rootLLLLL" do
    paths =
      for i <- 1..20 do
        "apps/alpha/test/deep_#{String.pad_leading(Integer.to_string(i), 2, "0")}_test.exs"
      end

    [first_path | _] = paths
    assert {:ok, [original]} = Core.partition_test_batches(paths)
    assert original.count == 20
    operation_timeout = 10_000
    assert {:ok, execution} = Core.new_test_execution([original], operation_timeout)

    expected_timed_out_ancestors = [
      {"root", 20},
      {"rootL", 10},
      {"rootLL", 5},
      {"rootLLL", 3},
      {"rootLLLL", 2}
    ]

    {singleton_state, remaining} =
      Enum.reduce(
        expected_timed_out_ancestors,
        {execution, 20_000},
        fn {position, count}, {state, residual} ->
          assert {:run, attempt, ^operation_timeout} =
                   Core.next_test_execution_step(state, residual)

          assert attempt.position == position
          assert attempt.count == count

          next_residual = residual - 1_000

          assert {:continue, next_state} =
                   Core.record_test_execution_attempt(
                     state,
                     attempt,
                     test_feedback(nil, "#{position} timeout"),
                     true,
                     operation_timeout,
                     next_residual
                   )

          {next_state, next_residual}
        end
      )

    assert remaining == 15_000

    assert {:run, singleton, ^operation_timeout} =
             Core.next_test_execution_step(singleton_state, remaining)

    assert singleton.position == "rootLLLLL"
    assert singleton.count == 1
    assert singleton.paths == [first_path]

    assert {:terminal, timed_out} =
             Core.record_test_execution_attempt(
               singleton_state,
               singleton,
               test_feedback(nil, "rootLLLLL timeout"),
               true,
               operation_timeout,
               remaining - 1_000
             )

    assert timed_out["reason"] == "tests_timed_out"
    refute Map.has_key?(timed_out, "capacity_handoff")
  end

  test "refined failure is fail-fast and only singleton ordinary timeout is terminal timeout" do
    paths =
      for i <- 1..5 do
        "apps/alpha/test/f#{i}_test.exs"
      end

    assert {:ok, [original]} = Core.partition_test_batches(paths)
    assert {:ok, execution} = Core.new_test_execution([original], 10_000)
    assert {:run, root, 10_000} = Core.next_test_execution_step(execution, 20_000)

    assert {:continue, refined} =
             Core.record_test_execution_attempt(
               execution,
               root,
               test_feedback(nil, "timeout"),
               true,
               10_000,
               10_000
             )

    assert {:run, child, 10_000} = Core.next_test_execution_step(refined, 10_000)

    assert {:terminal, failed} =
             Core.record_test_execution_attempt(
               refined,
               child,
               test_feedback(1, "assertion failed"),
               false,
               10_000,
               0
             )

    assert failed["reason"] == "tests_failed"
    refute failed["reason"] == "tests_timed_out"

    assert {:ok, [singleton]} =
             Core.partition_test_batches(["apps/alpha/test/only_test.exs"])

    assert {:ok, singleton_execution} = Core.new_test_execution([singleton], 10_000)

    assert {:run, singleton_attempt, 10_000} =
             Core.next_test_execution_step(singleton_execution, 10_000)

    assert {:terminal, timed_out} =
             Core.record_test_execution_attempt(
               singleton_execution,
               singleton_attempt,
               test_feedback(nil, "killed"),
               true,
               10_000,
               0
             )

    assert timed_out["reason"] == "tests_timed_out"
  end

  test "capacity during refinement uses only immutable original descriptors" do
    paths =
      for i <- 1..(Core.max_test_batch_files() + 1) do
        "apps/alpha/test/f#{String.pad_leading(Integer.to_string(i), 2, "0")}_test.exs"
      end

    assert {:ok, [original, suffix] = batches} = Core.partition_test_batches(paths)
    assert {:ok, execution} = Core.new_test_execution(batches, 10_000)
    assert {:run, root, 10_000} = Core.next_test_execution_step(execution, 20_000)

    assert {:continue, refined} =
             Core.record_test_execution_attempt(
               execution,
               root,
               test_feedback(nil, "timeout"),
               true,
               10_000,
               1
             )

    assert {:capacity, [], ^original, [^suffix]} =
             Core.next_test_execution_step(refined, 0)

    assert {:ok, handoff_check} =
             Core.capacity_handoff(:runtime, 0, 10_000, [], original, [suffix])

    handoff = handoff_check["capacity_handoff"]
    assert handoff["interrupted_batch"]["label"] == original.label
    assert Enum.map(handoff["unstarted_batches"], & &1["label"]) == [suffix.label]
    refute handoff["interrupted_batch"]["label"] =~ "refine-"
    refute Jason.encode!(handoff) =~ "\"paths\""

    assert {:error, :invalid_refinement_state} =
             Core.next_test_execution_step(
               %{refined | work_queue: Enum.reverse(refined.work_queue)},
               1
             )

    assert {:error, :invalid_refinement_state} =
             Core.next_test_execution_step(
               put_in(
                 refined,
                 [:attempt_records, Access.at(0), :stdout_excerpt],
                 String.duplicate("x", 2_001)
               ),
               1
             )

    for bad_count <- [0, 4, 10] do
      assert {:error, :invalid_refinement_state} =
               Core.next_test_execution_step(
                 %{refined | refined_child_count: bad_count},
                 1
               )
    end

    [left, right] = refined.work_queue
    split_at = div(left.count + 1, 2)
    {left_left_paths, left_right_paths} = Enum.split(left.paths, split_at)

    odd_but_relation_consistent = %{
      refined
      | work_queue: [
          test_refined_attempt(original, "rootLL", left_left_paths),
          test_refined_attempt(original, "rootLR", left_right_paths),
          right
        ],
        refined_child_count: 3
    }

    assert length(odd_but_relation_consistent.attempt_records) +
             length(odd_but_relation_consistent.work_queue) - 1 ==
             odd_but_relation_consistent.refined_child_count

    assert {:error, :invalid_refinement_state} =
             Core.next_test_execution_step(odd_but_relation_consistent, 1)
  end

  test "malformed refinement maps are total and cannot change capacity classification" do
    assert {:ok, [batch]} =
             Core.partition_test_batches(["apps/alpha/test/only_test.exs"])

    assert {:ok, execution} = Core.new_test_execution([batch], 10_000)

    malformed_states = [
      %{execution | work_queue: [%{}]},
      %{execution | work_queue: [nil]},
      %{execution | work_queue: [Map.delete(hd(execution.work_queue), :paths)]},
      %{execution | current_started: true},
      %{execution | attempt_records: [%{}]},
      %{execution | refined?: true, refined_child_count: 2},
      %{execution | accepted_paths: batch.paths}
    ]

    for malformed <- malformed_states do
      assert {:error, :invalid_refinement_state} =
               Core.next_test_execution_step(malformed, 0)
    end

    assert {:run, attempt, 10_000} = Core.next_test_execution_step(execution, 10_000)
    feedback = test_feedback(0, "raw root output")

    assert {:continue, completed} =
             Core.record_test_execution_attempt(
               execution,
               attempt,
               feedback,
               false,
               10_000,
               1
             )

    [result] = completed.original_results
    assert result.stdout_sha256 == feedback["stdout_sha256"]
    assert result.stderr_sha256 == feedback["stderr_sha256"]
    refute Map.has_key?(result, :refinement)

    idle_tamper = [
      %{completed | current_started: true},
      %{completed | attempt_records: [%{}]},
      %{completed | refined?: true, refined_child_count: 2},
      %{completed | accepted_paths: batch.paths},
      %{completed | total_attempt_count: 0}
    ]

    for malformed <- idle_tamper do
      assert {:error, :invalid_refinement_state} =
               Core.next_test_execution_step(malformed, 0)
    end
  end

  test "aggregate expiry at each refined-child boundary preserves original plan" do
    paths =
      for i <- 1..(Core.max_test_batch_files() + 1) do
        "apps/alpha/test/f#{String.pad_leading(Integer.to_string(i), 2, "0")}_test.exs"
      end

    assert {:ok, [original, suffix] = batches} = Core.partition_test_batches(paths)
    assert {:ok, execution} = Core.new_test_execution(batches, 10_000)
    assert {:run, root, 10_000} = Core.next_test_execution_step(execution, 20_000)

    assert {:continue, refined} =
             Core.record_test_execution_attempt(
               execution,
               root,
               test_feedback(nil, "root timeout"),
               true,
               10_000,
               10_000
             )

    assert {:run, left, 5_000} = Core.next_test_execution_step(refined, 5_000)

    assert {:capacity, [], ^original, [^suffix]} =
             Core.record_test_execution_attempt(
               refined,
               left,
               test_feedback(nil, "aggregate interruption"),
               true,
               5_000,
               0
             )

    assert {:continue, after_left_capacity} =
             Core.record_test_execution_attempt(
               refined,
               left,
               test_feedback(0, "left pass"),
               false,
               10_000,
               0
             )

    assert {:capacity, [], ^original, [^suffix]} =
             Core.next_test_execution_step(after_left_capacity, 0)

    assert {:continue, after_left} =
             Core.record_test_execution_attempt(
               refined,
               left,
               test_feedback(0, "left pass"),
               false,
               10_000,
               5_000
             )

    assert {:run, right, 5_000} = Core.next_test_execution_step(after_left, 5_000)

    assert {:continue, resolved_original} =
             Core.record_test_execution_attempt(
               after_left,
               right,
               test_feedback(0, "right pass"),
               false,
               5_000,
               0
             )

    assert {:capacity, [^original], nil, [^suffix]} =
             Core.next_test_execution_step(resolved_original, 0)
  end

  test "window 1 checkpoints a 20-then-10-then-5 cut and window 2 resumes at the next leaf" do
    paths =
      for i <- 1..(Core.max_test_batch_files() + 1) do
        "apps/alpha/test/f#{String.pad_leading(Integer.to_string(i), 2, "0")}_test.exs"
      end

    assert {:ok, [original, suffix] = batches} = Core.partition_test_batches(paths)
    assert original.count == 20
    assert {:ok, execution} = Core.new_test_execution(batches, 10_000)
    assert {:run, root, 10_000} = Core.next_test_execution_step(execution, 20_000)

    assert {:continue, after_root} =
             Core.record_test_execution_attempt(
               execution,
               root,
               test_feedback(nil, "root timeout"),
               true,
               10_000,
               10_000
             )

    assert {:run, left, 10_000} = Core.next_test_execution_step(after_root, 10_000)
    assert left.position == "rootL"
    assert left.count == 10

    assert {:continue, after_left} =
             Core.record_test_execution_attempt(
               after_root,
               left,
               test_feedback(nil, "left timeout"),
               true,
               10_000,
               10_000
             )

    assert {:run, left_left, 10_000} = Core.next_test_execution_step(after_left, 10_000)
    assert left_left.position == "rootLL"
    assert left_left.count == 5

    assert {:continue, after_leaf} =
             Core.record_test_execution_attempt(
               after_left,
               left_left,
               test_feedback(0, "left-left pass"),
               false,
               10_000,
               0
             )

    assert {:capacity, [], ^original, [^suffix]} =
             Core.next_test_execution_step(after_leaf, 0)

    assert {:error, :invalid_test_batch} =
             Core.passed_batch_receipt(%{
               label: left_left.label,
               paths: left_left.paths,
               index: original.index,
               total: original.total,
               count: left_left.count,
               inventory_sha256: left_left.inventory_sha256
             })

    assert {:ok, original_receipt} = Core.passed_batch_receipt(original)
    assert original_receipt["index"] == original.index

    assert {:ok, frontier} = Core.compact_refinement_frontier(after_leaf)
    assert frontier["accepted_positions"] == ["rootLL"]
    assert frontier["pending_positions"] == ["rootLR", "rootR"]
    assert frontier["accepted_file_count"] == 5
    assert frontier["pending_file_count"] == 15
    assert frontier["refined_child_count"] == 4
    refute Map.has_key?(frontier, "paths")
    refute Jason.encode!(frontier) =~ "stdout"

    assert {:ok, window2} = Core.new_test_execution(batches, 10_000)
    assert {:ok, resumed} = Core.resume_test_execution(window2, frontier)
    assert resumed.attempt_records == []
    assert is_map(resumed.prior_frontier)
    assert {:run, next_leaf, 10_000} = Core.next_test_execution_step(resumed, 10_000)
    assert next_leaf.position == "rootLR"
    assert next_leaf.count == 5
    refute next_leaf.position == "root"
    refute next_leaf.position == "rootLL"

    assert {:continue, after_right_left} =
             Core.record_test_execution_attempt(
               resumed,
               next_leaf,
               test_feedback(0, "window2 left-right pass"),
               false,
               10_000,
               9_000
             )

    assert {:run, right, 9_000} = Core.next_test_execution_step(after_right_left, 9_000)
    assert right.position == "rootR"

    assert {:continue, complete} =
             Core.record_test_execution_attempt(
               after_right_left,
               right,
               test_feedback(0, "window2 right pass"),
               false,
               9_000,
               8_000
             )

    assert complete.completed_originals == [original]
    [result] = complete.original_results
    assert result.refinement.resumed == true
    assert result.refinement.attempt_count == 2
    assert result.refinement.prior["accepted_positions"] == ["rootLL"]
    refute String.contains?(result.stdout_excerpt, "root timeout")
    refute String.contains?(result.stdout_excerpt, "left timeout")
    assert String.contains?(result.stdout_excerpt, "resumed=1")

    assert {:ok, receipt} = Core.passed_batch_receipt(original)
    assert receipt["outcome"] == "passed"
    assert receipt["count"] == 20
    refute receipt["label"] =~ "refine-"
  end

  test "compact preserves exact sibling leaves instead of collapsing accepted paths" do
    paths =
      for i <- 1..20 do
        "apps/alpha/test/f#{String.pad_leading(Integer.to_string(i), 2, "0")}_test.exs"
      end

    assert {:ok, [original]} = Core.partition_test_batches(paths)
    assert {:ok, execution} = Core.new_test_execution([original], 10_000)
    assert {:run, root, 10_000} = Core.next_test_execution_step(execution, 20_000)

    assert {:continue, after_root} =
             Core.record_test_execution_attempt(
               execution,
               root,
               test_feedback(nil, "root timeout"),
               true,
               10_000,
               10_000
             )

    assert {:run, left, 10_000} = Core.next_test_execution_step(after_root, 10_000)

    assert {:continue, after_left} =
             Core.record_test_execution_attempt(
               after_root,
               left,
               test_feedback(nil, "left timeout"),
               true,
               10_000,
               10_000
             )

    assert {:run, left_left, 10_000} = Core.next_test_execution_step(after_left, 10_000)

    assert {:continue, after_ll} =
             Core.record_test_execution_attempt(
               after_left,
               left_left,
               test_feedback(0, "left-left pass"),
               false,
               10_000,
               9_000
             )

    assert {:run, left_right, 9_000} = Core.next_test_execution_step(after_ll, 9_000)

    assert {:continue, after_lr} =
             Core.record_test_execution_attempt(
               after_ll,
               left_right,
               test_feedback(0, "left-right pass"),
               false,
               9_000,
               0
             )

    assert after_lr.accepted_paths == Enum.take(original.paths, 10)
    assert after_lr.accepted_positions == ["rootLL", "rootLR"]
    assert Enum.map(after_lr.work_queue, & &1.position) == ["rootR"]
    assert after_lr.refined_child_count == 4
    assert {:capacity, [], ^original, []} = Core.next_test_execution_step(after_lr, 0)

    assert {:ok, frontier} = Core.compact_refinement_frontier(after_lr)
    assert frontier["accepted_positions"] == ["rootLL", "rootLR"]
    refute frontier["accepted_positions"] == ["rootL"]
    assert frontier["pending_positions"] == ["rootR"]
    assert frontier["accepted_file_count"] == 10
    assert frontier["pending_file_count"] == 10
    assert frontier["refined_child_count"] == 4

    assert {:ok, window2} = Core.new_test_execution([original], 10_000)
    assert {:ok, resumed} = Core.resume_test_execution(window2, frontier)
    assert resumed.accepted_positions == ["rootLL", "rootLR"]
    assert {:run, right, 10_000} = Core.next_test_execution_step(resumed, 10_000)
    assert right.position == "rootR"
    assert right.count == 10
  end

  test "resumed sibling pass keeps exact accepted positions on the next capacity" do
    paths =
      for i <- 1..20 do
        "apps/alpha/test/f#{String.pad_leading(Integer.to_string(i), 2, "0")}_test.exs"
      end

    assert {:ok, [original]} = Core.partition_test_batches(paths)
    assert {:ok, execution} = Core.new_test_execution([original], 10_000)
    assert {:run, root, 10_000} = Core.next_test_execution_step(execution, 20_000)

    assert {:continue, after_root} =
             Core.record_test_execution_attempt(
               execution,
               root,
               test_feedback(nil, "root timeout"),
               true,
               10_000,
               10_000
             )

    assert {:run, left, 10_000} = Core.next_test_execution_step(after_root, 10_000)

    assert {:continue, after_left} =
             Core.record_test_execution_attempt(
               after_root,
               left,
               test_feedback(nil, "left timeout"),
               true,
               10_000,
               10_000
             )

    assert {:run, left_left, 10_000} = Core.next_test_execution_step(after_left, 10_000)

    assert {:continue, after_ll} =
             Core.record_test_execution_attempt(
               after_left,
               left_left,
               test_feedback(0, "left-left pass"),
               false,
               10_000,
               0
             )

    assert {:ok, first_cut} = Core.compact_refinement_frontier(after_ll)
    assert first_cut["accepted_positions"] == ["rootLL"]
    assert first_cut["pending_positions"] == ["rootLR", "rootR"]

    assert {:ok, window2} = Core.new_test_execution([original], 10_000)
    assert {:ok, resumed} = Core.resume_test_execution(window2, first_cut)
    assert {:run, left_right, 10_000} = Core.next_test_execution_step(resumed, 10_000)

    assert {:continue, after_lr} =
             Core.record_test_execution_attempt(
               resumed,
               left_right,
               test_feedback(0, "window2 left-right pass"),
               false,
               10_000,
               0
             )

    assert after_lr.accepted_paths == Enum.take(original.paths, 10)
    assert after_lr.accepted_positions == ["rootLL", "rootLR"]
    assert {:ok, second_cut} = Core.compact_refinement_frontier(after_lr)
    assert second_cut["accepted_positions"] == ["rootLL", "rootLR"]
    refute second_cut["accepted_positions"] == ["rootL"]
    assert second_cut["pending_positions"] == ["rootR"]
    assert second_cut["refined_child_count"] == 4
    assert {:run, right, _} = Core.next_test_execution_step(after_lr, 10_000)
    assert right.position == "rootR"
  end

  test "full-budget multi-file timeout with exhausted residual splits then capacities" do
    paths =
      for i <- 1..4 do
        "apps/alpha/test/f#{i}_test.exs"
      end

    assert {:ok, [original]} = Core.partition_test_batches(paths)
    assert {:ok, execution} = Core.new_test_execution([original], 10_000)
    assert {:run, root, 10_000} = Core.next_test_execution_step(execution, 10_000)

    assert {:continue, split} =
             Core.record_test_execution_attempt(
               execution,
               root,
               test_feedback(nil, "full-budget timeout"),
               true,
               10_000,
               0
             )

    assert hd(split.work_queue).position == "rootL"
    assert {:capacity, [], ^original, []} = Core.next_test_execution_step(split, 0)
    assert {:ok, frontier} = Core.compact_refinement_frontier(split)
    assert frontier["pending_positions"] == ["rootL", "rootR"]
    assert frontier["accepted_positions"] == []
  end

  test "largest 20-path refinement frontier round-trips under the JSON bound" do
    paths =
      for i <- 1..20 do
        "apps/alpha/test/f#{String.pad_leading(Integer.to_string(i), 2, "0")}_test.exs"
      end

    assert {:ok, [original]} = Core.partition_test_batches(paths)
    assert {:ok, execution} = Core.new_test_execution([original], 10_000)
    max_state = refine_until_last_leaf(execution, 100_000)
    assert length(max_state.accepted_paths) == 19
    assert length(max_state.work_queue) == 1
    assert hd(max_state.work_queue).count == 1
    assert max_state.refined_child_count == 38

    assert {:ok, frontier} = Core.compact_refinement_frontier(max_state)
    assert length(frontier["accepted_positions"]) == 19
    assert frontier["pending_positions"] |> length() == 1
    assert frontier["refined_child_count"] == 38
    encoded = Jason.encode!(frontier)
    assert byte_size(encoded) <= Core.max_refinement_json_bytes()
    assert {:ok, decoded} = Jason.decode(encoded)
    assert {:ok, admitted} = Core.admit_refinement_frontier(decoded, original)
    assert admitted["pending_positions"] == frontier["pending_positions"]

    assert {:ok, fresh} = Core.new_test_execution([original], 10_000)
    assert {:ok, resumed} = Core.resume_test_execution(fresh, admitted)
    assert resumed.attempt_records == []
    assert {:run, last, _} = Core.next_test_execution_step(resumed, 10_000)
    assert last.count == 1
    assert last.paths == [List.last(original.paths)]
    refute last.position == "root"
  end

  defp refine_until_last_leaf(state, residual) do
    assert {:run, attempt, 10_000} = Core.next_test_execution_step(state, residual)

    {runner_timeout, exit_code, stdout} =
      if attempt.count > 1 do
        {true, nil, "#{attempt.position} timeout"}
      else
        {false, 0, "#{attempt.position} pass"}
      end

    assert {:continue, next} =
             Core.record_test_execution_attempt(
               state,
               attempt,
               test_feedback(exit_code, stdout),
               runner_timeout,
               10_000,
               residual - 1
             )

    if length(next.accepted_paths) == 19 and length(next.work_queue) == 1 do
      next
    else
      refine_until_last_leaf(next, residual - 1)
    end
  end

  test "maximum current per-app-root plan is representable by the handoff contract" do
    singleton_paths =
      for i <- 1..255 do
        app = "app#{String.pad_leading(Integer.to_string(i), 3, "0")}"
        "apps/#{app}/test/only_test.exs"
      end

    final_paths =
      for i <- 1..1_745 do
        "apps/zzfinal/test/f#{String.pad_leading(Integer.to_string(i), 4, "0")}_test.exs"
      end

    inventory = singleton_paths ++ final_paths
    assert length(inventory) == Core.max_expanded_test_files()
    assert Core.max_test_batch_files() == 20
    assert {:ok, batches} = Core.partition_test_batches(inventory)

    expected_batch_count =
      length(singleton_paths) +
        div(length(final_paths) + Core.max_test_batch_files() - 1, Core.max_test_batch_files())

    assert expected_batch_count == 343
    assert length(batches) == expected_batch_count
    assert Enum.flat_map(batches, & &1.paths) == inventory
    assert Enum.all?(batches, &(&1.count <= Core.max_test_batch_files()))

    assert {:ok, check} =
             Core.capacity_handoff(:structural, 0, Core.maximum_timeout(), [], nil, batches)

    assert check["capacity_handoff"]["total_batch_count"] == expected_batch_count
    assert check["capacity_handoff"]["total_file_count"] == 2_000
  end

  test "next_test_step malformed arguments fail closed rather than completing" do
    assert {:error, {:invalid_test_step_input, meta}} =
             Core.next_test_step("not-int", [%{label: "x"}], 10_000)

    assert is_map(meta)

    assert {:error, {:invalid_test_step_input, _}} =
             Core.next_test_step(10_000, :not_a_list, 10_000)

    assert {:error, {:invalid_test_step_input, _}} =
             Core.next_test_step(10_000, [""], 10_000)

    assert {:error, {:invalid_test_step_input, _}} =
             Core.next_test_step(10_000, [%{not: :a_batch}], 10_000)

    assert {:ok, [batch]} = Core.partition_test_batches(["apps/alpha/test/a_test.exs"])

    assert {:error, {:invalid_test_step_input, _}} =
             Core.next_test_step(10_000, [batch], 0)

    assert {:error, {:invalid_test_step_input, _}} =
             Core.next_test_step(10_000, [batch], -1)

    assert {:error, {:invalid_test_step_input, _}} =
             Core.next_test_step(10_000, [batch], "600000")

    # Empty remaining batches still require a positive operation ceiling.
    assert {:error, {:invalid_test_step_input, _}} =
             Core.next_test_step(10_000, [], 0)
  end

  test "next_test_step rejects forged batch metadata and incoherent remaining lists" do
    assert {:ok, [honest]} = Core.partition_test_batches(["apps/alpha/test/a_test.exs"])
    assert {:run, ^honest, 1_000, []} = Core.next_test_step(1_000, [honest], 1_000)

    forged_digest = %{
      honest
      | inventory_sha256: String.duplicate("a", 64),
        label: "batch-1-of-1-n1-" <> String.duplicate("a", 64)
    }

    assert {:error, {:invalid_test_step_input, _}} =
             Core.next_test_step(10_000, [forged_digest], 10_000)

    forged_label = %{honest | label: "batch-forged"}

    assert {:error, {:invalid_test_step_input, _}} =
             Core.next_test_step(10_000, [forged_label], 10_000)

    # Unnormalized / unbounded path inventory must not pass.
    bad_paths = %{
      honest
      | paths: ["/tmp/evil_test.exs"],
        count: 1,
        inventory_sha256: String.duplicate("b", 64),
        label: "batch-1-of-1-n1-" <> String.duplicate("b", 64)
    }

    assert {:error, {:invalid_test_step_input, _}} =
             Core.next_test_step(10_000, [bad_paths], 10_000)

    many =
      for i <- 1..(Core.max_test_batch_files() + 1) do
        "apps/alpha/test/f#{String.pad_leading(Integer.to_string(i), 4, "0")}_test.exs"
      end

    assert {:ok, [first, second]} = Core.partition_test_batches(many)
    assert first.count == Core.max_test_batch_files()
    assert second.count == 1

    # Remaining list must be a coherent ordered suffix (indices … total).
    assert {:error, {:invalid_test_step_input, _}} =
             Core.next_test_step(10_000, [second, first], 10_000)

    assert {:error, {:invalid_test_step_input, _}} =
             Core.next_test_step(10_000, [first], 10_000)

    assert {:run, ^first, 10_000, [^second]} =
             Core.next_test_step(10_000, [first, second], 10_000)

    assert {:run, ^second, 10_000, []} =
             Core.next_test_step(10_000, [second], 10_000)

    # Valid-looking per-batch metadata cannot hide duplicate or reordered
    # inventory across batch boundaries. Artificially split single-file
    # children are also forged under the multi-file runtime cap (two paths
    # must pack into one child).
    duplicate_across_batches = [
      signed_batch(["apps/alpha/test/a_test.exs"], 1, 2),
      signed_batch(["apps/alpha/test/a_test.exs"], 2, 2)
    ]

    reordered_across_batches = [
      signed_batch(["apps/alpha/test/b_test.exs"], 1, 2),
      signed_batch(["apps/alpha/test/a_test.exs"], 2, 2)
    ]

    underpacked_one_file_each = [
      signed_batch(["apps/alpha/test/a_test.exs"], 1, 2),
      signed_batch(["apps/alpha/test/b_test.exs"], 2, 2)
    ]

    for forged <- [
          duplicate_across_batches,
          reordered_across_batches,
          underpacked_one_file_each
        ] do
      assert {:error, {:invalid_test_step_input, _}} =
               Core.next_test_step(10_000, forged, 10_000)
    end

    correct_pair = [
      signed_batch(
        ["apps/alpha/test/a_test.exs", "apps/alpha/test/b_test.exs"],
        1,
        1
      )
    ]

    assert {:run, correct, 10_000, []} =
             Core.next_test_step(10_000, correct_pair, 10_000)

    assert correct.paths == ["apps/alpha/test/a_test.exs", "apps/alpha/test/b_test.exs"]
    assert correct.count == 2

    # Overpacked multi-file child above the runtime/argv batch cap fails closed.
    overpacked_paths =
      for i <- 1..(Core.max_test_batch_files() + 5) do
        "apps/alpha/test/o#{String.pad_leading(Integer.to_string(i), 4, "0")}_test.exs"
      end

    overpacked_material = Enum.join(overpacked_paths, <<0>>)
    overpacked_sha = :crypto.hash(:sha256, overpacked_material) |> Base.encode16(case: :lower)

    overpacked = %{
      label: "batch-1-of-1-n#{length(overpacked_paths)}-#{overpacked_sha}",
      paths: overpacked_paths,
      index: 1,
      total: 1,
      count: length(overpacked_paths),
      inventory_sha256: overpacked_sha
    }

    assert {:error, {:invalid_test_step_input, _}} =
             Core.next_test_step(10_000, [overpacked], 10_000)

    # Oversized path list even with matching-looking fields fails closed.
    oversized_paths =
      for i <- 1..(Core.max_test_batch_files() + 5) do
        "apps/alpha/test/g#{String.pad_leading(Integer.to_string(i), 4, "0")}_test.exs"
      end

    material = Enum.join(oversized_paths, <<0>>)
    sha = :crypto.hash(:sha256, material) |> Base.encode16(case: :lower)

    oversized = %{
      label: "batch-1-of-1-n#{length(oversized_paths)}-#{sha}",
      paths: oversized_paths,
      index: 1,
      total: 1,
      count: length(oversized_paths),
      inventory_sha256: sha
    }

    assert {:error, {:invalid_test_step_input, _}} =
             Core.next_test_step(10_000, [oversized], 10_000)
  end

  test "normalize_app_id and app_id_from_test_dir accept only canonical app identifiers" do
    assert {:ok, "arbor_actions"} = Core.normalize_app_id("arbor_actions")
    assert {:error, :invalid_app_identifier} = Core.normalize_app_id("  arbor_actions ")
    assert {:error, :invalid_app_identifier} = Core.normalize_app_id("a-b_c")
    assert {:error, :invalid_app_identifier} = Core.normalize_app_id("ArborActions")
    assert {:error, :invalid_app_identifier} = Core.normalize_app_id("../bad")
    assert {:error, :invalid_app_identifier} = Core.normalize_app_id("")
    assert {:error, :invalid_app_identifier} = Core.normalize_app_id("space name")

    assert {:ok, "arbor_security"} = Core.app_id_from_test_dir("apps/arbor_security/test")

    assert {:ok, "arbor_security"} =
             Core.app_id_from_test_dir("apps/arbor_security/test/")

    assert {:error, {:invalid_test_dir, "apps/arbor_security"}} =
             Core.app_id_from_test_dir("apps/arbor_security")

    assert {:error, {:invalid_test_dir, "apps/arbor_security/spec"}} =
             Core.app_id_from_test_dir("apps/arbor_security/spec")

    assert {:error, {:invalid_test_dir, "apps/arbor_security/test/nested"}} =
             Core.app_id_from_test_dir("apps/arbor_security/test/nested")
  end

  test "ordered app identifiers reject duplicate, improper, and oversized inputs" do
    assert {:error, :invalid_app_order_input} =
             Core.normalize_ordered_app_ids(["alpha", "alpha"])

    assert {:error, :invalid_app_order_input} =
             Core.normalize_ordered_app_ids(["alpha" | "improper"])

    oversized = for index <- 0..Core.max_apps(), do: "app_#{index}"
    assert {:error, :invalid_app_order_input} = Core.normalize_ordered_app_ids(oversized)
  end

  test "execution_app_order fails closed for malformed metadata and non-subset changed apps" do
    assert {:error, :invalid_app_order_input} =
             Core.execution_app_order(["arbor-security", "arbor_actions"], ["arbor_actions"])

    assert {:error, :invalid_app_order_input} =
             Core.execution_app_order(["arbor_actions", "arbor_actions"], ["arbor_actions"])

    assert {:error, :invalid_app_order_input} =
             Core.execution_app_order(["arbor_security"], ["arbor_actions"])

    assert {:ok, order} =
             Core.execution_app_order(["arbor_security", "arbor_actions"], [
               "arbor_actions",
               "arbor_security"
             ])

    # canonical sorting by validated app id still applies
    assert order.direct == ["arbor_actions", "arbor_security"]
    assert order.downstream == []
    assert order.ordered == ["arbor_actions", "arbor_security"]
  end

  test "direct-first execution order survives batch suffix validation with non-lexical app ordering" do
    files = [
      "apps/arbor_security/test/security_first_test.exs",
      "apps/arbor_security/test/security_second_test.exs",
      "apps/arbor_actions/test/actions_only_test.exs"
    ]

    assert {:ok, [security_batch, actions_batch]} =
             Core.partition_test_batches(files, ["arbor_security", "arbor_actions"])

    assert security_batch.index == 1

    assert security_batch.paths == [
             "apps/arbor_security/test/security_first_test.exs",
             "apps/arbor_security/test/security_second_test.exs"
           ]

    assert actions_batch.index == 2
    assert actions_batch.paths == ["apps/arbor_actions/test/actions_only_test.exs"]

    # Suffix validation must accept direct-first grouping and preserve inventory partitioning.
    assert {:run, ^security_batch, 10_000, [^actions_batch]} =
             Core.next_test_step(10_000, [security_batch, actions_batch], 10_000)

    assert {:error, {:invalid_test_step_input, _}} =
             Core.next_test_step(10_000, [actions_batch, security_batch], 10_000)
  end

  test "normalize_expanded_test_files bounds, sorts, and rejects bad paths" do
    assert {:ok, ["apps/alpha/test/a_test.exs", "apps/alpha/test/nested/b_test.exs"]} =
             Core.normalize_expanded_test_files([
               "apps/alpha/test/nested/b_test.exs",
               "apps/alpha/test/a_test.exs",
               "apps/alpha/test/a_test.exs"
             ])

    assert {:error, :path_escape} =
             Core.normalize_expanded_test_files(["apps/alpha/test/../secret_test.exs"])

    assert {:error, :absolute_test_file_path} =
             Core.normalize_expanded_test_files(["/tmp/apps/alpha/test/a_test.exs"])

    assert {:error, {:not_test_file, "apps/alpha/test/helper.exs"}} =
             Core.normalize_expanded_test_files(["apps/alpha/test/helper.exs"])

    assert {:error, :too_many_test_files} =
             Core.normalize_expanded_test_files(
               for i <- 1..(Core.max_expanded_test_files() + 1) do
                 "apps/alpha/test/f#{i}_test.exs"
               end
             )
  end

  test "partition_test_batches is deterministic, exact-once, ordered, and bound-respecting" do
    assert Core.max_test_batch_runtime_files() == 20

    assert Core.max_test_batch_argv_files() ==
             Arbor.Shell.spawn_capable_max_command_args() - 3

    assert Core.max_test_batch_files() ==
             min(Core.max_test_batch_runtime_files(), Core.max_test_batch_argv_files())

    assert Core.max_test_batch_files() == 20
    assert Core.max_test_batch_arg_bytes() == 65_536

    # Two files pack into one multi-file child while preserving inventory order.
    pair = [
      "apps/alpha/test/a_test.exs",
      "apps/alpha/test/b_test.exs"
    ]

    assert {:ok, [pair_batch] = pair_batches} = Core.partition_test_batches(pair)
    assert pair_batch.paths == pair
    assert pair_batch.count == 2
    assert pair_batch.index == 1
    assert pair_batch.total == 1
    assert pair_batch.label == "batch-1-of-1-n2-#{pair_batch.inventory_sha256}"
    assert byte_size(pair_batch.inventory_sha256) == 64

    expected_pair_sha =
      :crypto.hash(:sha256, Enum.join(pair, <<0>>)) |> Base.encode16(case: :lower)

    assert pair_batch.inventory_sha256 == expected_pair_sha
    assert Enum.flat_map(pair_batches, & &1.paths) == pair
    assert Core.partition_test_batches(pair) == {:ok, pair_batches}

    # Three files from two apps pack into two children (app root boundary).
    files = [
      "apps/alpha/test/a_test.exs",
      "apps/alpha/test/b_test.exs",
      "apps/beta/test/c_test.exs"
    ]

    assert {:ok, [alpha_batch, beta_batch] = three_batches} = Core.partition_test_batches(files)

    assert alpha_batch.paths == [
             "apps/alpha/test/a_test.exs",
             "apps/alpha/test/b_test.exs"
           ]

    assert alpha_batch.count == 2
    assert alpha_batch.index == 1
    assert alpha_batch.total == 2

    assert beta_batch.paths == ["apps/beta/test/c_test.exs"]
    assert beta_batch.count == 1
    assert beta_batch.index == 2
    assert beta_batch.total == 2

    assert alpha_batch.label =~ ~r/^batch-1-of-2-n2-[0-9a-f]{64}$/
    assert beta_batch.label =~ ~r/^batch-2-of-2-n1-[0-9a-f]{64}$/
    assert byte_size(alpha_batch.inventory_sha256) == 64
    assert byte_size(beta_batch.inventory_sha256) == 64
    assert Enum.flat_map(three_batches, & &1.paths) == files
    assert Core.partition_test_batches(files) == {:ok, three_batches}

    # Every path exactly once across batches; sorted order preserved; final partial.
    many =
      for i <- 1..(Core.max_test_batch_files() + 3) do
        "apps/alpha/test/f#{String.pad_leading(Integer.to_string(i), 4, "0")}_test.exs"
      end

    assert length(many) == Core.max_test_batch_files() + 3
    assert {:ok, batches} = Core.partition_test_batches(many)
    assert length(batches) == 2
    assert Enum.at(batches, 0).count == Core.max_test_batch_files()
    assert Enum.at(batches, 1).count == 3
    assert Enum.flat_map(batches, & &1.paths) == many
    assert Enum.all?(batches, fn b -> b.paths != [] end)

    for b <- batches do
      arg_bytes = Enum.reduce(b.paths, 0, fn p, acc -> acc + byte_size(p) + 1 end)
      assert length(b.paths) == b.count
      assert length(b.paths) <= Core.max_test_batch_files()
      assert length(b.paths) <= Core.max_test_batch_runtime_files()
      assert arg_bytes <= Core.max_test_batch_arg_bytes()
      assert b.label == "batch-#{b.index}-of-#{b.total}-n#{b.count}-#{b.inventory_sha256}"
      assert b.label =~ ~r/^batch-\d+-of-\d+-n\d+-[0-9a-f]{64}$/
    end

    # Uneven inventories always retain a non-empty final partial batch.
    for remainder <- 1..(Core.max_test_batch_files() - 1) do
      uneven =
        for i <- 1..(Core.max_test_batch_files() + remainder) do
          "apps/alpha/test/u#{String.pad_leading(Integer.to_string(i), 4, "0")}_test.exs"
        end

      assert {:ok, uneven_batches} = Core.partition_test_batches(uneven)
      assert length(uneven_batches) == 2
      assert Enum.at(uneven_batches, 0).count == Core.max_test_batch_files()
      assert Enum.at(uneven_batches, 1).count == remainder
      assert Enum.flat_map(uneven_batches, & &1.paths) == uneven
      assert Enum.all?(uneven_batches, &(&1.paths != []))
    end

    # Byte-heavy valid paths still respect both file-count and argument-byte ceilings.
    # Build paths that each cost ~900 bytes so packing never exceeds 64 KiB.
    long_stem = String.duplicate("p", 860)

    heavy =
      for i <- 1..80 do
        "apps/alpha/test/#{long_stem}#{String.pad_leading(Integer.to_string(i), 3, "0")}_test.exs"
      end

    assert {:ok, heavy_batches} = Core.partition_test_batches(heavy)

    assert length(heavy_batches) ==
             div(length(heavy) + Core.max_test_batch_files() - 1, Core.max_test_batch_files())

    assert Enum.at(heavy_batches, 0).count == Core.max_test_batch_files()
    assert Enum.at(heavy_batches, 3).count == Core.max_test_batch_files()
    assert Enum.flat_map(heavy_batches, & &1.paths) == heavy

    for b <- heavy_batches do
      arg_bytes = Enum.reduce(b.paths, 0, fn p, acc -> acc + byte_size(p) + 1 end)
      assert length(b.paths) == b.count
      assert length(b.paths) <= Core.max_test_batch_files()
      assert length(b.paths) <= Core.max_test_batch_runtime_files()
      assert arg_bytes <= Core.max_test_batch_arg_bytes()
      assert b.count == length(b.paths)
    end

    # A single normalized path always fits and forms one batch.
    one = ["apps/alpha/test/solo_test.exs"]
    assert {:ok, [solo]} = Core.partition_test_batches(one)
    assert solo.paths == one
    assert solo.total == 1
    assert solo.count == 1
  end

  test "partition_test_batches representative inventories are exact-once and deterministic" do
    assert Core.max_test_batch_runtime_files() == 20
    assert Core.max_test_batch_files() == 20

    for size <- [40, 511, 707] do
      expected_batches =
        div(size + Core.max_test_batch_files() - 1, Core.max_test_batch_files())

      inventory =
        for i <- 1..size do
          "apps/alpha/test/r#{String.pad_leading(Integer.to_string(i), 5, "0")}_test.exs"
        end

      assert length(inventory) == size
      assert {:ok, batches} = Core.partition_test_batches(inventory)
      assert length(batches) == expected_batches
      assert Enum.flat_map(batches, & &1.paths) == inventory
      assert Enum.all?(batches, fn b -> b.paths != [] end)
      assert Enum.sum(Enum.map(batches, & &1.count)) == size

      # Full batches then a final partial when size is not an exact multiple.
      full_batches = div(size, Core.max_test_batch_files())
      remainder = rem(size, Core.max_test_batch_files())

      assert Enum.take(batches, full_batches)
             |> Enum.all?(&(&1.count == Core.max_test_batch_files()))

      if remainder == 0 do
        assert length(batches) == full_batches
      else
        assert length(batches) == full_batches + 1
        assert List.last(batches).count == remainder
        assert List.last(batches).paths != []
      end

      for b <- batches do
        arg_bytes = Enum.reduce(b.paths, 0, fn p, acc -> acc + byte_size(p) + 1 end)
        assert length(b.paths) <= Core.max_test_batch_files()
        assert length(b.paths) <= Core.max_test_batch_runtime_files()

        assert length(["test", "--no-deps-check", "--" | b.paths]) <=
                 Arbor.Shell.spawn_capable_max_command_args()

        assert arg_bytes <= Core.max_test_batch_arg_bytes()
        assert b.total == expected_batches
        assert b.label == "batch-#{b.index}-of-#{b.total}-n#{b.count}-#{b.inventory_sha256}"

        expected_sha =
          :crypto.hash(:sha256, Enum.join(b.paths, <<0>>)) |> Base.encode16(case: :lower)

        assert b.inventory_sha256 == expected_sha
      end

      # Deterministic repeated output for the same ordered inventory.
      assert Core.partition_test_batches(inventory) == {:ok, batches}
      assert Core.partition_test_batches(inventory) == {:ok, batches}
    end
  end

  test "initial batch regression: twenty exact files remain one argv-safe child" do
    files =
      for i <- 1..20 do
        "apps/alpha/test/slow_#{String.pad_leading(Integer.to_string(i), 2, "0")}_test.exs"
      end

    assert {:ok, [batch] = batches} = Core.partition_test_batches(files)
    assert batch.count == 20
    assert batch.paths == files
    assert batch.index == 1
    assert batch.total == 1
    assert batch.label == "batch-1-of-1-n20-#{batch.inventory_sha256}"
    assert Enum.flat_map(batches, & &1.paths) == files

    assert length(["test", "--no-deps-check", "--" | batch.paths]) <=
             Arbor.Shell.spawn_capable_max_command_args()

    arg_bytes = Enum.reduce(batch.paths, 0, fn path, acc -> acc + byte_size(path) + 1 end)
    assert arg_bytes <= Core.max_test_batch_arg_bytes()
  end

  test "partition_test_batches fails closed on malformed or non-normalized input" do
    assert {:error, :invalid_test_batch_input} = Core.partition_test_batches(:not_a_list)

    assert {:error, :unsorted_or_duplicate_test_files} =
             Core.partition_test_batches([
               "apps/alpha/test/b_test.exs",
               "apps/alpha/test/a_test.exs"
             ])

    assert {:error, :unsorted_or_duplicate_test_files} =
             Core.partition_test_batches([
               "apps/alpha/test/a_test.exs",
               "apps/alpha/test/a_test.exs"
             ])

    assert {:error, :path_escape} =
             Core.partition_test_batches(["apps/alpha/test/../x_test.exs"])

    assert {:error, :absolute_test_file_path} =
             Core.partition_test_batches(["/tmp/apps/alpha/test/a_test.exs"])

    assert {:error, {:not_test_file, "apps/alpha/test/helper.exs"}} =
             Core.partition_test_batches(["apps/alpha/test/helper.exs"])

    # Whitespace-trimmed form differs from raw input → non-normalized.
    assert {:error, {:non_normalized_test_file, " apps/alpha/test/a_test.exs"}} =
             Core.partition_test_batches([" apps/alpha/test/a_test.exs"])

    assert {:ok, []} = Core.partition_test_batches([])
    assert {:ok, []} = Core.partition_test_batches([], ["alpha"])

    assert {:error, :invalid_app_order_input} =
             Core.partition_test_batches([], ["not/an/app"])
  end

  test "classify_app_test_result preserves tests_failed vs tests_timed_out" do
    pass =
      Core.classify_app_test_result("apps/alpha/test", %{
        "exit_code" => 0,
        "passed" => true,
        "stdout_excerpt" => "ok",
        "stderr_excerpt" => "",
        "stdout_truncated" => false,
        "stderr_truncated" => false,
        "stdout_sha256" => String.duplicate("1", 64),
        "stderr_sha256" => String.duplicate("2", 64)
      })

    assert pass.passed
    assert pass.reason == nil
    refute pass.timed_out

    fail =
      Core.classify_app_test_result("apps/beta/test", %{
        "exit_code" => 1,
        "passed" => false,
        "stdout_excerpt" => "1 failure",
        "stderr_excerpt" => "",
        "stdout_truncated" => false,
        "stderr_truncated" => false,
        "stdout_sha256" => String.duplicate("3", 64),
        "stderr_sha256" => String.duplicate("4", 64)
      })

    refute fail.passed
    assert fail.reason == "tests_failed"

    timed =
      Core.classify_app_test_result(
        "apps/gamma/test",
        %{
          "exit_code" => 137,
          "passed" => false,
          "stdout_excerpt" => "partial",
          "stderr_excerpt" => "",
          "stdout_truncated" => false,
          "stderr_truncated" => false,
          "stdout_sha256" => String.duplicate("5", 64),
          "stderr_sha256" => String.duplicate("6", 64)
        },
        timed_out: true
      )

    refute timed.passed
    assert timed.timed_out
    assert timed.reason == "tests_timed_out"
  end

  test "exact timeout shape vs text-only timeout stays ordinary failure" do
    # Text containing "timeout" must NOT be treated as a stage/process timeout.
    text_only =
      Core.classify_app_test_result("apps/alpha/test", %{
        "exit_code" => 1,
        "passed" => false,
        "stdout_excerpt" => "error: connection timeout waiting for lock",
        "stderr_excerpt" => "timeout in fixture setup",
        "stdout_truncated" => false,
        "stderr_truncated" => false,
        "stdout_sha256" => String.duplicate("7", 64),
        "stderr_sha256" => String.duplicate("8", 64)
      })

    refute text_only.passed
    refute text_only.timed_out
    assert text_only.reason == "tests_failed"

    assert Core.runner_timed_out?(%{
             exit_code: 1,
             stdout: "timeout",
             stderr: "timeout",
             timed_out: false
           }) == false

    assert Core.runner_timed_out?(%{exit_code: 137, timed_out: true}) == true
    assert Core.runner_timed_out?(%{"timed_out" => true, "exit_code" => 1}) == true
    assert Core.runner_timed_out?(%{reason: "timeout"}) == false
    assert Core.runner_timed_out?("timeout") == false

    assert Core.child_timed_out?(false, 1) == false
    assert Core.child_timed_out?(false, 0) == true
    assert Core.child_timed_out?(false, -5) == true
    assert Core.child_timed_out?(true, 100) == true
  end

  test "feedback_from_result hashes raw bytes and produces JSON-safe byte-bounded excerpts" do
    invalid = "hello" <> <<0xFF, 0xFE>> <> "world"
    expected_hash = :crypto.hash(:sha256, invalid) |> Base.encode16(case: :lower)

    feedback =
      Core.feedback_from_result(%{
        exit_code: 0,
        stdout: invalid,
        stderr: ""
      })

    assert feedback["passed"]
    assert feedback["stdout_sha256"] == expected_hash
    assert String.valid?(feedback["stdout_excerpt"])
    assert String.contains?(feedback["stdout_excerpt"], "hello")
    assert String.contains?(feedback["stdout_excerpt"], "world")
    # Invalid bytes replaced; raw hash still deterministic over the original binary.
    refute String.contains?(feedback["stdout_excerpt"], <<0xFF>>)
    assert {:ok, _} = Jason.encode(feedback)
    assert {:ok, _} = Jason.encode!(feedback) |> Jason.decode()

    # Multibyte: bound by bytes without splitting UTF-8 codepoints (é is 2 bytes).
    multibyte = String.duplicate("é", 1_500)
    assert byte_size(multibyte) == 3_000

    {excerpt, truncated} = Core.bound_output_excerpt(multibyte)
    assert truncated
    assert String.valid?(excerpt)
    assert byte_size(excerpt) <= Core.max_output_excerpt_bytes()
    assert String.contains?(excerpt, "...[omitted]...")
    # Every remaining codepoint must be complete "é" or the ASCII marker.
    without_marker = String.replace(excerpt, "\n...[omitted]...\n", "")
    assert String.valid?(without_marker)
    assert rem(byte_size(without_marker), 2) == 0
    assert without_marker == String.duplicate("é", div(byte_size(without_marker), 2))
  end

  @tag timeout: 15_000
  test "security regression: large invalid-byte stream uses bounded window repair" do
    # Regression: quadratic/full-stream invalid UTF-8 repair + whole-stream
    # suffix enumeration for a ~2 KB excerpt must not run over multi-100KB
    # process output. Hash the complete raw stream once; repair only bounded
    # head/tail windows.
    prefix = "HEAD-OK-"
    suffix = "-TAIL-OK"
    invalid_mid = :binary.copy(<<0xFF>>, 1_000_000)
    raw = prefix <> invalid_mid <> suffix
    assert byte_size(raw) >= 1_000_000

    expected_hash = :crypto.hash(:sha256, raw) |> Base.encode16(case: :lower)

    task =
      Task.async(fn ->
        Core.feedback_from_result(%{
          exit_code: 1,
          stdout: raw,
          stderr: ""
        })
      end)

    feedback =
      case Task.yield(task, 5_000) || Task.shutdown(task, :brutal_kill) do
        {:ok, result} -> result
        nil -> flunk("excerpt generation exceeded the bounded-work budget")
        {:exit, reason} -> flunk("excerpt generation exited: #{inspect(reason)}")
      end

    assert feedback["stdout_sha256"] == expected_hash
    assert feedback["stdout_truncated"] == true
    assert String.valid?(feedback["stdout_excerpt"])
    assert byte_size(feedback["stdout_excerpt"]) <= Core.max_output_excerpt_bytes()
    assert String.contains?(feedback["stdout_excerpt"], "HEAD-OK-")
    assert String.contains?(feedback["stdout_excerpt"], "-TAIL-OK")
    assert String.contains?(feedback["stdout_excerpt"], "...[omitted]...")
    refute String.contains?(feedback["stdout_excerpt"], <<0xFF>>)

    assert {:ok, json} = Jason.encode(feedback)
    assert {:ok, decoded} = Jason.decode(json)
    assert decoded["stdout_sha256"] == expected_hash
    assert is_binary(decoded["stdout_excerpt"])
  end

  test "aggregate_test_check bounds excerpts, hashes paths+process digests, and keeps reasons stable" do
    alpha =
      Core.classify_app_test_result("apps/alpha/test", %{
        "exit_code" => 0,
        "passed" => true,
        "stdout_excerpt" => "alpha-ok",
        "stderr_excerpt" => "",
        "stdout_truncated" => false,
        "stderr_truncated" => false,
        "stdout_sha256" => String.duplicate("a", 64),
        "stderr_sha256" => String.duplicate("b", 64)
      })

    beta =
      Core.classify_app_test_result("apps/beta/test", %{
        "exit_code" => 1,
        "passed" => false,
        "stdout_excerpt" => "beta-fail",
        "stderr_excerpt" => "err",
        "stdout_truncated" => false,
        "stderr_truncated" => false,
        "stdout_sha256" => String.duplicate("c", 64),
        "stderr_sha256" => String.duplicate("d", 64)
      })

    aggregated = Core.aggregate_test_check([alpha, beta])

    refute aggregated["passed"]
    assert aggregated["reason"] == "tests_failed"
    assert aggregated["exit_code"] == 1
    assert aggregated["status"] == "completed"
    assert String.contains?(aggregated["stdout_excerpt"], "[apps/alpha/test]")
    assert String.contains?(aggregated["stdout_excerpt"], "[apps/beta/test]")
    assert String.contains?(aggregated["stdout_excerpt"], "beta-fail")
    assert byte_size(aggregated["stdout_excerpt"]) <= Core.max_aggregate_excerpt()
    refute aggregated["stdout_truncated"]

    expected_stdout_hash =
      :crypto.hash(
        :sha256,
        "apps/alpha/test\n" <>
          String.duplicate("a", 64) <>
          "\n" <>
          "apps/beta/test\n" <> String.duplicate("c", 64)
      )
      |> Base.encode16(case: :lower)

    assert aggregated["stdout_sha256"] == expected_stdout_hash

    expected_stderr_hash =
      :crypto.hash(
        :sha256,
        "apps/alpha/test\n" <>
          String.duplicate("b", 64) <>
          "\n" <>
          "apps/beta/test\n" <> String.duplicate("d", 64)
      )
      |> Base.encode16(case: :lower)

    assert aggregated["stderr_sha256"] == expected_stderr_hash

    # Deterministic: same inputs → same aggregate
    assert Core.aggregate_test_check([alpha, beta]) == aggregated

    # Over-budget combined excerpts are re-bounded independent of app count;
    # per-process hashes still cover every completed path.
    huge_alpha = %{alpha | stdout_excerpt: String.duplicate("A", 1_500), stdout_truncated: true}
    huge_beta = %{beta | stdout_excerpt: String.duplicate("B", 1_500)}
    truncated = Core.aggregate_test_check([huge_alpha, huge_beta])
    assert byte_size(truncated["stdout_excerpt"]) <= Core.max_aggregate_excerpt()
    assert truncated["stdout_truncated"] == true
    assert truncated["stdout_sha256"] == expected_stdout_hash
    assert String.contains?(truncated["stdout_excerpt"], "...[omitted]...")
    assert String.valid?(truncated["stdout_excerpt"])
    assert {:ok, _} = Jason.encode(truncated)

    exhausted = Core.budget_exhausted_result("apps/gamma/test")
    timed_out = Core.aggregate_test_check([alpha, exhausted])
    refute timed_out["passed"]
    assert timed_out["reason"] == "tests_timed_out"
    assert String.contains?(timed_out["stdout_excerpt"], "apps/gamma/test")
    assert String.contains?(timed_out["stdout_excerpt"], "budget exhausted")
    # Earlier successful evidence preserved.
    assert String.contains?(timed_out["stdout_excerpt"], "alpha-ok")

    all_pass = Core.aggregate_test_check([alpha])
    assert all_pass["passed"]
    assert all_pass["reason"] == nil
    assert all_pass["exit_code"] == 0

    assert Core.aggregate_test_check([])["reason"] == "no_existing_test_dirs"
    assert Core.aggregate_test_check([])["passed"]
  end

  test "downstream selection is unchanged by per-app test aggregation helpers" do
    assert {:ok, graph} =
             Core.build_graph([
               %{dir: "alpha", app: "alpha", deps: []},
               %{dir: "beta", app: "beta", deps: ["alpha"]},
               %{dir: "gamma", app: "gamma", deps: ["beta"]}
             ])

    assert {:ok, selection} = Core.select(["apps/alpha/lib/alpha.ex"], graph)
    assert selection.affected_apps == ["alpha", "beta", "gamma"]
    assert selection.test_paths == ["apps/alpha/test", "apps/beta/test", "apps/gamma/test"]
  end

  test "execution_app_order enforces direct-first ordering and preserves full affected inventory" do
    assert {:ok, order} = Core.execution_app_order(["beta", "alpha"], ["gamma", "beta", "alpha"])
    assert order.direct == ["alpha", "beta"]
    assert order.downstream == ["gamma"]
    assert order.ordered == ["alpha", "beta", "gamma"]

    assert {:ok, same_order} = Core.execution_app_order([], ["alpha", "beta"])
    assert same_order.direct == []
    assert same_order.downstream == ["alpha", "beta"]
    assert same_order.ordered == ["alpha", "beta"]
  end

  test "normalize_expanded_test_files reorders normalized inventory by direct-first app order" do
    files = [
      "apps/arbor_actions/test/alpha_test.exs",
      "apps/arbor_security/test/zebra_test.exs",
      "apps/arbor_actions/test/a_test.exs",
      "apps/arbor_security/test/alpha_test.exs"
    ]

    assert {:ok,
            [
              "apps/arbor_security/test/alpha_test.exs",
              "apps/arbor_security/test/zebra_test.exs",
              "apps/arbor_actions/test/a_test.exs",
              "apps/arbor_actions/test/alpha_test.exs"
            ]} =
             Core.normalize_expanded_test_files(files, ["arbor_security", "arbor_actions"])

    assert {:error, {:test_file_outside_app_order, "apps/arbor_security/test/alpha_test.exs"}} =
             Core.normalize_expanded_test_files(files, ["arbor_actions"])

    assert {:error, :invalid_app_order_input} =
             Core.normalize_expanded_test_files(files, ["arbor_actions", "arbor_actions"])
  end

  test "partition_test_batches respects explicit ordered app execution tiers" do
    files = [
      "apps/beta/test/b_test.exs",
      "apps/alpha/test/a_test.exs",
      "apps/beta/test/b2_test.exs",
      "apps/gamma/test/c_test.exs",
      "apps/alpha/test/a2_test.exs"
    ]

    # Ordered app contract puts alpha upstream before beta before gamma.
    assert {:ok, [alpha_batch, beta_batch, gamma_batch]} =
             Core.partition_test_batches(files, ["alpha", "beta", "gamma"])

    assert alpha_batch.paths == ["apps/alpha/test/a2_test.exs", "apps/alpha/test/a_test.exs"]
    assert beta_batch.paths == ["apps/beta/test/b2_test.exs", "apps/beta/test/b_test.exs"]
    assert gamma_batch.paths == ["apps/gamma/test/c_test.exs"]

    assert alpha_batch.index == 1
    assert beta_batch.index == 2
    assert gamma_batch.index == 3
    assert Enum.map([alpha_batch, beta_batch, gamma_batch], & &1.count) == [2, 2, 1]
  end

  test "validation enforces app-group contiguity for direct-first and rejects re-entry" do
    assert {:error, {:invalid_test_step_input, _}} =
             Core.next_test_step(
               10_000,
               [
                 signed_batch(["apps/arbor_actions/test/actions_a_test.exs"], 1, 3),
                 signed_batch(["apps/arbor_security/test/security_a_test.exs"], 2, 3),
                 signed_batch(["apps/arbor_actions/test/actions_b_test.exs"], 3, 3)
               ],
               10_000
             )

    assert {:ok, [security_batch, actions_batch]} =
             Core.partition_test_batches(
               [
                 "apps/arbor_security/test/security_a_test.exs",
                 "apps/arbor_actions/test/actions_a_test.exs"
               ],
               ["arbor_security", "arbor_actions"]
             )

    assert security_batch.paths == ["apps/arbor_security/test/security_a_test.exs"]
    assert actions_batch.paths == ["apps/arbor_actions/test/actions_a_test.exs"]
  end

  @tag timeout: 15_000
  test "failure-aware excerpt centers the first ExUnit failure block under multi-KB noise" do
    # Regression: under head/tail-only windowing, a multi-KB ExUnit stream
    # whose only failure block sits in the middle discarded the entire
    # diagnostic — the resumed worker saw only seed output and the final
    # "N tests, M failures" count, and had to rerun the suite to find the
    # actual assertion. The failure-aware excerpt centers the byte budget
    # on the first stable diagnostic anchor.
    head_context =
      "Running tests via mix...\n" <>
        "Excluding tags: [:skip]\n" <>
        "Including tags: [:focus]\n" <>
        "Seed: 987654321\n" <>
        "Max cases: 16\n"

    passing_before =
      Enum.map_join(1..300, fn i -> ". test passing line #{i} ok\n" end)

    failure_block =
      "\n\n" <>
        "  1) test important widget computes correct total (MyApp.WidgetsTest)\n" <>
        "     apps/my_app/test/widgets_test.exs:42:1\n" <>
        "     code: assert Widget.total(:a, :b) == 42\n" <>
        "     lhs:  41\n" <>
        "     rhs:  42\n" <>
        "     stacktrace:\n" <>
        "       apps/my_app/lib/widgets.ex:88: MyApp.Widgets.total/2\n" <>
        "       (elixir 1.19) lib/code.ex:430: Code.require_file/2\n"

    passing_after =
      Enum.map_join(1..200, fn i -> ". test trailing pass #{i} ok\n" end)

    summary = "\n\n312 tests, 1 failure, 5 skipped\n"

    raw = head_context <> passing_before <> failure_block <> passing_after <> summary

    # Sanity: stream well over the 2 KB excerpt budget, and the failure
    # anchor sits well outside both the old head and tail halves.
    assert byte_size(raw) > Core.max_output_excerpt_bytes() * 5

    {anchor_offset, _} = :binary.match(raw, "  1) test important widget")

    old_half = div(Core.max_output_excerpt_bytes() - 17, 2)
    assert anchor_offset > old_half
    assert anchor_offset < byte_size(raw) - old_half

    feedback =
      Core.feedback_from_result(%{
        exit_code: 1,
        stdout: raw,
        stderr: ""
      })

    excerpt = feedback["stdout_excerpt"]

    # Exit code remains the sole pass/fail authority.
    assert feedback["exit_code"] == 1
    refute feedback["passed"]
    assert feedback["stdout_truncated"]

    # Raw hash covers the complete original bytes regardless of excerpt choice.
    assert feedback["stdout_sha256"] ==
             :crypto.hash(:sha256, raw) |> Base.encode16(case: :lower)

    # Head window preserves ExUnit seed/concurrency context.
    assert String.contains?(excerpt, "Seed: 987654321")
    assert String.contains?(excerpt, "Max cases: 16")

    # Middle window preserves the first numbered failure block and its
    # assertion details — these were the bytes lost under head/tail-only.
    assert String.contains?(excerpt, "1) test important widget computes correct total")
    assert String.contains?(excerpt, "MyApp.WidgetsTest")
    assert String.contains?(excerpt, "Widget.total(:a, :b) == 42")
    assert String.contains?(excerpt, "lhs:  41")
    assert String.contains?(excerpt, "rhs:  42")
    assert String.contains?(excerpt, "apps/my_app/lib/widgets.ex:88")

    # Tail window preserves the final summary line.
    assert String.contains?(excerpt, "312 tests, 1 failure, 5 skipped")

    # Omission markers between non-contiguous segments.
    assert String.contains?(excerpt, "...[omitted]...")

    # Valid UTF-8, JSON-safe, exact byte bound.
    assert String.valid?(excerpt)
    assert byte_size(excerpt) <= Core.max_output_excerpt_bytes()
    assert {:ok, _} = Jason.encode(%{"body" => excerpt})
  end

  test "compilation-error and uncaught-exception anchors are also centered" do
    # Mix compilation banner is a recognized anchor.
    raw_compile =
      "Compiling apps/foo/lib/foo.ex...\n" <>
        String.duplicate("noise compile line\n", 300) <>
        "== Compilation error in file apps/foo/lib/foo.ex ==\n" <>
        "    ** (CompileError) apps/foo/lib/foo.ex:12: undefined function do_thing/0\n" <>
        String.duplicate("trailing noise compile line\n", 200) <>
        "\n\n** (Mix) Compile error\n"

    fb_compile = Core.feedback_from_result(%{exit_code: 1, stdout: raw_compile, stderr: ""})

    assert fb_compile["stdout_truncated"]
    assert String.contains?(fb_compile["stdout_excerpt"], "== Compilation error")
    assert String.contains?(fb_compile["stdout_excerpt"], "CompileError")
    assert String.contains?(fb_compile["stdout_excerpt"], "do_thing/0")

    # Uncaught exception heading is a recognized anchor.
    raw_exc =
      "Starting task...\n" <>
        String.duplicate("noise exc line\n", 300) <>
        "** (RuntimeError) boom widget failed unexpectedly\n" <>
        "    (foo 0.1.0) lib/foo/runtime.ex:7: Foo.Runtime.run/1\n" <>
        String.duplicate("trailing noise exc line\n", 200)

    fb_exc = Core.feedback_from_result(%{exit_code: 1, stdout: raw_exc, stderr: ""})

    assert fb_exc["stdout_truncated"]
    assert String.contains?(fb_exc["stdout_excerpt"], "** (RuntimeError) boom widget failed")
    assert String.contains?(fb_exc["stdout_excerpt"], "Foo.Runtime.run/1")

    for fb <- [fb_compile, fb_exc] do
      assert String.valid?(fb["stdout_excerpt"])
      assert byte_size(fb["stdout_excerpt"]) <= Core.max_output_excerpt_bytes()
    end
  end

  test "no diagnostic anchor falls back to the established head/tail window" do
    # Large failure output without a stable anchor must still be bounded and
    # use the original head/tail behavior; the failure-aware path does not
    # invent diagnostics from localized prose.
    raw =
      "HEAD-LINE-START\n" <>
        String.duplicate("noise line without anchor marker\n", 400) <>
        "TAIL-LINE-END\n"

    assert byte_size(raw) > Core.max_output_excerpt_bytes()

    feedback =
      Core.feedback_from_result(%{
        exit_code: 1,
        stdout: raw,
        stderr: ""
      })

    excerpt = feedback["stdout_excerpt"]

    assert feedback["stdout_truncated"]
    assert String.contains?(excerpt, "HEAD-LINE-START")
    assert String.contains?(excerpt, "TAIL-LINE-END")
    assert String.contains?(excerpt, "...[omitted]...")
    refute String.contains?(excerpt, "1) test")
    assert String.valid?(excerpt)
    assert byte_size(excerpt) <= Core.max_output_excerpt_bytes()
  end

  test "aggregate_test_check preserves a failed child diagnostic under successful sibling noise" do
    # Many large successful siblings before and after a small failed child
    # would crowd the failure out of a uniform head/tail window. The
    # failure-aware aggregate centers the byte budget on the failed child's
    # diagnostic so the resumed worker sees it without rerunning the suite.
    success_body = String.duplicate("pass line ok\n", 200)

    misleading_success_body =
      String.duplicate("expected fixture output\n", 30) <>
        "** (RuntimeError) expected exception fixture from a passing test\n" <>
        String.duplicate("pass line after fixture\n", 120)

    failed_body =
      "  1) test important feature works (MyApp.FeatureTest)\n" <>
        "     apps/my_app/test/feature_test.exs:7:1\n" <>
        "     code: assert Feature.run() == :ok\n" <>
        "     lhs:  :error\n" <>
        "     rhs:  :ok\n" <>
        "     stacktrace:\n" <>
        "       apps/my_app/lib/feature.ex:30: MyApp.Feature.run/0\n"

    success_a =
      Core.classify_app_test_result("apps/alpha/test", %{
        "exit_code" => 0,
        "passed" => true,
        "stdout_excerpt" => misleading_success_body,
        "stderr_excerpt" => "",
        "stdout_truncated" => false,
        "stderr_truncated" => false,
        "stdout_sha256" => String.duplicate("a", 64),
        "stderr_sha256" => String.duplicate("b", 64)
      })

    success_b =
      Core.classify_app_test_result("apps/beta/test", %{
        "exit_code" => 0,
        "passed" => true,
        "stdout_excerpt" => success_body,
        "stderr_excerpt" => "",
        "stdout_truncated" => false,
        "stderr_truncated" => false,
        "stdout_sha256" => String.duplicate("c", 64),
        "stderr_sha256" => String.duplicate("d", 64)
      })

    failed =
      Core.classify_app_test_result("apps/gamma/test", %{
        "exit_code" => 1,
        "passed" => false,
        "stdout_excerpt" => failed_body,
        "stderr_excerpt" => "",
        "stdout_truncated" => false,
        "stderr_truncated" => false,
        "stdout_sha256" => String.duplicate("e", 64),
        "stderr_sha256" => String.duplicate("f", 64)
      })

    aggregated = Core.aggregate_test_check([success_a, failed, success_b])

    refute aggregated["passed"]
    assert aggregated["reason"] == "tests_failed"
    assert aggregated["exit_code"] == 1

    excerpt = aggregated["stdout_excerpt"]

    # Deterministic batch label retained.
    assert String.contains?(excerpt, "[apps/gamma/test]")

    # Failed child's diagnostic survives under successful-sibling noise.
    assert String.contains?(excerpt, "1) test important feature works")
    assert String.contains?(excerpt, "Feature.run() == :ok")
    assert String.contains?(excerpt, "apps/my_app/lib/feature.ex:30")
    refute String.contains?(excerpt, "expected exception fixture from a passing test")

    # Aggregate byte ceiling, UTF-8 safety, and omission markers preserved.
    assert byte_size(excerpt) <= Core.max_aggregate_excerpt()
    assert String.valid?(excerpt)
    assert aggregated["stdout_truncated"]
    assert String.contains?(excerpt, "...[omitted]...")
    assert {:ok, _} = Jason.encode(aggregated)
  end

  test "app root boundary: full runtime batch cannot absorb next app's first file" do
    max = Core.max_test_batch_files()

    alpha_files =
      for i <- 1..max,
          do: "apps/alpha/test/f#{String.pad_leading(Integer.to_string(i), 4, "0")}_test.exs"

    all_files = alpha_files ++ ["apps/beta/test/first_test.exs"]

    assert {:ok, batches} = Core.partition_test_batches(all_files)
    assert length(batches) == 2
    alpha_batch = List.first(batches)
    beta_batch = List.last(batches)
    assert alpha_batch.count == max
    assert alpha_batch.paths == alpha_files
    assert alpha_batch.index == 1
    assert alpha_batch.total == 2
    assert beta_batch.count == 1
    assert beta_batch.paths == ["apps/beta/test/first_test.exs"]
    assert beta_batch.index == 2
    assert beta_batch.total == 2
    assert Enum.flat_map(batches, & &1.paths) == all_files
  end

  test "app root boundary: small adjacent app inventories produce separate batches" do
    files = [
      "apps/alpha/test/a_test.exs",
      "apps/beta/test/b_test.exs",
      "apps/gamma/test/c_test.exs"
    ]

    assert {:ok, batches} = Core.partition_test_batches(files)
    assert length(batches) == 3
    assert Enum.map(batches, & &1.count) == [1, 1, 1]

    assert Enum.map(batches, & &1.paths) == [
             ["apps/alpha/test/a_test.exs"],
             ["apps/beta/test/b_test.exs"],
             ["apps/gamma/test/c_test.exs"]
           ]

    for batch <- batches, do: assert(batch.index <= batch.total)
    total = List.first(batches).total
    for batch <- batches, do: assert(batch.total == total)
    assert total == 3
  end

  test "app root boundary: no loss, duplication, or reordering across batches" do
    alpha = for i <- 1..8, do: "apps/alpha/test/a#{i}_test.exs"
    beta = for i <- 1..12, do: "apps/beta/test/b#{i}_test.exs"
    gamma = for i <- 1..3, do: "apps/gamma/test/g#{i}_test.exs"
    all = (alpha ++ beta ++ gamma) |> Enum.sort()

    assert {:ok, batches} = Core.partition_test_batches(all)
    all_paths = Enum.flat_map(batches, & &1.paths)
    assert all_paths == all
    assert length(all_paths) == length(all)
    assert length(Enum.uniq(all_paths)) == length(all_paths)
  end

  test "app root boundary: byte and count packing still works within one root" do
    alpha_heavy =
      for i <- 1..40,
          do: "apps/alpha/test/heavy#{String.pad_leading(Integer.to_string(i), 3, "0")}_test.exs"

    assert {:ok, batches} = Core.partition_test_batches(alpha_heavy)

    expected_batch_count =
      div(length(alpha_heavy) + Core.max_test_batch_files() - 1, Core.max_test_batch_files())

    assert length(batches) == expected_batch_count
    all_paths = Enum.flat_map(batches, & &1.paths)
    assert all_paths == alpha_heavy

    for batch <- batches do
      assert batch.count == length(batch.paths)
      assert batch.count <= Core.max_test_batch_files()
      arg_bytes = Enum.reduce(batch.paths, 0, fn p, acc -> acc + byte_size(p) + 1 end)
      assert arg_bytes <= Core.max_test_batch_arg_bytes()
    end
  end

  test "app root boundary: forged cross-root remaining batch is rejected" do
    alpha_files = for i <- 1..3, do: "apps/alpha/test/a#{i}_test.exs"
    assert {:ok, batches} = Core.partition_test_batches(alpha_files)
    assert length(batches) == 1
    [real] = batches

    forged_cross_root = %{
      real
      | paths: real.paths ++ ["apps/beta/test/evil_test.exs"],
        count: length(real.paths) + 1
    }

    material = Enum.join(forged_cross_root.paths, <<0>>)

    forged_cross_root = %{
      forged_cross_root
      | inventory_sha256: :crypto.hash(:sha256, material) |> Base.encode16(case: :lower)
    }

    forged_cross_root = %{
      forged_cross_root
      | label: "batch-1-of-1-n#{forged_cross_root.count}-#{forged_cross_root.inventory_sha256}"
    }

    assert {:error, {:invalid_test_step_input, _}} =
             Core.next_test_step(10_000, [forged_cross_root], 10_000)

    forged_split = [
      signed_batch(["apps/alpha/test/a1_test.exs", "apps/alpha/test/a2_test.exs"], 1, 2),
      signed_batch(["apps/alpha/test/a3_test.exs", "apps/beta/test/evil_test.exs"], 2, 2)
    ]

    assert {:error, {:invalid_test_step_input, _}} =
             Core.next_test_step(10_000, forged_split, 10_000)
  end

  test "many-batch plan whose ceiling product exceeds residual still admits" do
    files = [
      "apps/alpha/test/a_test.exs",
      "apps/alpha/test/b_test.exs",
      "apps/beta/test/c_test.exs"
    ]

    assert {:ok, batches} = Core.partition_test_batches(files)
    # 2 batches * 5_000 ceiling = 10_000 > available 5_000, but residual > 0.
    assert :ok = Core.admit_test_batches(batches, 5_000, 5_000)
  end

  test "zero residual before first child binds structural unstarted inventory" do
    files = [
      "apps/alpha/test/a_test.exs",
      "apps/alpha/test/b_test.exs",
      "apps/beta/test/c_test.exs"
    ]

    assert {:ok, batches} = Core.partition_test_batches(files)
    assert {:capacity_exceeded, check} = Core.admit_test_batches(batches, 0, 1_000)

    assert check["reason"] == "validation_capacity_exceeded"
    handoff = check["capacity_handoff"]
    assert handoff["schema_version"] == 3
    assert handoff["phase"] == "structural"
    assert handoff["available_budget_ms"] == 0
    assert handoff["interrupted_batch"] == nil
    refute Map.has_key?(handoff, "required_budget_ms")
    assert handoff["completed_batch_count"] == 0
    assert handoff["completed_file_count"] == 0
    assert handoff["unstarted_batch_count"] == length(batches)
    assert handoff["unstarted_file_count"] == length(files)
    assert Enum.all?(handoff["unstarted_batches"], &(not Map.has_key?(&1, "paths")))
    assert handoff["per_batch_budget_ms"] == 1_000

    assert Arbor.Contracts.Coding.ValidationCapacityHandoff.valid?(handoff)
    assert {:ok, _} = Jason.encode(check)
  end

  test "capacity_handoff rejects positive residual and binds runtime suffix or interrupted batch" do
    # Cross-app roots force multiple batches so a completed prefix leaves a suffix.
    files = [
      "apps/alpha/test/a1_test.exs",
      "apps/beta/test/b1_test.exs",
      "apps/gamma/test/g1_test.exs"
    ]

    assert {:ok, batches} = Core.partition_test_batches(files)
    assert length(batches) >= 2
    [first | rest] = batches

    assert {:error, :invalid_capacity_handoff} =
             Core.capacity_handoff(:runtime, 1, 1_000, [first], nil, rest)

    assert {:ok, check} = Core.capacity_handoff(:runtime, 0, 1_000, [first], nil, rest)
    handoff = check["capacity_handoff"]
    assert handoff["schema_version"] == 3
    assert handoff["phase"] == "runtime"
    assert handoff["available_budget_ms"] == 0
    assert handoff["interrupted_batch"] == nil
    assert handoff["completed_batch_count"] == 1
    assert handoff["unstarted_batch_count"] == length(rest)
    refute Map.has_key?(handoff, "required_budget_ms")
    assert Arbor.Contracts.Coding.ValidationCapacityHandoff.valid?(handoff)

    assert {:ok, interrupted_check} =
             Core.capacity_handoff(:runtime, 0, 1_000, [], first, rest)

    interrupted = interrupted_check["capacity_handoff"]
    assert interrupted["interrupted_batch"]["index"] == first.index
    assert interrupted["unstarted_batch_count"] == length(rest)
    refute Map.has_key?(interrupted["interrupted_batch"], "paths")
    assert Arbor.Contracts.Coding.ValidationCapacityHandoff.valid?(interrupted)

    last = List.last(batches)
    completed = Enum.drop(batches, -1)

    assert {:ok, final_check} =
             Core.capacity_handoff(:runtime, 0, 1_000, completed, last, [])

    final = final_check["capacity_handoff"]
    assert final["interrupted_batch"]["index"] == last.index
    assert final["unstarted_batches"] == []
    assert final["unstarted_batch_count"] == 0
    assert Arbor.Contracts.Coding.ValidationCapacityHandoff.valid?(final)
  end

  test "whole-stage max is three intensive children plus aggregate test-stage max" do
    assert Core.maximum_stage_timeout() ==
             3 * Core.maximum_timeout() + Core.maximum_test_stage_timeout()

    assert Arbor.Actions.Host.CrossApp.cross_app_maximum_stage_timeout_ms() ==
             Core.maximum_stage_timeout()

    assert Arbor.Actions.Host.CrossApp.cross_app_maximum_test_stage_timeout_ms() ==
             Core.maximum_test_stage_timeout()
  end

  test "aggregate_deadline_interrupted? requires runner timeout, residual, and strict budget" do
    assert Core.aggregate_deadline_interrupted?(true, 0, 500, 1_000)
    assert Core.aggregate_deadline_interrupted?(true, -1, 999, 1_000)
    refute Core.aggregate_deadline_interrupted?(true, 0, 1_000, 1_000)
    refute Core.aggregate_deadline_interrupted?(false, 0, 500, 1_000)
    refute Core.aggregate_deadline_interrupted?(true, 1, 500, 1_000)

    reserve = MixAction.postflight_tree_binding_reserve_ms()
    operation_timeout = reserve * 2
    reduced_budget = reserve + 30_000

    assert Core.aggregate_deadline_interrupted?(
             true,
             1,
             reduced_budget,
             operation_timeout,
             reserve
           )

    assert Core.aggregate_deadline_interrupted?(
             true,
             reserve,
             reduced_budget,
             operation_timeout,
             reserve
           )

    refute Core.aggregate_deadline_interrupted?(
             true,
             reserve + 1,
             reduced_budget,
             operation_timeout,
             reserve
           )

    refute Core.aggregate_deadline_interrupted?(
             true,
             reserve,
             operation_timeout,
             operation_timeout,
             reserve
           )
  end

  test "prelaunch_probe_timeout_capacity? converts only closed probe timeout after residual exhaustion" do
    assert Core.prelaunch_probe_timeout_capacity?(:probe_timeout, 0)
    assert Core.prelaunch_probe_timeout_capacity?(:probe_timeout, -1)
    refute Core.prelaunch_probe_timeout_capacity?(:probe_timeout, 1)

    assert Core.prelaunch_probe_timeout_capacity?(":probe_timeout", 0)
    refute Core.prelaunch_probe_timeout_capacity?(":probe_timeout", 1)

    refute Core.prelaunch_probe_timeout_capacity?(:probe_failed, 0)
    refute Core.prelaunch_probe_timeout_capacity?(:probe_nonzero_exit, 0)
    refute Core.prelaunch_probe_timeout_capacity?(:probe_cancelled, 0)
    refute Core.prelaunch_probe_timeout_capacity?(:probe_command_failed, 0)
    refute Core.prelaunch_probe_timeout_capacity?(:operation_deadline_exceeded, 0)
    refute Core.prelaunch_probe_timeout_capacity?(:deadline_exhausted, 0)
    refute Core.prelaunch_probe_timeout_capacity?("probe_timeout", 0)

    refute Core.prelaunch_probe_timeout_capacity?(
             {:test_execution_failed, "x", :probe_timeout},
             0
           )

    refute Core.prelaunch_probe_timeout_capacity?(:probe_timeout, "0")
  end

  test "malformed batch plan fails closed at admission" do
    assert {:error, :invalid_test_batch_plan} =
             Core.admit_test_batches([%{not: :a_batch}], 10_000, 1_000)
  end

  test "Mix postflight reserve is a trusted launch floor for residual capacity" do
    reserve = MixAction.postflight_tree_binding_reserve_ms()
    op = reserve * 2
    assert Core.residual_allows_mix_launch?(reserve + 1, op, reserve)
    assert Core.residual_allows_mix_launch?(op, reserve + 1, reserve)
    refute Core.residual_allows_mix_launch?(reserve, op, reserve)
    refute Core.residual_allows_mix_launch?(1, op, reserve)
    refute Core.residual_allows_mix_launch?(0, op, reserve)
    refute Core.residual_allows_mix_launch?(-1, op, reserve)
    refute Core.residual_allows_mix_launch?(reserve + 1, op, -1)
    refute Core.residual_allows_mix_launch?("1", op, reserve)
    # Mix spawn timeout is min(op, remaining); a low op ceiling cannot launch.
    refute Core.residual_allows_mix_launch?(op, 5_000, reserve)
    refute Core.residual_allows_mix_launch?(op, reserve, reserve)

    files =
      for i <- 1..(Core.max_test_batch_files() + 1) do
        "apps/alpha/test/a#{String.pad_leading(Integer.to_string(i), 2, "0")}_test.exs"
      end

    assert {:ok, [original, suffix] = batches} = Core.partition_test_batches(files)
    op = reserve * 2
    reduced = reserve + 30_000

    assert {:capacity_exceeded, exact_reserve} =
             Core.admit_test_batches(batches, reserve, op, reserve)

    assert exact_reserve["reason"] == "validation_capacity_exceeded"
    assert exact_reserve["capacity_handoff"]["phase"] == "structural"
    refute Map.has_key?(exact_reserve["capacity_handoff"], "required_budget_ms")

    assert {:capacity_exceeded, interior} =
             Core.admit_test_batches(batches, 1, op, reserve)

    assert interior["capacity_handoff"]["phase"] == "structural"
    assert :ok = Core.admit_test_batches(batches, reserve + 1, op, reserve)

    assert {:capacity_exceeded, low_op} =
             Core.admit_test_batches(batches, op, 5_000, reserve)

    assert low_op["capacity_handoff"]["phase"] == "structural"
    refute Map.has_key?(low_op["capacity_handoff"], "required_budget_ms")

    assert {:capacity_exceeded, equal_reserve_op} =
             Core.admit_test_batches(batches, op, reserve, reserve)

    assert equal_reserve_op["capacity_handoff"]["phase"] == "structural"

    assert {:timeout, ^original, [^suffix]} =
             Core.next_test_step(reserve, batches, op, reserve)

    assert {:run, ^original, ^reduced, [^suffix]} =
             Core.next_test_step(reduced, batches, op, reserve)

    assert {:timeout, ^original, [^suffix]} =
             Core.next_test_step(op, batches, 5_000, reserve)

    assert {:ok, execution} = Core.new_test_execution(batches, op, reserve)
    assert execution.postflight_reserve_ms == reserve

    assert {:capacity, [], nil, [^original, ^suffix]} =
             Core.next_test_execution_step(execution, reserve)

    assert {:ok, low_op_execution} = Core.new_test_execution(batches, 5_000, reserve)

    assert {:capacity, [], nil, [^original, ^suffix]} =
             Core.next_test_execution_step(low_op_execution, op)

    assert {:capacity, [], nil, [^original, ^suffix]} =
             Core.record_test_execution_prelaunch_error(
               low_op_execution,
               :operation_deadline_exceeded,
               op
             )

    assert {:run, root, ^reduced} = Core.next_test_execution_step(execution, reduced)
    assert root.paths == original.paths
    assert reduced == min(op, reduced)

    assert {:capacity, [], ^original, [^suffix]} =
             Core.record_test_execution_attempt(
               execution,
               root,
               test_feedback(nil, "reduced-budget timeout"),
               true,
               reduced,
               reserve
             )

    assert {:capacity, [], ^original, [^suffix]} =
             Core.record_test_execution_attempt(
               execution,
               root,
               test_feedback(nil, "reduced-budget timeout"),
               true,
               reduced,
               1
             )

    assert {:continue, refined} =
             Core.record_test_execution_attempt(
               execution,
               root,
               test_feedback(nil, "reduced-budget timeout"),
               true,
               reduced,
               reserve + 1
             )

    assert {:run, _left, _} = Core.next_test_execution_step(refined, reserve + 1)

    assert {:ok, equal_execution} = Core.new_test_execution(batches, reduced, reserve)

    assert {:run, equal_root, ^reduced} =
             Core.next_test_execution_step(equal_execution, reduced)

    assert {:continue, equal_split} =
             Core.record_test_execution_attempt(
               equal_execution,
               equal_root,
               test_feedback(nil, "equal-ceiling leftover"),
               true,
               reduced,
               reserve
             )

    assert {:capacity, [], ^original, [^suffix]} =
             Core.next_test_execution_step(equal_split, reserve)

    {:ok, equal_frontier} = Core.compact_refinement_frontier(equal_split)
    assert equal_frontier["pending_positions"] == ["rootL", "rootR"]
    refute hd(equal_split.work_queue).position == "root"

    assert {:continue, _equal_refined} =
             Core.record_test_execution_attempt(
               equal_execution,
               equal_root,
               test_feedback(nil, "equal-ceiling executable leftover"),
               true,
               reduced,
               reserve + 1
             )

    assert {:ok, [singleton]} =
             Core.partition_test_batches(["apps/alpha/test/only_test.exs"])

    assert {:ok, singleton_execution} = Core.new_test_execution([singleton], op, reserve)

    assert {:run, singleton_attempt, ^reduced} =
             Core.next_test_execution_step(singleton_execution, reduced)

    assert {:capacity, [], ^singleton, []} =
             Core.record_test_execution_attempt(
               singleton_execution,
               singleton_attempt,
               test_feedback(nil, "singleton reduced-budget"),
               true,
               reduced,
               reserve
             )

    assert {:ok, singleton_equal} = Core.new_test_execution([singleton], reduced, reserve)

    assert {:run, singleton_equal_attempt, ^reduced} =
             Core.next_test_execution_step(singleton_equal, reduced)

    assert {:terminal, singleton_equal_timeout} =
             Core.record_test_execution_attempt(
               singleton_equal,
               singleton_equal_attempt,
               test_feedback(nil, "singleton equal-ceiling"),
               true,
               reduced,
               reserve
             )

    assert singleton_equal_timeout["reason"] == "tests_timed_out"

    assert {:terminal, failed} =
             Core.record_test_execution_attempt(
               execution,
               root,
               test_feedback(1, "assertion failed"),
               false,
               reduced,
               reserve
             )

    assert failed["reason"] == "tests_failed"
    refute failed["reason"] == "tests_timed_out"
    refute Map.has_key?(failed, "capacity_handoff")

    assert {:continue, passing} =
             Core.record_test_execution_attempt(
               execution,
               root,
               test_feedback(0, "root pass"),
               false,
               reduced,
               reserve
             )

    assert {:capacity, [^original], nil, [^suffix]} =
             Core.next_test_execution_step(passing, reserve)

    assert passing.completed_originals == [original]

    assert {:capacity, [], nil, [^original, ^suffix]} =
             Core.record_test_execution_prelaunch_error(
               execution,
               :operation_deadline_exceeded,
               reserve
             )

    assert {:capacity, [], nil, [^original, ^suffix]} =
             Core.record_test_execution_prelaunch_error(
               execution,
               ":operation_deadline_exceeded",
               reserve
             )

    assert {:capacity, [], nil, [^original, ^suffix]} =
             Core.record_test_execution_prelaunch_error(execution, :probe_timeout, reserve)

    assert {:execution_error, {:test_execution_failed, _, :probe_failed}} =
             Core.record_test_execution_prelaunch_error(execution, :probe_failed, reserve)

    assert {:execution_error, {:test_execution_failed, _, :probe_timeout}} =
             Core.record_test_execution_prelaunch_error(
               execution,
               :probe_timeout,
               reserve + 1
             )

    assert {:error, :invalid_test_batch_plan} = Core.new_test_execution(batches, op, -1)

    assert {:error, :invalid_refinement_state} =
             Core.next_test_execution_step(Map.delete(execution, :postflight_reserve_ms), 1)

    assert {:error, :invalid_refinement_state} =
             Core.next_test_execution_step(%{execution | postflight_reserve_ms: -1}, 1)

    assert {:run, split_root, _} = Core.next_test_execution_step(execution, reserve + 1)

    assert {:continue, split_state} =
             Core.record_test_execution_attempt(
               execution,
               split_root,
               test_feedback(nil, "timeout to split"),
               true,
               reduced,
               reserve + 1
             )

    assert {:run, left, _} = Core.next_test_execution_step(split_state, reserve + 1)

    assert {:continue, after_left_leftover} =
             Core.record_test_execution_attempt(
               split_state,
               left,
               test_feedback(0, "left pass leftover reserve"),
               false,
               reduced,
               reserve
             )

    assert {:capacity, [], ^original, [^suffix]} =
             Core.next_test_execution_step(after_left_leftover, reserve)
  end

  defp singleton_app_files(count) when is_integer(count) and count > 0 do
    for i <- 1..count do
      app = "app#{String.pad_leading(Integer.to_string(i), 2, "0")}"
      "apps/#{app}/test/#{app}_test.exs"
    end
  end

  defp pass_admitted_originals(execution, count \\ :all) do
    pass_admitted_originals(execution, count, 20_000)
  end

  defp pass_admitted_originals(execution, 0, _remaining), do: execution

  defp pass_admitted_originals(execution, count, remaining) do
    case Core.next_test_execution_step(execution, remaining) do
      {:run, attempt, budget} ->
        {:continue, next} =
          Core.record_test_execution_attempt(
            execution,
            attempt,
            test_feedback(0, "ok"),
            false,
            budget,
            remaining - 1
          )

        next_count =
          case count do
            :all -> :all
            n -> n - 1
          end

        if next_count == 0,
          do: next,
          else: pass_admitted_originals(next, next_count, remaining - 1)

      _other ->
        execution
    end
  end

  defp test_feedback(exit_code, stdout) do
    %{
      "exit_code" => exit_code,
      "passed" => exit_code == 0,
      "stdout_excerpt" => stdout,
      "stderr_excerpt" => "",
      "stdout_truncated" => false,
      "stderr_truncated" => false,
      "stdout_sha256" => :crypto.hash(:sha256, stdout) |> Base.encode16(case: :lower),
      "stderr_sha256" => :crypto.hash(:sha256, "") |> Base.encode16(case: :lower)
    }
  end

  defp test_refined_attempt(original, position, paths) do
    count = length(paths)

    inventory_sha256 =
      paths
      |> Enum.join(<<0>>)
      |> then(&:crypto.hash(:sha256, &1))
      |> Base.encode16(case: :lower)

    %{
      label: "#{original.label}:refine-#{position}-n#{count}-#{inventory_sha256}",
      paths: paths,
      count: count,
      inventory_sha256: inventory_sha256,
      position: position,
      original_index: original.index
    }
  end

  defp signed_batch(paths, index, total) do
    digest =
      paths
      |> Enum.join(<<0>>)
      |> then(&:crypto.hash(:sha256, &1))
      |> Base.encode16(case: :lower)

    count = length(paths)

    %{
      label: "batch-#{index}-of-#{total}-n#{count}-#{digest}",
      paths: paths,
      index: index,
      total: total,
      count: count,
      inventory_sha256: digest
    }
  end
end
