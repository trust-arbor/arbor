defmodule Arbor.Actions.Coding.SecurityRegressionTest do
  alias Arbor.Actions.Host.Workspaces, as: HostWorkspaces

  use Arbor.Actions.ActionCase, async: false

  alias Arbor.Actions.Coding.SecurityRegression.Validate
  alias Arbor.Actions.Coding.ValidationResourceOwner
  alias Arbor.Actions.Council
  alias Arbor.Actions.Coding.Workspace
  alias Arbor.Actions.Coding.WorkspaceLeaseRegistry
  alias Arbor.Actions.Git
  alias Arbor.Common.SafePath

  @moduletag :slow

  setup_all do
    # Production Shell fails closed for spawn_capable until a streaming control
    # plane exists. These behavioral two-revision proofs need a trusted finite
    # Mix fixture executor (TestMixShell), same seam as Mix action tests.
    previous_shell_module = Application.get_env(:arbor_actions, :mix_shell_module)
    Application.put_env(:arbor_actions, :mix_shell_module, Arbor.Actions.TestMixShell)

    # SecurityRegression.Shell defaults to MixAction.run_mix/3, which resolves
    # the reviewed host wrapper from loaded BEAM ancestry. Contained validation
    # under an external MIX_BUILD_PATH correctly fails closed with
    # :mix_wrapper_unavailable before TestMixShell is reached. Install a
    # suite-default hermetic runner that still derives revision-private Mix env
    # and binds the committable tree, without calling resolve_mix_wrapper/0.
    previous_runner = Application.get_env(:arbor_actions, :security_regression_mix_runner)

    Application.put_env(
      :arbor_actions,
      :security_regression_mix_runner,
      &Arbor.Actions.SecurityRegressionTestMixRunner.run/3
    )

    on_exit(fn ->
      if is_nil(previous_shell_module) do
        Application.delete_env(:arbor_actions, :mix_shell_module)
      else
        Application.put_env(:arbor_actions, :mix_shell_module, previous_shell_module)
      end

      if is_nil(previous_runner) do
        Application.delete_env(:arbor_actions, :security_regression_mix_runner)
      else
        Application.put_env(:arbor_actions, :security_regression_mix_runner, previous_runner)
      end
    end)

    :ok
  end

  setup do
    Arbor.Actions.TestLinuxBaselineMaterializer.reset_seams()

    previous_clock = Application.get_env(:arbor_actions, :security_regression_monotonic_ms)

    on_exit(fn ->
      restore_env(:security_regression_monotonic_ms, previous_clock)
    end)

    :ok
  end

  test "security regression shell consumes configured mix runner; production default is Mix.run_mix/3",
       %{tmp_dir: tmp_dir} do
    # Production default is unchanged when the seam is unset.
    previous_runner = Application.get_env(:arbor_actions, :security_regression_mix_runner)

    try do
      Application.delete_env(:arbor_actions, :security_regression_mix_runner)

      default =
        Application.get_env(
          :arbor_actions,
          :security_regression_mix_runner,
          &Arbor.Actions.Mix.run_mix/3
        )

      assert default == (&Arbor.Actions.Mix.run_mix/3)
      assert is_function(default, 3)
    after
      if is_nil(previous_runner) do
        Application.delete_env(:arbor_actions, :security_regression_mix_runner)
      else
        Application.put_env(:arbor_actions, :security_regression_mix_runner, previous_runner)
      end
    end

    # Configured runner is the subprocess boundary SecurityRegression.Shell uses.
    parent = self()
    suite_runner = Application.get_env(:arbor_actions, :security_regression_mix_runner)

    Application.put_env(:arbor_actions, :security_regression_mix_runner, fn path, args, opts ->
      send(
        parent,
        {:security_regression_mix_runner,
         %{
           path: path,
           args: args,
           revision: Keyword.get(opts, :validation_revision),
           has_resource: is_map(Keyword.get(opts, :validation_resource)),
           mix_env: get_in(Keyword.get(opts, :env, %{}), ["MIX_ENV"])
         }}
      )

      {:error, :test_runner_invoked}
    end)

    try do
      fixture =
        leased_project(tmp_dir, "defmodule Tiny.Security do\n  def allow_guest?, do: true\nend\n")

      write_candidate_module(
        fixture,
        "defmodule Tiny.Security do\n  def allow_guest?, do: false\nend\n"
      )

      test_path = "test/runner_seam_test.exs"

      write_candidate_test(fixture, test_path, """
      defmodule Tiny.RunnerSeamTest do
        use ExUnit.Case
        test "guest remains denied", do: refute(Tiny.Security.allow_guest?())
      end
      """)

      assert {:ok, result} = Validate.run(attested_params(fixture, [test_path]), fixture.context)
      refute result.passed
      assert result.reason == "candidate_execution_failed"

      assert_receive {:security_regression_mix_runner, invocation}, 5_000
      assert invocation.has_resource
      assert invocation.revision == :candidate
      assert invocation.mix_env == "test"
      # Detached candidate snapshot under the validation resource, not the lease.
      assert is_binary(invocation.path)
      assert Path.type(invocation.path) == :absolute
      refute invocation.path == fixture.lease.worktree_path
      assert ["run", "--no-start" | _rest] = invocation.args
      refute "ecto.create" in invocation.args
      refute "ecto.migrate" in invocation.args
    after
      if is_nil(suite_runner) do
        Application.delete_env(:arbor_actions, :security_regression_mix_runner)
      else
        Application.put_env(:arbor_actions, :security_regression_mix_runner, suite_runner)
      end
    end
  end

  test "security regression: candidate failure exposes bounded untrusted diagnostic output",
       %{tmp_dir: tmp_dir} do
    parent = self()
    suite_runner = Application.get_env(:arbor_actions, :security_regression_mix_runner)

    Application.put_env(:arbor_actions, :security_regression_mix_runner, fn _path, args, opts ->
      resource = Keyword.get(opts, :validation_resource)
      stdout = resource.candidate_path <> " no such table: memory_relationships" <> <<0>>

      send(
        parent,
        {:untrusted_diagnostic_resource,
         %{
           args: args,
           candidate_path: resource.candidate_path,
           candidate_home_path: resource.candidate_home_path,
           base_home_path: resource.base_home_path,
           stdout: stdout
         }}
      )

      {:ok, %{exit_code: 2, stdout: stdout, stderr: "", timed_out: false}}
    end)

    try do
      fixture =
        leased_project(tmp_dir, "defmodule Tiny.Security do\n  def allow_guest?, do: true\nend\n")

      write_candidate_module(
        fixture,
        "defmodule Tiny.Security do\n  def allow_guest?, do: false\nend\n"
      )

      test_path = "test/untrusted_output_test.exs"

      write_candidate_test(fixture, test_path, """
      defmodule Tiny.UntrustedOutputTest do
        use ExUnit.Case
        test "guest remains denied", do: refute(Tiny.Security.allow_guest?())
      end
      """)

      assert {:ok, result} = Validate.run(attested_params(fixture, [test_path]), fixture.context)
      refute result.passed

      assert_receive {:untrusted_diagnostic_resource, invocation}, 5_000
      assert ["run", "--no-start" | _rest] = invocation.args
      refute "ecto.create" in invocation.args
      assert invocation.candidate_home_path != invocation.base_home_path

      normalized =
        :binary.replace(invocation.stdout, invocation.candidate_path, "<candidate>", [:global])

      expected_bytes = byte_size(normalized)

      expected_sha256 =
        :crypto.hash(:sha256, normalized) |> Base.encode16(case: :lower)

      diagnostic = result.diagnostics.candidate

      # Parent diagnostics have bytes/sha only. Requiring this key fails on the
      # immediate parent as missing excerpt, not UndefinedFunctionError.
      assert Map.has_key?(diagnostic, "untrusted_diagnostic_output")
      excerpt = diagnostic["untrusted_diagnostic_output"]
      assert is_binary(excerpt)
      assert excerpt =~ "<candidate>"
      assert excerpt =~ "memory_relationships"
      refute excerpt =~ invocation.candidate_path
      refute String.contains?(excerpt, <<0>>)
      assert diagnostic["output_bytes"] == expected_bytes
      assert diagnostic["output_sha256"] == expected_sha256
      assert String.contains?(normalized, <<0>>)
    after
      if is_nil(suite_runner) do
        Application.delete_env(:arbor_actions, :security_regression_mix_runner)
      else
        Application.put_env(:arbor_actions, :security_regression_mix_runner, suite_runner)
      end
    end
  end

  test "aggregate stage timeout caps both revision child timeouts", %{tmp_dir: tmp_dir} do
    fixture = regression_fixture(tmp_dir)
    parent = self()
    stage_timeout = 30_000
    candidate_elapsed = 100
    {:ok, clock_agent} = Agent.start_link(fn -> 0 end)

    Application.put_env(:arbor_actions, :security_regression_monotonic_ms, fn ->
      Agent.get(clock_agent, & &1)
    end)

    with_security_regression_runner(
      fn path, args, opts ->
        send(
          parent,
          {:stage_timeout_invocation, Keyword.get(opts, :validation_revision),
           Keyword.get(opts, :timeout)}
        )

        if Keyword.get(opts, :validation_revision) == :candidate do
          Agent.update(clock_agent, &(&1 + candidate_elapsed))
        end

        Arbor.Actions.SecurityRegressionTestMixRunner.run(path, args, opts)
      end,
      fn ->
        params =
          fixture
          |> attested_params(["test/security_regression_test.exs"])
          |> Map.put(:stage_timeout, stage_timeout)

        assert {:ok, result} = Validate.run(params, fixture.context)
        assert result.passed
        assert_receive {:stage_timeout_invocation, :candidate, candidate_timeout}, 5_000
        assert_receive {:stage_timeout_invocation, :base, base_timeout}, 5_000
        assert candidate_timeout == stage_timeout
        assert base_timeout == stage_timeout - candidate_elapsed

        invocation = Arbor.Actions.TestMixShell.last_invocation()
        assert Keyword.fetch!(invocation.opts, :timeout) == base_timeout
      end
    )
  end

  test "aggregate stage exhaustion after candidate prevents base admission", %{tmp_dir: tmp_dir} do
    fixture = regression_fixture(tmp_dir)
    parent = self()
    stage_timeout = 30_000
    {:ok, clock_agent} = Agent.start_link(fn -> 0 end)

    Application.put_env(:arbor_actions, :security_regression_monotonic_ms, fn ->
      Agent.get(clock_agent, & &1)
    end)

    with_security_regression_runner(
      fn path, args, opts ->
        send(parent, {:stage_timeout_revision, Keyword.get(opts, :validation_revision)})

        if Keyword.get(opts, :validation_revision) == :candidate do
          Agent.update(clock_agent, fn _ -> stage_timeout end)
        end

        Arbor.Actions.SecurityRegressionTestMixRunner.run(path, args, opts)
      end,
      fn ->
        params =
          fixture
          |> attested_params(["test/security_regression_test.exs"])
          |> Map.put(:stage_timeout, stage_timeout)

        assert {:ok, result} = Validate.run(params, fixture.context)
        refute result.passed
        assert result.reason == "validation_capacity_exceeded"
        assert result.termination["timed_out"] == true
        assert result.candidate.timed_out == true
        assert result.diagnostics.candidate["timed_out"] == true
        assert_receive {:stage_timeout_revision, :candidate}, 5_000
        refute_receive {:stage_timeout_revision, :base}, 100

        assert {:ok, []} =
                 WorkspaceLeaseRegistry.validation_resources(
                   fixture.lease.workspace_id,
                   fixture.context
                 )
      end
    )
  end

  test "pre-child residual exhaustion is capacity without launching Mix", %{tmp_dir: tmp_dir} do
    fixture = regression_fixture(tmp_dir)
    parent = self()
    stage_timeout = 30_000
    # First monotonic read builds stage_deadline at t=0; subsequent reads are
    # already at the deadline so timeout_for_child fails before Mix launches.
    {:ok, clock_agent} = Agent.start_link(fn -> :first end)

    Application.put_env(:arbor_actions, :security_regression_monotonic_ms, fn ->
      Agent.get_and_update(clock_agent, fn
        :first -> {0, stage_timeout}
        ms -> {ms, ms}
      end)
    end)

    with_security_regression_runner(
      fn path, args, opts ->
        send(parent, {:pre_child_mix_launched, Keyword.get(opts, :validation_revision)})
        Arbor.Actions.SecurityRegressionTestMixRunner.run(path, args, opts)
      end,
      fn ->
        params =
          fixture
          |> attested_params(["test/security_regression_test.exs"])
          |> Map.put(:stage_timeout, stage_timeout)

        assert {:ok, result} = Validate.run(params, fixture.context)
        refute result.passed
        assert result.reason == "validation_capacity_exceeded"
        assert result.termination["timed_out"] == true
        assert result.candidate.status == "stage_timeout"
        assert result.candidate.timed_out == true
        assert result.diagnostics.candidate["timed_out"] == true
        assert map_size(result.diagnostics.candidate) > 0
        assert result.base.status == "not_run"
        refute_receive {:pre_child_mix_launched, _}, 100

        assert {:ok, []} =
                 WorkspaceLeaseRegistry.validation_resources(
                   fixture.lease.workspace_id,
                   fixture.context
                 )
      end
    )
  end

  test "final child overrun returns typed base timeout and cleans resources", %{tmp_dir: tmp_dir} do
    fixture = regression_fixture(tmp_dir)
    parent = self()
    stage_timeout = 30_000
    {:ok, clock_agent} = Agent.start_link(fn -> 0 end)

    Application.put_env(:arbor_actions, :security_regression_monotonic_ms, fn ->
      Agent.get(clock_agent, & &1)
    end)

    with_security_regression_runner(
      fn path, args, opts ->
        revision = Keyword.get(opts, :validation_revision)
        send(parent, {:final_stage_timeout_revision, revision})

        if revision == :base do
          Agent.update(clock_agent, fn _ -> stage_timeout end)
        end

        Arbor.Actions.SecurityRegressionTestMixRunner.run(path, args, opts)
      end,
      fn ->
        params =
          fixture
          |> attested_params(["test/security_regression_test.exs"])
          |> Map.put(:stage_timeout, stage_timeout)

        assert {:ok, result} = Validate.run(params, fixture.context)
        refute result.passed
        assert result.reason == "validation_capacity_exceeded"
        assert result.termination["timed_out"] == true
        assert result.base.timed_out == true
        assert result.diagnostics.base["timed_out"] == true
        assert_receive {:final_stage_timeout_revision, :candidate}, 5_000
        assert_receive {:final_stage_timeout_revision, :base}, 5_000

        assert {:ok, []} =
                 WorkspaceLeaseRegistry.validation_resources(
                   fixture.lease.workspace_id,
                   fixture.context
                 )
      end
    )
  end

  @tag :phase_d_security_regression
  test "reviewed candidate-pass/base-fail evidence is detached, one-shot, and cleaned", %{
    tmp_dir: tmp_dir
  } do
    fixture =
      leased_project(tmp_dir, "defmodule Tiny.Security do\n  def allow_guest?, do: true\nend\n")

    write_candidate_module(
      fixture,
      "defmodule Tiny.Security do\n  def allow_guest?, do: false\nend\n"
    )

    test_path = "test/security_regression_test.exs"

    write_candidate_test(fixture, test_path, """
    defmodule Tiny.SecurityRegressionTest do
      use ExUnit.Case
      test "guest remains denied", do: refute(Tiny.Security.allow_guest?())
    end
    """)

    params = fixture |> attested_params([test_path]) |> Map.put(:timeout, "600000")
    assert {:ok, result} = Validate.run(params, fixture.context)
    assert result.passed
    assert result.reason == "security_regression_validated"
    assert result.evidence_type == "reviewed_regression_evidence"
    assert result.base.test_failures == 1
    assert {:error, :attestation_already_claimed} = Validate.run(params, fixture.context)

    assert {:ok, []} =
             WorkspaceLeaseRegistry.validation_resources(
               fixture.lease.workspace_id,
               fixture.context
             )
  end

  @tag timeout: 120_000
  test "security regression: unchanged reviewed source stays stable under run --no-start argv form; mutation remains fail-closed",
       %{tmp_dir: tmp_dir} do
    # Proves the new owner argv (`run --no-start runner.exs -- result.etf tests...`)
    # does not rewrite reviewed source via a mis-parsed System.argv head (`--`),
    # while a deliberate mid-run worktree mutation still fails closed.
    fixture =
      leased_project(tmp_dir, "defmodule Tiny.Security do\n  def allow_guest?, do: true\nend\n")

    write_candidate_module(
      fixture,
      "defmodule Tiny.Security do\n  def allow_guest?, do: false\nend\n"
    )

    test_path = "test/argv_stability_test.exs"

    write_candidate_test(fixture, test_path, """
    defmodule Tiny.ArgvStabilityTest do
      use ExUnit.Case
      test "guest remains denied", do: refute(Tiny.Security.allow_guest?())
    end
    """)

    original_bytes = File.read!(Path.join(fixture.lease.worktree_path, test_path))
    params = attested_params(fixture, [test_path])

    assert {:ok, stable} = Validate.run(params, fixture.context)
    assert stable.passed
    assert stable.reason == "security_regression_validated"
    assert stable.base.test_failures == 1
    assert File.read!(Path.join(fixture.lease.worktree_path, test_path)) == original_bytes

    # Fresh attestation for the deliberate mutation leg.
    fixture2 =
      leased_project(tmp_dir, "defmodule Tiny.Security do\n  def allow_guest?, do: true\nend\n")

    write_candidate_module(
      fixture2,
      "defmodule Tiny.Security do\n  def allow_guest?, do: false\nend\n"
    )

    test_path2 = "test/argv_mutation_test.exs"

    write_candidate_test(fixture2, test_path2, """
    defmodule Tiny.ArgvMutationTest do
      use ExUnit.Case
      test "guest remains denied", do: refute(Tiny.Security.allow_guest?())
    end
    """)

    Arbor.Actions.TestMixShell.force_worktree_mutation(
      test_path2,
      "defmodule Tiny.ArgvMutationTest do\n  use ExUnit.Case\n  test \"mutated\", do: assert(true)\nend\n"
    )

    try do
      assert {:ok, mutated} =
               Validate.run(attested_params(fixture2, [test_path2]), fixture2.context)

      # Mid-run rewrite fails tree binding before suite completion; the public
      # verdict must stay fail-closed (never security_regression_validated).
      refute mutated.passed

      assert mutated.reason in [
               "candidate_execution_failed",
               "candidate_source_changed",
               "candidate_suite_incomplete"
             ]
    after
      Arbor.Actions.TestMixShell.clear_worktree_mutation()
    end
  end

  test "baseline deps are Shell-owned, distinct, private, and ignore host deps markers", %{
    tmp_dir: tmp_dir
  } do
    fixture = leased_project(tmp_dir, valid_module())
    host_secret = Arbor.Actions.TestLinuxBaselineMaterializer.host_secret_marker()
    baseline_marker = Arbor.Actions.TestLinuxBaselineMaterializer.baseline_marker()

    # Host/repo deps carry a secret marker that must never appear in baseline trees.
    source_deps = Path.join(fixture.repo, "deps")
    File.mkdir_p!(source_deps)
    File.write!(Path.join(source_deps, "HOST_SECRET"), host_secret)
    File.mkdir_p!(Path.join(fixture.lease.worktree_path, "deps"))
    File.write!(Path.join(fixture.lease.worktree_path, "deps/HOST_SECRET"), host_secret)

    Arbor.Actions.TestLinuxBaselineMaterializer.reset_seams()

    assert {:ok, resource} =
             WorkspaceLeaseRegistry.acquire_validation_resource(
               fixture.lease.workspace_id,
               fixture.context
             )

    try do
      assert is_binary(resource.candidate_deps_path)
      assert is_binary(resource.base_deps_path)
      assert resource.candidate_deps_path != resource.base_deps_path
      assert Path.type(resource.candidate_deps_path) == :absolute
      assert Path.type(resource.base_deps_path) == :absolute

      # Deps need not live under the Actions validation root.
      refute String.starts_with?(resource.candidate_deps_path, resource.root_path <> "/")
      refute String.starts_with?(resource.base_deps_path, resource.root_path <> "/")
      refute resource.candidate_deps_path == resource.root_path
      refute resource.base_deps_path == resource.root_path

      assert private_dir?(resource.candidate_deps_path)
      assert private_dir?(resource.base_deps_path)

      assert File.read!(Path.join(resource.candidate_deps_path, "MARKER")) == baseline_marker
      assert File.read!(Path.join(resource.base_deps_path, "MARKER")) == baseline_marker

      refute File.exists?(Path.join(resource.candidate_deps_path, "HOST_SECRET"))
      refute File.exists?(Path.join(resource.base_deps_path, "HOST_SECRET"))

      # Mutation isolation between candidate and base baseline trees.
      File.write!(Path.join(resource.candidate_deps_path, "candidate-mutation"), "candidate")
      refute File.exists?(Path.join(resource.base_deps_path, "candidate-mutation"))
      refute File.exists?(Path.join(source_deps, "candidate-mutation"))

      # Opaque lease never appears in the public view; receipt is JSON-clean evidence.
      refute Map.has_key?(resource, :dependency_lease)
      refute Map.has_key?(resource, "dependency_lease")
      assert resource.baseline_verified_copy == true
      assert is_map(resource.baseline_receipt)
      assert {:ok, _} = Jason.encode(resource)

      state = :sys.get_state(WorkspaceLeaseRegistry)
      private = Map.fetch!(state.validation_resources, resource.resource_id)
      assert private.dependency_lease != nil
      refute inspect(resource) =~ inspect(private.dependency_lease)
    after
      assert {:ok, _} =
               WorkspaceLeaseRegistry.release_validation_resource(
                 resource.resource_id,
                 fixture.context
               )
    end
  end

  test "validation resource Actions paths canonicalize a symlinked temporary directory", %{
    tmp_dir: tmp_dir
  } do
    fixture = leased_project(tmp_dir, valid_module())
    real_tmp = Path.join(tmp_dir, "real-tmp")
    alias_tmp = Path.join(tmp_dir, "alias-tmp")
    File.mkdir_p!(real_tmp)
    File.ln_s!(real_tmp, alias_tmp)
    previous_tmpdir = System.get_env("TMPDIR")

    System.put_env("TMPDIR", alias_tmp)

    try do
      Arbor.Actions.TestLinuxBaselineMaterializer.reset_seams()

      assert {:ok, resource} =
               WorkspaceLeaseRegistry.acquire_validation_resource(
                 fixture.lease.workspace_id,
                 fixture.context
               )

      try do
        assert {:ok, canonical_tmp} = SafePath.resolve_real(real_tmp)
        assert {:ok, canonical_root} = SafePath.resolve_real(resource.root_path)
        assert resource.root_path == canonical_root
        assert Path.dirname(resource.root_path) == canonical_tmp

        # Actions-owned runtime paths stay under the Actions validation root.
        for path <- [
              resource.candidate_build_path,
              resource.base_build_path,
              resource.candidate_home_path,
              resource.base_home_path
            ] do
          assert path_inside?(path, resource.root_path)
        end

        # Shell baseline deps are absolute and distinct; not required under root.
        assert is_binary(resource.candidate_deps_path)
        assert is_binary(resource.base_deps_path)
        assert resource.candidate_deps_path != resource.base_deps_path
      after
        assert {:ok, _} =
                 WorkspaceLeaseRegistry.release_validation_resource(
                   resource.resource_id,
                   fixture.context
                 )
      end
    after
      if previous_tmpdir,
        do: System.put_env("TMPDIR", previous_tmpdir),
        else: System.delete_env("TMPDIR")
    end
  end

  test "no caller-selected materializer, destination, or baseline plan API", %{tmp_dir: tmp_dir} do
    fixture = leased_project(tmp_dir, valid_module())
    destination = Path.join(tmp_dir, "attacker-destination")

    # Caller cannot nominate materializer/destination/source/manifest/plan.
    assert {:ok, resource} =
             WorkspaceLeaseRegistry.acquire_validation_resource(
               fixture.lease.workspace_id,
               fixture.context
               |> Map.put(:linux_dependency_baseline_materializer, :attacker)
               |> Map.put(:destination, destination)
               |> Map.put(:source, destination)
               |> Map.put(:manifest, destination)
               |> Map.put(:plan, %{"kind" => "hostile"})
             )

    try do
      refute File.exists?(destination)
      assert is_binary(resource.candidate_deps_path)
      # Still used the registry-wired test materializer, not caller opts.
      assert File.read!(Path.join(resource.candidate_deps_path, "MARKER")) ==
               Arbor.Actions.TestLinuxBaselineMaterializer.baseline_marker()
    after
      assert {:ok, _} =
               WorkspaceLeaseRegistry.release_validation_resource(
                 resource.resource_id,
                 fixture.context
               )
    end

    for fun <- [
          :snapshot_dependency_tree,
          :acquire_linux_dependency_baseline_lease,
          :release_linux_dependency_baseline_lease
        ] do
      result =
        try do
          apply(WorkspaceLeaseRegistry, fun, [[], [], []])
        rescue
          UndefinedFunctionError -> :not_exported
        end

      assert result == :not_exported
    end
  end

  test "cleanup_required acquire releases immediately or retains for retry", %{tmp_dir: tmp_dir} do
    fixture = leased_project(tmp_dir, valid_module())
    before = validation_roots()

    # Immediate successful release after cleanup_required → ordinary failure.
    Arbor.Actions.TestLinuxBaselineMaterializer.reset_seams()
    Arbor.Actions.TestLinuxBaselineMaterializer.force_acquire(:cleanup_required)

    assert {:error, :test_cleanup_required} =
             WorkspaceLeaseRegistry.acquire_validation_resource(
               fixture.lease.workspace_id,
               fixture.context
             )

    assert validation_roots() == before

    assert {:ok, []} =
             WorkspaceLeaseRegistry.validation_resources(
               fixture.lease.workspace_id,
               fixture.context
             )

    # cleanup_required + Shell release failure retains setup_failed with lease.
    Arbor.Actions.TestLinuxBaselineMaterializer.force_acquire(:cleanup_required)
    Arbor.Actions.TestLinuxBaselineMaterializer.force_release_failures(1)

    assert {:error, :validation_resource_setup_failed_cleanup_retained} =
             WorkspaceLeaseRegistry.acquire_validation_resource(
               fixture.lease.workspace_id,
               fixture.context
             )

    assert {:ok, [retained]} =
             WorkspaceLeaseRegistry.validation_resources(
               fixture.lease.workspace_id,
               fixture.context
             )

    assert retained.setup_status == "setup_failed"
    state = :sys.get_state(WorkspaceLeaseRegistry)
    private = Map.fetch!(state.validation_resources, retained.resource_id)
    assert private.dependency_lease != nil

    Arbor.Actions.TestLinuxBaselineMaterializer.force_release_failures(0)

    assert {:ok, %{status: "removed"}} =
             WorkspaceLeaseRegistry.release_validation_resource(
               retained.resource_id,
               fixture.context
             )
  end

  test "Shell release failure after Actions cleanup retains resource for retry", %{
    tmp_dir: tmp_dir
  } do
    fixture = leased_project(tmp_dir, valid_module())
    Arbor.Actions.TestLinuxBaselineMaterializer.reset_seams()

    assert {:ok, resource} =
             WorkspaceLeaseRegistry.acquire_validation_resource(
               fixture.lease.workspace_id,
               fixture.context
             )

    state = :sys.get_state(WorkspaceLeaseRegistry)
    private = Map.fetch!(state.validation_resources, resource.resource_id)
    lease_root = dependency_lease_root(private)
    assert is_binary(lease_root)
    assert File.dir?(lease_root)

    Arbor.Actions.TestLinuxBaselineMaterializer.force_release_failures(1)

    assert {:error, :validation_resource_cleanup_failed} =
             WorkspaceLeaseRegistry.release_validation_resource(
               resource.resource_id,
               fixture.context
             )

    # Actions root cleaned; Shell root retained until release succeeds.
    refute File.exists?(resource.root_path)
    assert File.dir?(lease_root)

    assert {:ok, [retained]} =
             WorkspaceLeaseRegistry.validation_resources(
               fixture.lease.workspace_id,
               fixture.context
             )

    assert retained.resource_id == resource.resource_id

    assert {:ok, %{status: "removed"}} =
             WorkspaceLeaseRegistry.release_validation_resource(
               resource.resource_id,
               fixture.context
             )

    refute File.exists?(lease_root)
  end

  test "security regression: validation root cleanup admits compiled-artifact-shaped trees under explicit bounds",
       %{
         tmp_dir: tmp_dir
       } do
    # The generic cleanup budget is global across the traversal, so directory
    # depth no longer starves an otherwise admissible compiled-artifact listing.
    probe_root = Path.join(tmp_dir, "compiled-artifact-probe")
    assert {:ok, probe_identity} = Arbor.Shell.create_private_owned_tree(probe_root)

    probe_ebin =
      Path.join(probe_root, "candidate-runtime/build/lib/arbor_actions/ebin")

    File.mkdir_p!(probe_ebin)
    populate_compiled_artifact_ebin!(probe_ebin)

    assert :ok = Arbor.Shell.remove_owned_tree(probe_identity)
    refute File.exists?(probe_root)

    fixture = leased_project(tmp_dir, valid_module())
    Arbor.Actions.TestLinuxBaselineMaterializer.reset_seams()

    assert {:ok, resource} =
             WorkspaceLeaseRegistry.acquire_validation_resource(
               fixture.lease.workspace_id,
               fixture.context
             )

    private =
      WorkspaceLeaseRegistry
      |> :sys.get_state()
      |> Map.fetch!(:validation_resources)
      |> Map.fetch!(resource.resource_id)

    assert is_map(private.root_cleanup_identity)
    assert private.root_cleanup_identity.path == resource.root_path
    lease_root = dependency_lease_root(private)
    assert is_binary(lease_root)
    assert File.dir?(lease_root)

    # Realistic Mix layout under the Actions-owned validation root. Release must
    # succeed through the public WorkspaceLeaseRegistry lifecycle with its
    # operation-specific listing/time bounds.
    ebin =
      Path.join(
        resource.root_path,
        "candidate-runtime/build/lib/arbor_actions/ebin"
      )

    File.mkdir_p!(ebin)
    populate_compiled_artifact_ebin!(ebin)

    assert {:ok, %{status: "removed"}} =
             WorkspaceLeaseRegistry.release_validation_resource(
               resource.resource_id,
               fixture.context
             )

    refute File.exists?(resource.root_path)
    refute File.exists?(lease_root)

    assert {:ok, []} =
             WorkspaceLeaseRegistry.validation_resources(
               fixture.lease.workspace_id,
               fixture.context
             )
  end

  test "non-map dependency baseline view fails closed and releases the live Shell lease", %{
    tmp_dir: tmp_dir
  } do
    fixture = leased_project(tmp_dir, valid_module())
    before_validation = validation_roots()
    before_baseline = baseline_roots()

    Arbor.Actions.TestLinuxBaselineMaterializer.reset_seams()
    Arbor.Actions.TestLinuxBaselineMaterializer.force_acquire(:non_map_view)

    assert {:error, :invalid_dependency_baseline_view} =
             WorkspaceLeaseRegistry.acquire_validation_resource(
               fixture.lease.workspace_id,
               fixture.context
             )

    # Immediate successful cleanup leaves neither Actions root nor Shell baseline root.
    assert validation_roots() == before_validation
    assert baseline_roots() == before_baseline

    assert {:ok, []} =
             WorkspaceLeaseRegistry.validation_resources(
               fixture.lease.workspace_id,
               fixture.context
             )
  end

  test "Actions-owned cleanup failure retains validation resource and Shell lease for retry", %{
    tmp_dir: tmp_dir
  } do
    fixture = leased_project(tmp_dir, valid_module())
    Arbor.Actions.TestLinuxBaselineMaterializer.reset_seams()

    assert {:ok, resource} =
             WorkspaceLeaseRegistry.acquire_validation_resource(
               fixture.lease.workspace_id,
               fixture.context
             )

    state = :sys.get_state(WorkspaceLeaseRegistry)
    private = Map.fetch!(state.validation_resources, resource.resource_id)
    lease_root = dependency_lease_root(private)
    original_base_worktree_path = private.base_worktree_path
    assert is_binary(lease_root)
    assert File.dir?(lease_root)
    assert File.dir?(resource.root_path)

    # An invalid retained locator makes the actual worktree cleanup helper fail.
    # The prior implementation ignored that error, removed the root, and released
    # the Shell lease anyway.
    :sys.replace_state(WorkspaceLeaseRegistry, fn reg_state ->
      current = Map.fetch!(reg_state.validation_resources, resource.resource_id)
      updated = %{current | base_worktree_path: nil}

      %{
        reg_state
        | validation_resources:
            Map.put(reg_state.validation_resources, resource.resource_id, updated)
      }
    end)

    try do
      assert {:error, :validation_resource_cleanup_failed} =
               WorkspaceLeaseRegistry.release_validation_resource(
                 resource.resource_id,
                 fixture.context
               )

      # Actions validation root and Shell lease both remain for retry.
      assert File.dir?(resource.root_path)
      assert File.dir?(lease_root)

      state = :sys.get_state(WorkspaceLeaseRegistry)
      private = Map.fetch!(state.validation_resources, resource.resource_id)
      assert private.dependency_lease != nil
      assert dependency_lease_root(private) == lease_root

      assert {:ok, [retained]} =
               WorkspaceLeaseRegistry.validation_resources(
                 fixture.lease.workspace_id,
                 fixture.context
               )

      assert retained.resource_id == resource.resource_id
    after
      :sys.replace_state(WorkspaceLeaseRegistry, fn reg_state ->
        current = Map.fetch!(reg_state.validation_resources, resource.resource_id)
        restored = %{current | base_worktree_path: original_base_worktree_path}

        %{
          reg_state
          | validation_resources:
              Map.put(reg_state.validation_resources, resource.resource_id, restored)
        }
      end)
    end

    assert {:ok, %{status: "removed"}} =
             WorkspaceLeaseRegistry.release_validation_resource(
               resource.resource_id,
               fixture.context
             )

    refute File.exists?(resource.root_path)
    refute File.exists?(lease_root)
  end

  test "security regression: validation cleanup does not rebind deletion to a replacement worktree",
       %{tmp_dir: tmp_dir} do
    fixture = leased_project(tmp_dir, valid_module())
    test_path = "test/replacement_cleanup_test.exs"

    write_candidate_test(fixture, test_path, """
    defmodule Tiny.ReplacementCleanupTest do
      use ExUnit.Case
      test "ok", do: assert(true)
    end
    """)

    %{review_attestation_id: attestation_id} = attested_params(fixture, [test_path])

    assert {:ok, %{resource: resource}} =
             WorkspaceLeaseRegistry.claim_review_attestation(
               attestation_id,
               fixture.context
             )

    private =
      WorkspaceLeaseRegistry
      |> :sys.get_state()
      |> Map.fetch!(:validation_resources)
      |> Map.fetch!(resource.resource_id)

    original_identity = private.candidate_cleanup_identity
    preserved_original = Path.join(tmp_dir, "preserved-original-candidate")
    marker = Path.join(resource.candidate_path, "replacement-marker")

    assert is_map(original_identity)
    File.rename!(resource.candidate_path, preserved_original)
    git!(fixture.repo, ["worktree", "prune", "--expire", "now"])
    assert {:ok, nil} = Git.worktree_registration(fixture.repo, resource.candidate_path)

    git!(fixture.repo, [
      "worktree",
      "add",
      "--detach",
      resource.candidate_path,
      resource.candidate_commit
    ])

    File.write!(marker, "replacement survives\n")

    {:ok, replacement_identity} =
      Workspace.capture_worktree_removal_identity(fixture.repo, resource.candidate_path)

    refute replacement_identity.lstat_identity == original_identity.lstat_identity

    try do
      assert {:error, :validation_resource_cleanup_failed} =
               WorkspaceLeaseRegistry.release_validation_resource(
                 resource.resource_id,
                 fixture.context
               )

      assert File.read!(marker) == "replacement survives\n"
      assert File.dir?(resource.root_path)

      retained =
        WorkspaceLeaseRegistry
        |> :sys.get_state()
        |> Map.fetch!(:validation_resources)
        |> Map.fetch!(resource.resource_id)

      assert retained.candidate_cleanup_identity == original_identity
      assert retained.dependency_lease != nil
    after
      _ =
        System.cmd(
          "git",
          ["-C", fixture.repo, "worktree", "remove", "--force", resource.candidate_path],
          stderr_to_stdout: true
        )

      File.rm_rf!(preserved_original)
    end

    assert {:ok, _material} =
             WorkspaceLeaseRegistry.finalize_review_attestation(
               attestation_id,
               fixture.context
             )

    assert {:ok, %{status: "removed"}} =
             WorkspaceLeaseRegistry.release_validation_resource(
               resource.resource_id,
               fixture.context
             )
  end

  test "security regression: owner death after failed baseline admission retains cleanup locator",
       %{tmp_dir: tmp_dir} do
    fixture = leased_project(tmp_dir, valid_module())

    for {mode, release_failures} <- [cleanup_required: 1, non_map_view: 2] do
      Arbor.Actions.TestLinuxBaselineMaterializer.reset_seams()
      Arbor.Actions.TestLinuxBaselineMaterializer.force_acquire(mode)
      Arbor.Actions.TestLinuxBaselineMaterializer.force_release_failures(release_failures)

      assert {:error, :validation_resource_setup_failed_cleanup_retained} =
               WorkspaceLeaseRegistry.acquire_validation_resource(
                 fixture.lease.workspace_id,
                 fixture.context
               )

      assert {:ok, [retained]} =
               WorkspaceLeaseRegistry.validation_resources(
                 fixture.lease.workspace_id,
                 fixture.context
               )

      private =
        WorkspaceLeaseRegistry
        |> :sys.get_state()
        |> Map.fetch!(:validation_resources)
        |> Map.fetch!(retained.resource_id)

      assert is_binary(private.dependency_root_path)
      assert File.dir?(private.dependency_root_path)

      owner = private.resource_owner_pid
      owner_ref = Process.monitor(owner)
      Process.exit(owner, :kill)
      assert_receive {:DOWN, ^owner_ref, :process, ^owner, :killed}, 5_000

      assert_eventually(fn ->
        WorkspaceLeaseRegistry.validation_resources(
          fixture.lease.workspace_id,
          fixture.context
        ) == {:ok, []} and not File.exists?(private.root_path) and
          not File.exists?(private.dependency_root_path)
      end)

      assert File.dir?(fixture.lease.worktree_path)
    end
  end

  test "security regression: validation cleanup does not delete a replacement root", %{
    tmp_dir: tmp_dir
  } do
    fixture = leased_project(tmp_dir, valid_module())

    assert {:ok, resource} =
             WorkspaceLeaseRegistry.acquire_validation_resource(
               fixture.lease.workspace_id,
               fixture.context
             )

    private =
      WorkspaceLeaseRegistry
      |> :sys.get_state()
      |> Map.fetch!(:validation_resources)
      |> Map.fetch!(resource.resource_id)

    assert private.root_cleanup_identity.path == resource.root_path
    preserved_original = Path.join(tmp_dir, "preserved-validation-root")
    File.rename!(resource.root_path, preserved_original)
    File.mkdir!(resource.root_path)
    replacement_marker = Path.join(resource.root_path, "replacement-marker")
    File.write!(replacement_marker, "replacement survives\n")

    try do
      assert {:error, :validation_resource_cleanup_failed} =
               WorkspaceLeaseRegistry.release_validation_resource(
                 resource.resource_id,
                 fixture.context
               )

      assert File.read!(replacement_marker) == "replacement survives\n"

      retained =
        WorkspaceLeaseRegistry
        |> :sys.get_state()
        |> Map.fetch!(:validation_resources)
        |> Map.fetch!(resource.resource_id)

      assert retained.root_cleanup_identity == private.root_cleanup_identity
      assert retained.dependency_lease != nil
    after
      File.rm_rf!(resource.root_path)
      File.rename!(preserved_original, resource.root_path)
    end

    assert {:ok, %{status: "removed"}} =
             WorkspaceLeaseRegistry.release_validation_resource(
               resource.resource_id,
               fixture.context
             )
  end

  test "security regression: registry crash cannot orphan validation resources", %{
    tmp_dir: tmp_dir
  } do
    suffix = System.unique_integer([:positive, :monotonic])
    supervisor = :"validation_resource_supervisor_#{suffix}"
    server = :"workspace_registry_crash_#{suffix}"

    start_supervised!(%{
      id: supervisor,
      start: {DynamicSupervisor, :start_link, [[name: supervisor, strategy: :one_for_one]]},
      type: :supervisor
    })

    registry_pid =
      start_supervised!(%{
        id: server,
        start:
          {WorkspaceLeaseRegistry, :start_link,
           [
             [
               name: server,
               retention_journal: :disabled,
               validation_resource_supervisor: supervisor,
               linux_dependency_baseline_materializer: Arbor.Actions.TestLinuxBaselineMaterializer
             ]
           ]},
        restart: :permanent
      })

    repo = create_base_project(Path.join(tmp_dir, "registry-crash-repo"), valid_module())
    task_id = "task_registry_crash_#{suffix}"
    principal_id = "agent_registry_crash_#{suffix}"
    context = %{server: server, task_id: task_id, agent_id: principal_id}

    assert {:ok, lease} =
             WorkspaceLeaseRegistry.acquire(
               %{
                 repo_path: repo,
                 branch: "test/registry-crash-#{suffix}",
                 worktree_base_dir: Path.join(tmp_dir, "registry-crash-worktrees"),
                 task_id: task_id,
                 principal_id: principal_id
               },
               server: server
             )

    {:ok, parent_cleanup_identity} =
      Workspace.capture_worktree_removal_identity(repo, lease.worktree_path)

    on_exit(fn ->
      _ = Workspace.remove_owned_worktree(repo, lease.worktree_path, parent_cleanup_identity)
    end)

    test_path = "test/registry_crash_test.exs"
    File.mkdir_p!(Path.join(lease.worktree_path, "test"))
    File.write!(Path.join(lease.worktree_path, test_path), "ExUnit.start()\n")
    git!(lease.worktree_path, ["add", test_path])
    git!(lease.worktree_path, ["commit", "-m", "validation candidate"])

    {:ok, material} =
      Workspace.materialize_security_regression_material(
        lease.worktree_path,
        lease.workspace_id,
        lease.base_commit,
        [test_path]
      )

    assert {:ok, %{review_attestation_id: attestation_id}} =
             WorkspaceLeaseRegistry.issue_review_attestation(
               lease.workspace_id,
               material,
               String.duplicate("a", 64),
               context
             )

    assert {:ok, %{resource: resource}} =
             WorkspaceLeaseRegistry.claim_review_attestation(attestation_id, context)

    assert {:ok, snapshot} =
             WorkspaceLeaseRegistry.create_validation_snapshot(resource.resource_id, context)

    private =
      server
      |> :sys.get_state()
      |> Map.fetch!(:validation_resources)
      |> Map.fetch!(resource.resource_id)

    dependency_root = dependency_lease_root(private)
    resource_owner = private.resource_owner_pid
    assert File.dir?(resource.root_path)
    assert File.dir?(resource.candidate_path)
    assert File.dir?(snapshot.base_worktree_path)
    assert File.dir?(dependency_root)

    assert {:error, :foreign_caller} =
             Arbor.Actions.Coding.ValidationResourceOwner.cleanup_actions(resource_owner)

    assert File.dir?(resource.root_path)

    registry_ref = Process.monitor(registry_pid)
    Process.exit(registry_pid, :kill)
    assert_receive {:DOWN, ^registry_ref, :process, ^registry_pid, :killed}, 5_000

    # `and` evaluated both Git.worktree_registration calls on every poll. Each
    # call is a contained-git execute (~100ms per command, several commands),
    # so the poll contended with the owner's own cleanup git. Wait on the cheap
    # facts first. 1_200 * 25ms covers the owner's 20s cleanup budget.
    assert_eventually(
      fn ->
        not Process.alive?(resource_owner) &&
          not File.exists?(resource.root_path) &&
          not File.exists?(resource.candidate_path) &&
          not File.exists?(snapshot.base_worktree_path) &&
          not File.exists?(dependency_root)
      end,
      1_200
    )

    assert Git.worktree_registration(repo, resource.candidate_path) == {:ok, nil}
    assert Git.worktree_registration(repo, snapshot.base_worktree_path) == {:ok, nil}

    assert File.dir?(lease.worktree_path)
  end

  test "security regression: killed validation owner converges through the registry", %{
    tmp_dir: tmp_dir
  } do
    fixture = leased_project(tmp_dir, valid_module())

    assert {:ok, resource} =
             WorkspaceLeaseRegistry.acquire_validation_resource(
               fixture.lease.workspace_id,
               fixture.context
             )

    assert {:ok, snapshot} =
             WorkspaceLeaseRegistry.create_validation_snapshot(
               resource.resource_id,
               fixture.context
             )

    private =
      WorkspaceLeaseRegistry
      |> :sys.get_state()
      |> Map.fetch!(:validation_resources)
      |> Map.fetch!(resource.resource_id)

    dependency_root = dependency_lease_root(private)
    owner = private.resource_owner_pid
    owner_ref = Process.monitor(owner)
    Process.exit(owner, :kill)
    assert_receive {:DOWN, ^owner_ref, :process, ^owner, :killed}, 5_000

    assert_eventually(fn ->
      WorkspaceLeaseRegistry.validation_resources(
        fixture.lease.workspace_id,
        fixture.context
      ) == {:ok, []} and
        not File.exists?(resource.root_path) and
        not File.exists?(snapshot.base_worktree_path) and
        not File.exists?(dependency_root) and
        Git.worktree_registration(fixture.repo, snapshot.base_worktree_path) == {:ok, nil}
    end)

    assert File.dir?(fixture.lease.worktree_path)
  end

  test "security regression: supervised validation-owner shutdown finishes inside its cleanup window",
       %{tmp_dir: tmp_dir} do
    fixture = leased_project(tmp_dir, valid_module())

    assert {:ok, resource} =
             WorkspaceLeaseRegistry.acquire_validation_resource(
               fixture.lease.workspace_id,
               fixture.context
             )

    assert {:ok, snapshot} =
             WorkspaceLeaseRegistry.create_validation_snapshot(
               resource.resource_id,
               fixture.context
             )

    private =
      WorkspaceLeaseRegistry
      |> :sys.get_state()
      |> Map.fetch!(:validation_resources)
      |> Map.fetch!(resource.resource_id)

    dependency_root = dependency_lease_root(private)
    owner = private.resource_owner_pid
    started_at = System.monotonic_time(:millisecond)

    assert :ok =
             DynamicSupervisor.terminate_child(
               Arbor.Actions.Coding.ValidationResourceOwner.supervisor_name(),
               owner
             )

    assert System.monotonic_time(:millisecond) - started_at < 30_000

    assert_eventually(fn ->
      WorkspaceLeaseRegistry.validation_resources(
        fixture.lease.workspace_id,
        fixture.context
      ) == {:ok, []} and
        not File.exists?(resource.root_path) and
        not File.exists?(snapshot.base_worktree_path) and
        not File.exists?(dependency_root)
    end)

    assert File.dir?(fixture.lease.worktree_path)
  end

  test "security regression: registry-loss cleanup enters dormant state after bounded failures",
       %{
         tmp_dir: tmp_dir
       } do
    suffix = System.unique_integer([:positive, :monotonic])
    supervisor = :"validation_dormant_owner_supervisor_#{suffix}"

    start_supervised!(%{
      id: supervisor,
      start: {DynamicSupervisor, :start_link, [[name: supervisor, strategy: :one_for_one]]},
      type: :supervisor
    })

    repo = create_base_project(Path.join(tmp_dir, "dormant-owner-repo"), valid_module())
    root_path = Path.join(tmp_dir, "dormant-owner-root")
    parent = self()

    registry_pid =
      spawn(fn ->
        opts = [
          registry_pid: self(),
          repo_path: repo,
          root_path: root_path,
          candidate_path: repo,
          candidate_commit: nil,
          base_path: Path.join(root_path, "base"),
          materializer: Arbor.Actions.TestLinuxBaselineMaterializer,
          cleanup_retry_limit: 1
        ]

        send(parent, {:owner_started, ValidationResourceOwner.start(supervisor, opts)})
        receive do: (:stop -> :ok)
      end)

    assert_receive {:owner_started, {:ok, owner, _identity}}, 5_000
    assert :sys.get_state(owner).supervisor_pid == Process.whereis(supervisor)

    preserved_root = root_path <> "-preserved"
    File.rename!(root_path, preserved_root)
    File.mkdir!(root_path)
    replacement_marker = Path.join(root_path, "replacement.txt")
    File.write!(replacement_marker, "replacement")

    Process.exit(registry_pid, :kill)

    assert_eventually(fn ->
      Process.alive?(owner) and
        case :sys.get_state(owner) do
          %{cleanup_dormant: true, cleanup_timer: nil, cleanup_retry_count: 1} -> true
          _other -> false
        end
    end)

    assert File.read!(replacement_marker) == "replacement"

    File.rm_rf!(root_path)
    File.rename!(preserved_root, root_path)

    assert :ok = DynamicSupervisor.terminate_child(supervisor, owner)
    refute Process.alive?(owner)
    refute File.exists?(root_path)
  end

  test "security regression: dead-owner cleanup becomes discoverable dormant evidence", %{
    tmp_dir: tmp_dir
  } do
    suffix = System.unique_integer([:positive, :monotonic])
    supervisor = :"validation_dormant_registry_supervisor_#{suffix}"
    server = :"workspace_dormant_registry_#{suffix}"

    start_supervised!(%{
      id: supervisor,
      start: {DynamicSupervisor, :start_link, [[name: supervisor, strategy: :one_for_one]]},
      type: :supervisor
    })

    _registry_pid =
      start_supervised!(%{
        id: server,
        start:
          {WorkspaceLeaseRegistry, :start_link,
           [
             [
               name: server,
               retention_journal: :disabled,
               validation_resource_supervisor: supervisor,
               validation_owner_cleanup_retry_limit: 1,
               linux_dependency_baseline_materializer: Arbor.Actions.TestLinuxBaselineMaterializer
             ]
           ]},
        restart: :permanent
      })

    repo = create_base_project(Path.join(tmp_dir, "dormant-registry-repo"), valid_module())
    task_id = "task_dormant_registry_#{suffix}"
    principal_id = "agent_dormant_registry_#{suffix}"
    context = %{server: server, task_id: task_id, agent_id: principal_id}

    assert {:ok, lease} =
             WorkspaceLeaseRegistry.acquire(
               %{
                 repo_path: repo,
                 branch: "test/dormant-registry-#{suffix}",
                 worktree_base_dir: Path.join(tmp_dir, "dormant-registry-worktrees"),
                 task_id: task_id,
                 principal_id: principal_id
               },
               server: server
             )

    on_exit(fn ->
      _ = WorkspaceLeaseRegistry.release(lease.workspace_id, :remove, context)
    end)

    assert {:ok, resource} =
             WorkspaceLeaseRegistry.acquire_validation_resource(lease.workspace_id, context)

    private =
      server
      |> :sys.get_state()
      |> Map.fetch!(:validation_resources)
      |> Map.fetch!(resource.resource_id)

    preserved_root = resource.root_path <> "-preserved"
    File.rename!(resource.root_path, preserved_root)
    File.mkdir!(resource.root_path)
    replacement_marker = Path.join(resource.root_path, "replacement.txt")
    File.write!(replacement_marker, "replacement")

    owner = private.resource_owner_pid
    Process.exit(owner, :kill)

    assert_eventually(fn ->
      case WorkspaceLeaseRegistry.validation_resources(lease.workspace_id, context) do
        {:ok, [%{resource_id: id, cleanup_status: "dormant"}]} ->
          id == resource.resource_id and not File.exists?(private.dependency_root_path)

        _other ->
          false
      end
    end)

    state = :sys.get_state(server)
    dormant = Map.fetch!(state.validation_resources, resource.resource_id)
    assert dormant.resource_owner_cleanup_retry_count == 1
    assert dormant.resource_owner_cleanup_dormant
    assert File.read!(replacement_marker) == "replacement"

    Process.sleep(150)
    stable = :sys.get_state(server).validation_resources[resource.resource_id]
    assert stable.resource_owner_cleanup_retry_count == 1
    assert stable.resource_owner_cleanup_dormant

    File.rm_rf!(resource.root_path)
    File.rename!(preserved_root, resource.root_path)

    assert {:ok, %{status: "removed"}} =
             WorkspaceLeaseRegistry.release_validation_resource(resource.resource_id, context)

    refute File.exists?(resource.root_path)
    assert File.dir?(lease.worktree_path)
  end

  test "validator accepts neither workspace_id nor test_paths and failed claim spawns no candidate code",
       %{tmp_dir: tmp_dir} do
    fixture = leased_project(tmp_dir, valid_module())
    marker = Path.join(tmp_dir, "candidate-ran")
    test_path = "test/no_spawn_test.exs"

    write_candidate_test(fixture, test_path, """
    defmodule Tiny.NoSpawnTest do
      use ExUnit.Case
      test "would run", do: File.write!(#{inspect(marker)}, "ran")
    end
    """)

    assert {:error, :unsupported_parameter} =
             Validate.run(
               %{workspace_id: fixture.lease.workspace_id, test_paths: [test_path]},
               fixture.context
             )

    assert {:error, :not_found} =
             Validate.run(%{review_attestation_id: "review_attestation_missing"}, fixture.context)

    for invalid_timeout <- [
          Integer.to_string(Arbor.Actions.Coding.SecurityRegression.Core.maximum_timeout() + 1),
          "not-an-integer"
        ] do
      assert {:error, :invalid_timeout} =
               Validate.run(
                 %{
                   review_attestation_id: "review_attestation_missing",
                   timeout: invalid_timeout
                 },
                 fixture.context
               )
    end

    refute File.exists?(marker)
  end

  @tag timeout: 180_000
  test "base-pass, candidate-failure, and compile failure retain two-revision behavior", %{
    tmp_dir: tmp_dir
  } do
    fixture = leased_project(tmp_dir, valid_module())
    base_pass = "test/base_pass_test.exs"

    write_candidate_test(fixture, base_pass, """
    defmodule Tiny.BasePassTest do
      use ExUnit.Case
      test "denied", do: refute(Tiny.Security.allow_guest?())
    end
    """)

    assert {:ok, base_result} =
             Validate.run(attested_params(fixture, [base_pass]), fixture.context)

    assert base_result.reason == "base_tests_passed"

    fixture =
      leased_project(tmp_dir, "defmodule Tiny.Security do\n  def allow_guest?, do: true\nend\n")

    candidate_failure = "test/candidate_failure_test.exs"

    write_candidate_test(fixture, candidate_failure, """
    defmodule Tiny.CandidateFailureTest do
      use ExUnit.Case
      test "denied", do: refute(Tiny.Security.allow_guest?())
    end
    """)

    assert {:ok, candidate_result} =
             Validate.run(attested_params(fixture, [candidate_failure]), fixture.context)

    assert candidate_result.reason == "candidate_tests_failed"
    assert candidate_result.base.status == "not_run"

    fixture = leased_project(tmp_dir, valid_module())
    compile_failure = "test/compile_failure_test.exs"
    write_candidate_test(fixture, compile_failure, "defmodule Broken do\n  this is not valid\n")

    assert {:ok, compile_result} =
             Validate.run(attested_params(fixture, [compile_failure]), fixture.context)

    assert compile_result.reason == "candidate_suite_incomplete"
    assert compile_result.base.status == "not_run"
  end

  @tag timeout: 120_000
  test "setup failures, zero tests, and stale candidate BEAMs remain fail-closed", %{
    tmp_dir: tmp_dir
  } do
    fixture = leased_project(tmp_dir, "defmodule Tiny.Security do\n  def phase, do: :base\nend\n")

    write_candidate_module(
      fixture,
      "defmodule Tiny.Security do\n  def phase, do: :candidate\nend\n"
    )

    setup_path = "test/setup_failure_test.exs"

    write_candidate_test(fixture, setup_path, """
    defmodule Tiny.SetupFailureTest do
      use ExUnit.Case
      setup_all do
        if Tiny.Security.phase() == :base, do: raise("base setup failed")
        :ok
      end
      test "candidate", do: assert(Tiny.Security.phase() == :candidate)
    end
    """)

    assert {:ok, setup_result} =
             Validate.run(attested_params(fixture, [setup_path]), fixture.context)

    assert setup_result.reason == "base_setup_failed"
    assert setup_result.base.test_failures == 0

    fixture = leased_project(tmp_dir, valid_module())
    zero_path = "test/zero_test.exs"

    write_candidate_test(
      fixture,
      zero_path,
      "defmodule Tiny.ZeroTest do\n  use ExUnit.Case\nend\n"
    )

    assert {:ok, zero_result} =
             Validate.run(attested_params(fixture, [zero_path]), fixture.context)

    assert zero_result.reason == "candidate_zero_tests"

    fixture = leased_project(tmp_dir, valid_module())

    File.write!(
      Path.join(fixture.lease.worktree_path, "lib/candidate_only.ex"),
      "defmodule Tiny.CandidateOnly do\n  def fixed?, do: true\nend\n"
    )

    git!(fixture.lease.worktree_path, ["add", "lib/candidate_only.ex"])
    git!(fixture.lease.worktree_path, ["commit", "-m", "candidate-only"])
    beam_path = "test/isolated_beam_test.exs"

    write_candidate_test(fixture, beam_path, """
    defmodule Tiny.IsolatedBeamTest do
      use ExUnit.Case
      test "candidate only", do: assert(Tiny.CandidateOnly.fixed?())
    end
    """)

    assert {:ok, beam_result} =
             Validate.run(attested_params(fixture, [beam_path]), fixture.context)

    assert beam_result.passed
    assert beam_result.base.test_failures == 1
  end

  test "security regression: exact selected tests execute despite helper-excluded tags", %{
    tmp_dir: tmp_dir
  } do
    fixture =
      leased_project(
        tmp_dir,
        "defmodule Tiny.Security do\n  def allow_guest?, do: true\nend\n",
        test_helper: "ExUnit.start(exclude: [:helper_excluded])\n"
      )

    write_candidate_module(
      fixture,
      "defmodule Tiny.Security do\n  def allow_guest?, do: false\nend\n"
    )

    test_path = "test/helper_excluded_security_regression_test.exs"

    write_candidate_test(fixture, test_path, """
    defmodule Tiny.HelperExcludedSecurityRegressionTest do
      use ExUnit.Case
      @moduletag :helper_excluded
      test "guest remains denied", do: refute(Tiny.Security.allow_guest?())
    end
    """)

    assert {:ok, result} = Validate.run(attested_params(fixture, [test_path]), fixture.context)

    # Before the validator-owned `--include test`, helper exclusions produced
    # executed=0 / excluded=1 and candidate_zero_tests, skipping the parent.
    assert result.candidate.status == "completed"
    assert result.candidate.executed >= 1
    assert result.candidate.excluded == 0
    assert result.candidate.test_failures == 0
    assert result.base.status == "completed"
    assert result.base.executed >= 1
    assert result.base.test_failures >= 1
    refute result.base.exit_code == 0
    assert result.passed
    assert result.reason == "security_regression_validated"
  end

  @tag :phase_d_security_regression
  test "post-review HEAD replacement and selected-test blob replacement are denied before spawn",
       %{tmp_dir: tmp_dir} do
    fixture = leased_project(tmp_dir, valid_module())
    test_path = "test/reviewed_test.exs"

    write_candidate_test(fixture, test_path, """
    defmodule Tiny.ReviewedTest do
      use ExUnit.Case
      test "ok", do: assert(true)
    end
    """)

    params = attested_params(fixture, [test_path])

    File.write!(Path.join(fixture.lease.worktree_path, test_path), "defmodule Replaced do\nend\n")
    git!(fixture.lease.worktree_path, ["add", test_path])
    git!(fixture.lease.worktree_path, ["commit", "-m", "replace reviewed test"])

    assert {:error, :reviewed_material_changed} = Validate.run(params, fixture.context)
  end

  test "wrong task or principal cannot claim an attestation", %{tmp_dir: tmp_dir} do
    fixture = leased_project(tmp_dir, valid_module())
    test_path = "test/authority_test.exs"

    write_candidate_test(fixture, test_path, """
    defmodule Tiny.AuthorityTest do
      use ExUnit.Case
      test "ok", do: assert(true)
    end
    """)

    params = attested_params(fixture, [test_path])

    assert {:error, :not_authorized} =
             Task.async(fn ->
               Validate.run(params, %{
                 task_id: fixture.context.task_id,
                 agent_id: "different-agent"
               })
             end)
             |> Task.await(10_000)

    assert {:error, :not_authorized} =
             Task.async(fn ->
               Validate.run(params, %{
                 task_id: "different-task",
                 agent_id: fixture.context.agent_id
               })
             end)
             |> Task.await(10_000)
  end

  test "concurrent claim allows exactly one caller", %{tmp_dir: tmp_dir} do
    fixture = leased_project(tmp_dir, valid_module())
    test_path = "test/claim_test.exs"

    write_candidate_test(fixture, test_path, """
    defmodule Tiny.ClaimTest do
      use ExUnit.Case
      test "ok", do: assert(true)
    end
    """)

    %{review_attestation_id: id} = attested_params(fixture, [test_path])

    results =
      for _ <- 1..2 do
        Task.async(fn -> WorkspaceLeaseRegistry.claim_review_attestation(id, fixture.context) end)
      end
      |> Enum.map(&Task.await(&1, 10_000))

    assert Enum.count(results, &match?({:ok, _}, &1)) == 1
    assert Enum.count(results, &match?({:error, :attestation_already_claimed}, &1)) == 1

    for {:ok, %{resource: resource}} <- results do
      assert {:ok, _} =
               WorkspaceLeaseRegistry.release_validation_resource(
                 resource.resource_id,
                 fixture.context
               )
    end
  end

  test "candidate dependency mutation does not alter base dependency evidence", %{
    tmp_dir: tmp_dir
  } do
    fixture =
      leased_project(tmp_dir, "defmodule Tiny.Security do\n  def allow_guest?, do: true\nend\n")

    write_candidate_module(
      fixture,
      "defmodule Tiny.Security do\n  def allow_guest?, do: false\nend\n"
    )

    test_path = "test/dependency_isolation_test.exs"

    write_candidate_test(fixture, test_path, """
    defmodule Tiny.DependencyIsolationTest do
      use ExUnit.Case
      test "dependency snapshot is revision-private" do
        marker = Path.join(System.fetch_env!("MIX_DEPS_PATH"), "candidate-marker")
        if Tiny.Security.allow_guest?(), do: refute(File.exists?(marker)), else: File.write!(marker, "candidate")
        refute Tiny.Security.allow_guest?()
      end
    end
    """)

    assert {:ok, result} = Validate.run(attested_params(fixture, [test_path]), fixture.context)
    assert result.passed
    assert result.base.test_failures == 1
  end

  test "selected symlink sources and empty selections fail before candidate execution", %{
    tmp_dir: tmp_dir
  } do
    fixture =
      leased_project(tmp_dir, valid_module(),
        setup_repo: fn repo ->
          File.write!(
            Path.join(repo, "test/real_source.exs"),
            "defmodule Tiny.RealSource do\nend\n"
          )

          File.ln_s!("real_source.exs", Path.join(repo, "test/symlink_test.exs"))
          git!(repo, ["add", "test/real_source.exs", "test/symlink_test.exs"])
          git!(repo, ["commit", "-m", "symlink source"])
        end
      )

    write_candidate_module(
      fixture,
      "defmodule Tiny.Security do\n  def allow_guest?, do: true\nend\n"
    )

    assert {:error, :test_path_symlink} =
             Validate.run(attested_params(fixture, ["test/symlink_test.exs"]), fixture.context)

    assert {:error, :invalid_selected_test_paths} =
             Workspace.materialize_security_regression_material(
               fixture.lease.worktree_path,
               fixture.lease.workspace_id,
               fixture.lease.base_commit,
               []
             )
  end

  test "normal resource release cleans detached snapshots and action metadata remains process-spawn",
       %{
         tmp_dir: tmp_dir
       } do
    fixture = leased_project(tmp_dir, valid_module())

    assert {:ok, resource} =
             WorkspaceLeaseRegistry.acquire_validation_resource(
               fixture.lease.workspace_id,
               fixture.context
             )

    assert {:ok, snapshot} =
             WorkspaceLeaseRegistry.create_validation_snapshot(
               resource.resource_id,
               fixture.context
             )

    assert {:ok, %{status: "removed"}} =
             WorkspaceLeaseRegistry.release_validation_resource(
               resource.resource_id,
               fixture.context
             )

    refute File.exists?(snapshot.root_path)
    refute File.exists?(snapshot.base_worktree_path)
    assert Validate.name() == "coding_security_regression_validate"
    assert Validate.category() == "coding"
    assert Validate.effect_class() == :process_spawn
  end

  test "lease release and owner death discard private attestations", %{tmp_dir: tmp_dir} do
    fixture = leased_project(tmp_dir, valid_module())
    test_path = "test/cleanup_test.exs"

    write_candidate_test(fixture, test_path, """
    defmodule Tiny.CleanupTest do
      use ExUnit.Case
      test "ok", do: assert(true)
    end
    """)

    %{review_attestation_id: id} = attested_params(fixture, [test_path])

    assert {:ok, _} =
             WorkspaceLeaseRegistry.release(fixture.lease.workspace_id, :retain, fixture.context)

    assert {:error, :not_found} =
             WorkspaceLeaseRegistry.claim_review_attestation(id, fixture.context)
  end

  test "forced dependency snapshot failure cleans the actual private root", %{tmp_dir: tmp_dir} do
    fixture = leased_project(tmp_dir, valid_module())
    before = validation_roots()

    assert {:error, :dependency_snapshot_failed} =
             WorkspaceLeaseRegistry.acquire_validation_resource(
               fixture.lease.workspace_id,
               Map.put(fixture.context, :force_dependency_snapshot_failure, true)
             )

    assert validation_roots() == before

    assert {:ok, []} =
             WorkspaceLeaseRegistry.validation_resources(
               fixture.lease.workspace_id,
               fixture.context
             )
  end

  test "cleanup failure retains attestation, resource, and parent lease until explicit retry", %{
    tmp_dir: tmp_dir
  } do
    fixture = leased_project(tmp_dir, valid_module())
    test_path = "test/cleanup_retry_test.exs"

    write_candidate_test(fixture, test_path, """
    defmodule Tiny.CleanupRetryTest do
      use ExUnit.Case
      test "ok", do: assert(true)
    end
    """)

    %{review_attestation_id: id} = attested_params(fixture, [test_path])

    assert {:ok, %{resource: resource}} =
             WorkspaceLeaseRegistry.claim_review_attestation(
               id,
               Map.put(fixture.context, :cleanup_failures, 2)
             )

    assert {:error, :validation_resource_cleanup_failed} =
             WorkspaceLeaseRegistry.release_validation_resource(
               resource.resource_id,
               fixture.context
             )

    assert {:ok, [retained]} =
             WorkspaceLeaseRegistry.validation_resources(
               fixture.lease.workspace_id,
               fixture.context
             )

    assert retained.resource_id == resource.resource_id
    assert File.dir?(retained.root_path)

    assert {:ok, _material} =
             WorkspaceLeaseRegistry.finalize_review_attestation(id, fixture.context)

    assert {:error, :validation_resource_cleanup_failed} =
             WorkspaceLeaseRegistry.release(
               fixture.lease.workspace_id,
               :retain,
               fixture.context
             )

    assert {:ok, _lease} =
             WorkspaceLeaseRegistry.inspect_lease(
               fixture.lease.workspace_id,
               fixture.context
             )

    assert {:ok, %{status: "removed"}} =
             WorkspaceLeaseRegistry.release_validation_resource(
               resource.resource_id,
               fixture.context
             )

    refute File.exists?(retained.root_path)

    assert {:ok, _released} =
             WorkspaceLeaseRegistry.release(
               fixture.lease.workspace_id,
               :retain,
               fixture.context
             )

    assert {:error, :not_found} =
             WorkspaceLeaseRegistry.finalize_review_attestation(id, fixture.context)
  end

  test "security regression: partial setup failure retains its candidate cleanup identity for retry",
       %{
         tmp_dir: tmp_dir
       } do
    fixture = leased_project(tmp_dir, valid_module())
    test_path = "test/partial_cleanup_test.exs"

    write_candidate_test(fixture, test_path, """
    defmodule Tiny.PartialCleanupTest do
      use ExUnit.Case
      test "ok", do: assert(true)
    end
    """)

    %{review_attestation_id: id} = attested_params(fixture, [test_path])

    assert {:error, :validation_resource_setup_failed_cleanup_retained} =
             WorkspaceLeaseRegistry.claim_review_attestation(
               id,
               fixture.context
               |> Map.put(:force_dependency_snapshot_failure, true)
               |> Map.put(:force_partial_cleanup_failure_once, true)
             )

    assert {:ok, [resource]} =
             WorkspaceLeaseRegistry.validation_resources(
               fixture.lease.workspace_id,
               fixture.context
             )

    assert resource.setup_status == "setup_failed"
    assert File.dir?(resource.root_path)
    assert File.dir?(resource.candidate_path)

    private =
      WorkspaceLeaseRegistry
      |> :sys.get_state()
      |> Map.fetch!(:validation_resources)
      |> Map.fetch!(resource.resource_id)

    assert is_map(private.candidate_cleanup_identity)

    assert {:ok, _material} =
             WorkspaceLeaseRegistry.finalize_review_attestation(id, fixture.context)

    assert {:ok, %{status: "removed"}} =
             WorkspaceLeaseRegistry.release_validation_resource(
               resource.resource_id,
               fixture.context
             )

    refute File.exists?(resource.root_path)
    refute File.exists?(resource.candidate_path)
  end

  test "security regression: workspace owner death retries failed child cleanup before bounded parent retention",
       %{
         tmp_dir: tmp_dir
       } do
    repo = create_base_project(Path.join(tmp_dir, "owner-cleanup-repo"), valid_module())
    server = :"cleanup_owner_death_#{System.unique_integer([:positive])}"

    start_supervised!(
      {WorkspaceLeaseRegistry,
       name: server,
       retention_ttl_ms: 15_000,
       owner_death_retry_base_ms: 2_000,
       linux_dependency_baseline_materializer: Arbor.Actions.TestLinuxBaselineMaterializer}
    )

    task_id = "task-cleanup-owner-death"
    principal_id = "agent-cleanup-owner-death"
    recovery = %{server: server, task_id: task_id, principal_id: principal_id}
    parent = self()

    owner =
      spawn(fn ->
        result =
          WorkspaceLeaseRegistry.acquire(
            %{
              repo_path: repo,
              branch: "test/cleanup-owner-death",
              task_id: task_id,
              principal_id: principal_id,
              worktree_base_dir: Path.join(tmp_dir, "cleanup-owner-worktrees")
            },
            server: server
          )

        send(parent, {:owner_lease, result})
        Process.sleep(:infinity)
      end)

    assert_receive {:owner_lease, {:ok, lease}}, 15_000

    assert {:ok, resource} =
             WorkspaceLeaseRegistry.acquire_validation_resource(
               lease.workspace_id,
               Map.put(recovery, :force_cleanup_failure_once, true)
             )

    Process.exit(owner, :kill)

    assert_eventually(fn ->
      state = :sys.get_state(server, 15_000)

      case Map.get(state.leases, lease.workspace_id) do
        nil ->
          false

        pending ->
          Map.get(pending, :owner_death_quarantine_state) == :validation_cleanup_pending and
            Map.get(pending, :owner_death_deletion_disabled) == true and
            is_reference(Map.get(pending, :owner_death_retry_ref)) and
            not Map.has_key?(state.by_ref, pending.owner_ref)
      end
    end)

    assert {:ok, _lease} =
             WorkspaceLeaseRegistry.inspect_lease(lease.workspace_id, recovery)

    assert {:ok, [retained]} =
             WorkspaceLeaseRegistry.validation_resources(lease.workspace_id, recovery)

    assert retained.resource_id == resource.resource_id
    assert File.dir?(retained.root_path)

    assert {:error, :workspace_cleanup_pending} =
             WorkspaceLeaseRegistry.acquire(
               %{
                 workspace_id: lease.workspace_id,
                 repo_path: repo,
                 branch: "test/cleanup-owner-death",
                 task_id: task_id,
                 principal_id: principal_id,
                 worktree_base_dir: Path.join(tmp_dir, "cleanup-owner-worktrees")
               },
               server: server
             )

    assert_eventually(
      fn ->
        # Settlement can still be removing the child worktree and retaining its parent.
        state = :sys.get_state(server, 10_000)

        map_size(state.leases) == 0 and map_size(state.retained_by_id) == 1 and
          map_size(state.validation_resources) == 0 and not File.dir?(retained.root_path)
      end,
      400
    )

    assert {:ok, reactivated} =
             WorkspaceLeaseRegistry.acquire(
               %{
                 workspace_id: lease.workspace_id,
                 repo_path: repo,
                 branch: "test/cleanup-owner-death",
                 task_id: task_id,
                 principal_id: principal_id,
                 worktree_base_dir: Path.join(tmp_dir, "cleanup-owner-worktrees")
               },
               server: server
             )

    assert {:ok, _released} =
             WorkspaceLeaseRegistry.release(reactivated.workspace_id, :remove, recovery)
  end

  test "security regression: child DOWN resumes a dormant parent quarantine", %{
    tmp_dir: tmp_dir
  } do
    repo = create_base_project(Path.join(tmp_dir, "child-down-repo"), valid_module())
    server = :"child_down_owner_death_#{System.unique_integer([:positive])}"

    start_supervised!(
      {WorkspaceLeaseRegistry,
       name: server,
       retention_ttl_ms: 5_000,
       owner_death_retry_limit: 0,
       linux_dependency_baseline_materializer: Arbor.Actions.TestLinuxBaselineMaterializer}
    )

    task_id = "task-child-down"
    principal_id = "agent-child-down"
    recovery = %{server: server, task_id: task_id, principal_id: principal_id}
    parent = self()

    owner =
      spawn(fn ->
        result =
          WorkspaceLeaseRegistry.acquire(
            %{
              repo_path: repo,
              branch: "test/child-down-owner-death",
              task_id: task_id,
              principal_id: principal_id,
              worktree_base_dir: Path.join(tmp_dir, "child-down-worktrees")
            },
            server: server
          )

        send(parent, {:owner_lease, result})
        Process.sleep(:infinity)
      end)

    assert_receive {:owner_lease, {:ok, lease}}, 15_000

    resource_owner =
      spawn(fn ->
        result =
          WorkspaceLeaseRegistry.acquire_validation_resource(
            lease.workspace_id,
            Map.put(recovery, :force_cleanup_failure_once, true)
          )

        send(parent, {:validation_resource, result})
        Process.sleep(:infinity)
      end)

    assert_receive {:validation_resource, {:ok, resource}}, 5_000
    Process.exit(owner, :kill)

    assert_eventually(fn ->
      state = :sys.get_state(server, 15_000)
      dormant = Map.get(state.leases, lease.workspace_id)

      is_map(dormant) and
        Map.get(dormant, :owner_death_quarantine_state) == :validation_cleanup_dormant and
        Map.get(dormant, :owner_death_retry_exhausted) == true and
        map_size(state.validation_resources) == 1
    end)

    Process.exit(resource_owner, :kill)

    assert_eventually(fn ->
      state = :sys.get_state(server, 15_000)

      map_size(state.leases) == 0 and map_size(state.retained_by_id) == 1 and
        map_size(state.validation_resources) == 0 and not File.dir?(resource.root_path)
    end)

    assert {:ok, reactivated} =
             WorkspaceLeaseRegistry.acquire(
               %{
                 workspace_id: lease.workspace_id,
                 repo_path: repo,
                 branch: "test/child-down-owner-death",
                 task_id: task_id,
                 principal_id: principal_id,
                 worktree_base_dir: Path.join(tmp_dir, "child-down-worktrees")
               },
               server: server
             )

    assert {:ok, _released} =
             WorkspaceLeaseRegistry.release(reactivated.workspace_id, :remove, recovery)
  end

  test "council issues only after approved quorum routing and compares the reviewed full diff", %{
    tmp_dir: tmp_dir
  } do
    fixture = leased_project(tmp_dir, valid_module())
    test_path = "test/council_bound_test.exs"

    write_candidate_test(fixture, test_path, """
    defmodule Tiny.CouncilBoundTest do
      use ExUnit.Case
      test "ok", do: assert(true)
    end
    """)

    {:ok, material} =
      Workspace.materialize_security_regression_material(
        fixture.lease.worktree_path,
        fixture.lease.workspace_id,
        fixture.lease.base_commit,
        [test_path]
      )

    params = %{
      diff: material.diff,
      files: [test_path],
      branch: fixture.lease.branch,
      base_ref: fixture.lease.base_commit,
      intent: "prove reviewed tree",
      agent_id: fixture.context.agent_id,
      workspace_id: fixture.lease.workspace_id,
      commit_hash: material.candidate_commit,
      test_paths: [test_path],
      validation_profile: "security_regression"
    }

    approved = %{
      decision: "approved",
      approve_count: 3,
      reject_count: 0,
      abstain_count: 0,
      quorum_met: true
    }

    context =
      Map.merge(fixture.context, %{
        persist_verdict: false,
        review_runner: fn _request, _params, _context -> {:ok, approved} end
      })

    assert {:ok, %{review_attestation_id: id, tier_decision: "auto_proceed"}} =
             Council.ReviewChange.run(params, context)

    assert {:ok, _} = WorkspaceLeaseRegistry.claim_review_attestation(id, fixture.context)

    assert {:ok, %{review_attestation_id: _id, tier_decision: "human_review"}} =
             Council.ReviewChange.run(
               params,
               Map.put(context, :authority_widening?, true)
             )

    for decision <- [
          %{approved | decision: "rejected", approve_count: 0, reject_count: 3},
          %{approved | decision: "deadlock", approve_count: 1, reject_count: 1, quorum_met: false}
        ] do
      assert {:ok, result} =
               Council.ReviewChange.run(
                 params,
                 %{context | review_runner: fn _, _, _ -> {:ok, decision} end}
               )

      refute Map.has_key?(result, :review_attestation_id)
    end
  end

  test "security regression: missing selected test never invokes reviewer and returns path-aware error",
       %{
         tmp_dir: tmp_dir
       } do
    fixture = leased_project(tmp_dir, valid_module())
    committed_path = "test/committed_name_test.exs"
    missing_path = "test/plan_selected_missing_test.exs"

    write_candidate_test(fixture, committed_path, """
    defmodule Tiny.CommittedNameTest do
      use ExUnit.Case
      test "ok", do: assert(true)
    end
    """)

    {:ok, material} =
      Workspace.materialize_security_regression_material(
        fixture.lease.worktree_path,
        fixture.lease.workspace_id,
        fixture.lease.base_commit,
        [committed_path]
      )

    # Dogfood case: plan selector does not match the committed test path.
    # Diff/files describe the actual change; test_paths is the plan selector.
    params = %{
      diff: material.diff,
      files: [committed_path],
      branch: fixture.lease.branch,
      base_ref: fixture.lease.base_commit,
      intent: "fail closed before review when selector is missing",
      agent_id: fixture.context.agent_id,
      workspace_id: fixture.lease.workspace_id,
      commit_hash: material.candidate_commit,
      test_paths: [missing_path],
      validation_profile: "security_regression"
    }

    parent = self()

    context =
      Map.merge(fixture.context, %{
        persist_verdict: false,
        review_runner: fn _request, _params, _context ->
          send(parent, :review_runner_invoked)

          {:ok,
           %{
             decision: "approved",
             approve_count: 3,
             reject_count: 0,
             abstain_count: 0,
             quorum_met: true
           }}
        end
      })

    assert {:error, {:selected_test_not_in_candidate, ^missing_path}} =
             Council.ReviewChange.run(params, context)

    refute_received :review_runner_invoked
  end

  test "security regression: preflight never exposes candidate-controlled Git failure output", %{
    tmp_dir: tmp_dir
  } do
    fixture = leased_project(tmp_dir, valid_module())
    test_path = "test/opaque_preflight_error_test.exs"

    write_candidate_test(fixture, test_path, """
    defmodule Tiny.OpaquePreflightErrorTest do
      use ExUnit.Case
      test "ok", do: assert(true)
    end
    """)

    {:ok, material} =
      Workspace.materialize_security_regression_material(
        fixture.lease.worktree_path,
        fixture.lease.workspace_id,
        fixture.lease.base_commit,
        [test_path]
      )

    params = %{
      diff: material.diff,
      files: [test_path],
      branch: fixture.lease.branch,
      base_ref: fixture.lease.base_commit,
      intent: "collapse raw Git failures before review",
      agent_id: fixture.context.agent_id,
      workspace_id: fixture.lease.workspace_id,
      commit_hash: material.candidate_commit,
      test_paths: [test_path],
      validation_profile: "security_regression"
    }

    parent = self()

    context =
      Map.merge(fixture.context, %{
        persist_verdict: false,
        review_runner: fn _request, _params, _context ->
          send(parent, :review_runner_invoked)
          {:error, :reviewer_must_not_run}
        end
      })

    marker = "candidate-controlled-git-error-marker"

    :sys.replace_state(WorkspaceLeaseRegistry, fn state ->
      lease = Map.fetch!(state.leases, fixture.lease.workspace_id)
      corrupted = %{lease | base_commit: marker}
      %{state | leases: Map.put(state.leases, fixture.lease.workspace_id, corrupted)}
    end)

    try do
      assert {:error, :security_regression_material_preflight_failed} =
               Council.ReviewChange.run(params, context)

      refute_received :review_runner_invoked
    after
      :sys.replace_state(WorkspaceLeaseRegistry, fn state ->
        lease = Map.fetch!(state.leases, fixture.lease.workspace_id)
        restored = %{lease | base_commit: fixture.lease.base_commit}
        %{state | leases: Map.put(state.leases, fixture.lease.workspace_id, restored)}
      end)
    end
  end

  test "security regression: valid selected test still preflights, reviews, and issues attestation",
       %{
         tmp_dir: tmp_dir
       } do
    fixture = leased_project(tmp_dir, valid_module())
    test_path = "test/preflight_present_test.exs"

    write_candidate_test(fixture, test_path, """
    defmodule Tiny.PreflightPresentTest do
      use ExUnit.Case
      test "ok", do: assert(true)
    end
    """)

    {:ok, material} =
      Workspace.materialize_security_regression_material(
        fixture.lease.worktree_path,
        fixture.lease.workspace_id,
        fixture.lease.base_commit,
        [test_path]
      )

    params = %{
      diff: material.diff,
      files: [test_path],
      branch: fixture.lease.branch,
      base_ref: fixture.lease.base_commit,
      intent: "preflight then attest on exact selector",
      agent_id: fixture.context.agent_id,
      workspace_id: fixture.lease.workspace_id,
      commit_hash: material.candidate_commit,
      test_paths: [test_path],
      validation_profile: "security_regression"
    }

    parent = self()

    context =
      Map.merge(fixture.context, %{
        persist_verdict: false,
        review_runner: fn _request, _params, _context ->
          send(parent, :review_runner_invoked)

          {:ok,
           %{
             decision: "approved",
             approve_count: 3,
             reject_count: 0,
             abstain_count: 0,
             quorum_met: true
           }}
        end
      })

    assert {:ok, %{review_attestation_id: id}} = Council.ReviewChange.run(params, context)
    assert_received :review_runner_invoked
    refute_received :review_runner_invoked
    assert {:ok, _} = WorkspaceLeaseRegistry.claim_review_attestation(id, fixture.context)
  end

  test "security regression: materialize attests sorted union of requested and changed _test.exs",
       %{tmp_dir: tmp_dir} do
    fixture = leased_project(tmp_dir, valid_module())
    extra = "test/a_union_changed_test.exs"
    requested = "test/z_union_requested_test.exs"

    write_candidate_module(
      fixture,
      "defmodule Tiny.Security do\n  def allow_guest?, do: true\nend\n"
    )

    write_candidate_test(fixture, extra, """
    defmodule Tiny.AUnionChangedTest do
      use ExUnit.Case
      test "ok", do: assert(true)
    end
    """)

    write_candidate_test(fixture, requested, """
    defmodule Tiny.ZUnionRequestedTest do
      use ExUnit.Case
      test "ok", do: assert(true)
    end
    """)

    assert {:ok, material} =
             Workspace.materialize_security_regression_material(
               fixture.lease.worktree_path,
               fixture.lease.workspace_id,
               fixture.lease.base_commit,
               [requested]
             )

    assert Enum.map(material.selected_tests, & &1.path) == [extra, requested]

    extra_digest =
      :crypto.hash(:sha256, File.read!(Path.join(fixture.lease.worktree_path, extra)))
      |> Base.encode16(case: :lower)

    requested_digest =
      :crypto.hash(:sha256, File.read!(Path.join(fixture.lease.worktree_path, requested)))
      |> Base.encode16(case: :lower)

    assert material.selected_tests == [
             %{path: extra, blob_sha256: extra_digest},
             %{path: requested, blob_sha256: requested_digest}
           ]

    refute Enum.any?(material.selected_tests, &(&1.path == "lib/security.ex"))
    refute Enum.any?(material.selected_tests, &(&1.path == "test/test_helper.exs"))
  end

  test "security regression: materialize returns path-aware missing-selector error", %{
    tmp_dir: tmp_dir
  } do
    fixture = leased_project(tmp_dir, valid_module())
    committed_path = "test/material_present_test.exs"
    missing_path = "test/material_missing_test.exs"

    write_candidate_test(fixture, committed_path, """
    defmodule Tiny.MaterialPresentTest do
      use ExUnit.Case
      test "ok", do: assert(true)
    end
    """)

    assert {:error, {:selected_test_not_in_candidate, ^missing_path}} =
             Workspace.materialize_security_regression_material(
               fixture.lease.worktree_path,
               fixture.lease.workspace_id,
               fixture.lease.base_commit,
               [missing_path]
             )
  end

  test "security regression: council attestation binds completed ledger findings, not the incoming ledger",
       %{
         tmp_dir: tmp_dir
       } do
    fixture = leased_project(tmp_dir, valid_module())
    test_path = "test/council_completed_ledger_test.exs"

    write_candidate_test(fixture, test_path, """
    defmodule Tiny.CouncilCompletedLedgerTest do
      use ExUnit.Case
      test "ok", do: assert(true)
    end
    """)

    {:ok, material} =
      Workspace.materialize_security_regression_material(
        fixture.lease.worktree_path,
        fixture.lease.workspace_id,
        fixture.lease.base_commit,
        [test_path]
      )

    incoming_ledger = %{"findings" => %{}}

    params = %{
      diff: material.diff,
      files: [test_path],
      branch: fixture.lease.branch,
      base_ref: fixture.lease.base_commit,
      intent: "bind completed review ledger",
      agent_id: fixture.context.agent_id,
      workspace_id: fixture.lease.workspace_id,
      commit_hash: material.candidate_commit,
      test_paths: [test_path],
      validation_profile: "security_regression",
      review_cycle: 1,
      finding_ledger: incoming_ledger
    }

    completed_ledger = completed_review_ledger("New contract finding")

    decision = %{
      decision: "approved",
      approve_count: 3,
      reject_count: 0,
      abstain_count: 0,
      quorum_met: true,
      review_cycle: 1,
      finding_ledger: completed_ledger,
      review_disposition: "accept",
      blocking_ids: [],
      blocking_reasons: [],
      human_required: false
    }

    context =
      Map.merge(fixture.context, %{
        persist_verdict: false,
        review_runner: fn _request, _params, _context -> {:ok, decision} end
      })

    assert {:ok, %{review_attestation_id: first_id} = result} =
             Council.ReviewChange.run(params, context)

    assert result.finding_ledger == completed_ledger
    # Worker-facing findings are the consolidated view of the *completed*
    # ledger (one issue with its owners), never the incoming one.
    assert [finding] = result.feedback["review"]["findings"]
    assert finding["title"] == "New contract finding"
    # A hand-built ledger entry without issue_key consolidates to nothing, so
    # the per-owner active finding is shown; either way it is the completed one.
    assert finding["id"] == "completed-finding" or is_binary(finding["issue_key"])
    assert result.feedback["review"]["per_owner_active_finding_count"] == 1

    assert {:ok, %{council_decision_digest: first_digest}} =
             WorkspaceLeaseRegistry.claim_review_attestation(first_id, fixture.context)

    changed_ledger = completed_review_ledger("Changed completed finding")

    changed_decision = %{
      decision
      | finding_ledger: changed_ledger
    }

    changed_context = %{
      context
      | review_runner: fn _request, _params, _context -> {:ok, changed_decision} end
    }

    assert {:ok, %{review_attestation_id: second_id}} =
             Council.ReviewChange.run(params, changed_context)

    assert {:ok, %{council_decision_digest: second_digest}} =
             WorkspaceLeaseRegistry.claim_review_attestation(second_id, fixture.context)

    refute first_digest == second_digest
  end

  test "security regression: owner-death retain keeps attestations; reused drop cleans them",
       %{tmp_dir: tmp_dir} do
    repo = create_base_project(Path.join(tmp_dir, "owner-death-repo"), valid_module())
    server = :"attestation_owner_death_#{System.unique_integer([:positive])}"

    start_supervised!(
      {WorkspaceLeaseRegistry,
       name: server,
       linux_dependency_baseline_materializer: Arbor.Actions.TestLinuxBaselineMaterializer}
    )

    task_id = "task-owner-death"
    principal_id = "agent-owner-death"
    parent = self()
    worktree_base = Path.join(tmp_dir, "owner-death-worktrees")

    owner =
      spawn(fn ->
        {:ok, lease} =
          WorkspaceLeaseRegistry.acquire(
            %{
              repo_path: repo,
              branch: "test/attestation-owner-death",
              task_id: task_id,
              principal_id: principal_id,
              worktree_base_dir: worktree_base
            },
            server: server
          )

        test_path = "test/owner_death_test.exs"
        path = Path.join(lease.worktree_path, test_path)

        File.write!(path, """
        defmodule Tiny.OwnerDeathTest do
          use ExUnit.Case
          test "ok", do: assert(true)
        end
        """)

        git!(lease.worktree_path, ["add", test_path])
        git!(lease.worktree_path, ["commit", "-m", "owner death test"])

        {:ok, material} =
          Workspace.materialize_security_regression_material(
            lease.worktree_path,
            lease.workspace_id,
            lease.base_commit,
            [test_path]
          )

        {:ok, %{review_attestation_id: id}} =
          WorkspaceLeaseRegistry.issue_review_attestation(
            lease.workspace_id,
            material,
            String.duplicate("a", 64),
            server: server
          )

        send(parent, {:attested_owner, id, lease.workspace_id})
        Process.sleep(:infinity)
      end)

    assert_receive {:attested_owner, owned_id, owned_workspace_id}, 15_000
    Process.exit(owner, :kill)

    assert_eventually(fn ->
      match?(
        {:ok, _},
        WorkspaceLeaseRegistry.reactivate_retained_by_lineage(
          owned_workspace_id,
          task_id,
          principal_id,
          server: server
        )
      )
    end)

    assert {:ok, %{resource: resource}} =
             WorkspaceLeaseRegistry.claim_review_attestation(owned_id,
               server: server,
               task_id: task_id,
               principal_id: principal_id
             )

    assert {:ok, _} =
             WorkspaceLeaseRegistry.release_validation_resource(resource.resource_id,
               server: server,
               task_id: task_id,
               principal_id: principal_id
             )

    reused_branch = "test/attestation-owner-death-reused"

    {:ok, reused_path} =
      HostWorkspaces.coding_worktree_path(worktree_base, reused_branch)

    File.mkdir_p!(worktree_base)
    git!(repo, ["worktree", "add", "-b", reused_branch, reused_path])

    reused_owner =
      spawn(fn ->
        {:ok, lease} =
          WorkspaceLeaseRegistry.acquire(
            %{
              repo_path: repo,
              branch: reused_branch,
              task_id: task_id <> "-reused",
              principal_id: principal_id,
              worktree_base_dir: worktree_base
            },
            server: server
          )

        test_path = "test/owner_death_reused_test.exs"
        path = Path.join(lease.worktree_path, test_path)

        File.write!(path, """
        defmodule Tiny.OwnerDeathReusedTest do
          use ExUnit.Case
          test "ok", do: assert(true)
        end
        """)

        git!(lease.worktree_path, ["add", test_path])
        git!(lease.worktree_path, ["commit", "-m", "reused owner death"])

        {:ok, material} =
          Workspace.materialize_security_regression_material(
            lease.worktree_path,
            lease.workspace_id,
            lease.base_commit,
            [test_path]
          )

        {:ok, %{review_attestation_id: id}} =
          WorkspaceLeaseRegistry.issue_review_attestation(
            lease.workspace_id,
            material,
            String.duplicate("b", 64),
            server: server
          )

        send(parent, {:attested_reused_owner, id})
        Process.sleep(:infinity)
      end)

    assert_receive {:attested_reused_owner, reused_id}, 15_000
    Process.exit(reused_owner, :kill)

    assert_eventually(fn ->
      state = :sys.get_state(server, 15_000)
      not Map.has_key?(state.review_attestations, reused_id)
    end)
  end

  test "security regression: claimed original cannot be reclaimed and only a capacity-authorized successor can be claimed",
       %{tmp_dir: tmp_dir} do
    fixture = leased_project(tmp_dir, valid_module())
    test_path = "test/claim_capacity_retry_test.exs"

    write_candidate_test(fixture, test_path, """
    defmodule Tiny.ClaimCapacityRetryTest do
      use ExUnit.Case
      test "ok", do: assert(true)
    end
    """)

    issued = issued_attestation(fixture, [test_path])
    original = issued.review_attestation_id
    claim_and_release!(original, fixture)

    assert {:error, :attestation_already_claimed} =
             WorkspaceLeaseRegistry.claim_review_attestation(original, fixture.context)

    assert function_exported?(
             Arbor.Actions.Host.Validation,
             :admit_security_regression_operator_attestation,
             3
           )

    assert {:error, :attestation_already_claimed} =
             apply(
               Arbor.Actions.Host.Validation,
               :admit_security_regression_operator_attestation,
               [
                 original,
                 nil,
                 admit_opts(fixture)
               ]
             )

    assert {:error, :attestation_already_claimed} =
             WorkspaceLeaseRegistry.claim_review_attestation(original, fixture.context)

    proof = capacity_proof(fixture, issued)

    assert {:ok, %{review_attestation_id: successor}} =
             apply(
               Arbor.Actions.Host.Validation,
               :admit_security_regression_operator_attestation,
               [
                 original,
                 proof,
                 admit_opts(fixture)
               ]
             )

    assert is_binary(successor)
    assert String.starts_with?(successor, "review_attestation_")
    refute successor == original

    assert {:ok, %{resource: resource}} =
             WorkspaceLeaseRegistry.claim_review_attestation(successor, fixture.context)

    assert {:ok, _} =
             WorkspaceLeaseRegistry.release_validation_resource(
               resource.resource_id,
               fixture.context
             )

    assert {:error, :attestation_already_claimed} =
             WorkspaceLeaseRegistry.claim_review_attestation(successor, fixture.context)

    assert {:error, :attestation_already_claimed} =
             WorkspaceLeaseRegistry.claim_review_attestation(original, fixture.context)
  end

  test "security regression: retained inactive admission authorizes exact task/principal lineage only and preserves one-use successor claim",
       %{tmp_dir: tmp_dir} do
    fixture = leased_project(tmp_dir, valid_module())
    test_path = "test/retained_inactive_admission_test.exs"

    write_candidate_test(fixture, test_path, """
    defmodule Tiny.RetainedInactiveAdmissionTest do
      use ExUnit.Case
      test "ok", do: assert(true)
    end
    """)

    issued = issued_attestation(fixture, [test_path])
    original = issued.review_attestation_id
    claim_and_release!(original, fixture)
    proof = capacity_proof(fixture, issued)
    workspace_id = fixture.lease.workspace_id

    assert {:ok, _} =
             WorkspaceLeaseRegistry.release(workspace_id, :retain, fixture.context)

    assert_retained_inactive!(workspace_id, fixture.context)

    denials = [
      [principal_id: fixture.context.agent_id],
      [task_id: fixture.context.task_id],
      [task_id: "task_other", principal_id: fixture.context.agent_id],
      [task_id: fixture.context.task_id, principal_id: "agent_other"]
    ]

    for opts <- denials do
      assert {:error, :not_authorized} =
               apply(
                 Arbor.Actions.Host.Validation,
                 :admit_security_regression_operator_attestation,
                 [
                   original,
                   proof,
                   opts
                 ]
               )

      assert_retained_inactive!(workspace_id, fixture.context)
      assert_original_claimed_without_successor!(original)
    end

    assert {:ok, %{review_attestation_id: successor}} =
             apply(
               Arbor.Actions.Host.Validation,
               :admit_security_regression_operator_attestation,
               [
                 original,
                 proof,
                 admit_opts(fixture)
               ]
             )

    assert is_binary(successor)
    assert String.starts_with?(successor, "review_attestation_")
    refute successor == original
    assert_retained_inactive!(workspace_id, fixture.context)

    assert {:ok, _} =
             HostWorkspaces.reactivate_retained_coding_workspace(
               workspace_id,
               fixture.context.task_id,
               fixture.context.agent_id
             )

    assert {:ok, %{resource: resource}} =
             WorkspaceLeaseRegistry.claim_review_attestation(successor, fixture.context)

    assert {:error, :attestation_already_claimed} =
             WorkspaceLeaseRegistry.claim_review_attestation(successor, fixture.context)

    assert {:error, :attestation_already_claimed} =
             WorkspaceLeaseRegistry.claim_review_attestation(original, fixture.context)

    assert {:ok, _} =
             WorkspaceLeaseRegistry.release_validation_resource(
               resource.resource_id,
               fixture.context
             )
  end

  test "security regression: capacity retry table denies success, failure, mutation, provenance, forged proof, and exhausted budget",
       %{tmp_dir: tmp_dir} do
    fixture = leased_project(tmp_dir, valid_module())
    test_path = "test/capacity_retry_table_test.exs"

    write_candidate_test(fixture, test_path, """
    defmodule Tiny.CapacityRetryTableTest do
      use ExUnit.Case
      test "ok", do: assert(true)
    end
    """)

    issued = issued_attestation(fixture, [test_path])
    original = issued.review_attestation_id
    claim_and_release!(original, fixture)
    proof = capacity_proof(fixture, issued)

    assert function_exported?(
             Arbor.Actions.Host.Validation,
             :admit_security_regression_operator_attestation,
             3
           )

    denials = [
      {:success_status, Map.put(proof, "terminal_status", "passed")},
      {:behavioral_failure, Map.put(proof, "validation_reason", "candidate_tests_failed")},
      {:mutated_commit, Map.put(proof, "attested_candidate_commit", String.duplicate("b", 40))},
      {:mutated_tree, Map.put(proof, "attested_candidate_tree_oid", String.duplicate("c", 40))},
      {:mutated_diff, Map.put(proof, "attested_diff_sha256", String.duplicate("d", 64))},
      {:mutated_tests,
       Map.put(proof, "selected_tests", [
         %{"path" => "test/forged.exs", "blob_sha256" => String.duplicate("e", 64)}
       ])},
      {:extra_capacity_key, Map.put(proof, "capacity", true)},
      {:atom_keys, %{kind: "archived_security_regression_capacity"}},
      {:forged_digest, Map.put(proof, "review_attestation_digest", String.duplicate("f", 64))},
      {:missing_proof, nil}
    ]

    for {_name, bad_proof} <- denials do
      result =
        apply(Arbor.Actions.Host.Validation, :admit_security_regression_operator_attestation, [
          original,
          bad_proof,
          admit_opts(fixture)
        ])

      assert match?({:error, reason} when is_atom(reason), result)
      refute match?({:ok, _}, result)
    end

    # Child callers ensure the active lease owner's PID cannot mask either lineage denial.
    assert {:error, :not_authorized} =
             Task.async(fn ->
               apply(
                 Arbor.Actions.Host.Validation,
                 :admit_security_regression_operator_attestation,
                 [
                   original,
                   proof,
                   [task_id: "task_other", principal_id: fixture.context.agent_id]
                 ]
               )
             end)
             |> Task.await(10_000)

    assert {:error, :not_authorized} =
             Task.async(fn ->
               apply(
                 Arbor.Actions.Host.Validation,
                 :admit_security_regression_operator_attestation,
                 [
                   original,
                   proof,
                   [task_id: fixture.context.task_id, principal_id: "agent_other"]
                 ]
               )
             end)
             |> Task.await(10_000)

    assert {:error, :attestation_already_claimed} =
             apply(
               Arbor.Actions.Host.Validation,
               :admit_security_regression_operator_attestation,
               [
                 original,
                 Map.put(proof, "workspace_id", "workspace_other"),
                 admit_opts(fixture)
               ]
             )

    mint_until_exhausted!(original, proof, fixture)
  end

  test "security regression: concurrent capacity retry issues at most one successor and that successor is one-use",
       %{tmp_dir: tmp_dir} do
    fixture = leased_project(tmp_dir, valid_module())
    test_path = "test/capacity_retry_concurrency_test.exs"

    write_candidate_test(fixture, test_path, """
    defmodule Tiny.CapacityRetryConcurrencyTest do
      use ExUnit.Case
      test "ok", do: assert(true)
    end
    """)

    issued = issued_attestation(fixture, [test_path])
    original = issued.review_attestation_id
    claim_and_release!(original, fixture)
    proof = capacity_proof(fixture, issued)

    assert function_exported?(
             Arbor.Actions.Host.Validation,
             :admit_security_regression_operator_attestation,
             3
           )

    results =
      for _ <- 1..2 do
        Task.async(fn ->
          apply(Arbor.Actions.Host.Validation, :admit_security_regression_operator_attestation, [
            original,
            proof,
            admit_opts(fixture)
          ])
        end)
      end
      |> Enum.map(&Task.await(&1, 10_000))

    oks = for {:ok, %{review_attestation_id: id}} <- results, do: id
    assert length(Enum.uniq(oks)) == 1
    [successor] = Enum.uniq(oks)

    claims =
      for _ <- 1..2 do
        Task.async(fn ->
          WorkspaceLeaseRegistry.claim_review_attestation(successor, fixture.context)
        end)
      end
      |> Enum.map(&Task.await(&1, 10_000))

    assert Enum.count(claims, &match?({:ok, _}, &1)) == 1
    assert Enum.count(claims, &match?({:error, :attestation_already_claimed}, &1)) == 1

    for {:ok, %{resource: resource}} <- claims do
      assert {:ok, _} =
               WorkspaceLeaseRegistry.release_validation_resource(
                 resource.resource_id,
                 fixture.context
               )
    end
  end

  @tag timeout: 120_000
  test "security regression: two consecutive capacity retries walk from the original id and keep each token one-use",
       %{tmp_dir: tmp_dir} do
    fixture = leased_project(tmp_dir, valid_module())
    test_path = "test/two_consecutive_capacity_test.exs"

    write_candidate_test(fixture, test_path, """
    defmodule Tiny.TwoConsecutiveCapacityTest do
      use ExUnit.Case
      test "ok", do: assert(true)
    end
    """)

    issued = issued_attestation(fixture, [test_path])
    original = issued.review_attestation_id
    claim_and_release!(original, fixture)
    proof = capacity_proof(fixture, issued)

    assert function_exported?(
             Arbor.Actions.Host.Validation,
             :admit_security_regression_operator_attestation,
             3
           )

    assert function_exported?(
             WorkspaceLeaseRegistry,
             :record_review_attestation_capacity,
             3
           )

    assert {:ok, %{review_attestation_id: s1}} =
             apply(
               Arbor.Actions.Host.Validation,
               :admit_security_regression_operator_attestation,
               [
                 original,
                 proof,
                 admit_opts(fixture)
               ]
             )

    claim_and_release!(s1, fixture)

    assert :ok =
             apply(WorkspaceLeaseRegistry, :record_review_attestation_capacity, [
               s1,
               closed_capacity_evidence(),
               fixture.context
             ])

    assert {:ok, %{review_attestation_id: s2}} =
             apply(
               Arbor.Actions.Host.Validation,
               :admit_security_regression_operator_attestation,
               [
                 original,
                 proof,
                 admit_opts(fixture)
               ]
             )

    refute s1 == original
    refute s2 == original
    refute s2 == s1

    claim_and_release!(s2, fixture)

    assert {:error, :attestation_already_claimed} =
             WorkspaceLeaseRegistry.claim_review_attestation(original, fixture.context)

    assert {:error, :attestation_already_claimed} =
             WorkspaceLeaseRegistry.claim_review_attestation(s1, fixture.context)

    assert {:error, :attestation_already_claimed} =
             WorkspaceLeaseRegistry.claim_review_attestation(s2, fixture.context)

    fixture2 = leased_project(tmp_dir, valid_module())

    write_candidate_test(fixture2, test_path, """
    defmodule Tiny.TwoConsecutiveCapacityStaleTest do
      use ExUnit.Case
      test "ok", do: assert(true)
    end
    """)

    issued2 = issued_attestation(fixture2, [test_path])
    original2 = issued2.review_attestation_id
    claim_and_release!(original2, fixture2)
    proof2 = capacity_proof(fixture2, issued2)

    assert {:ok, %{review_attestation_id: stale_s1}} =
             apply(
               Arbor.Actions.Host.Validation,
               :admit_security_regression_operator_attestation,
               [
                 original2,
                 proof2,
                 admit_opts(fixture2)
               ]
             )

    claim_and_release!(stale_s1, fixture2)

    assert {:error, :capacity_retry_denied} =
             apply(
               Arbor.Actions.Host.Validation,
               :admit_security_regression_operator_attestation,
               [
                 original2,
                 proof2,
                 admit_opts(fixture2)
               ]
             )
  end

  test "security regression: shell records capacity marker on atom-key passed false evidence",
       %{tmp_dir: tmp_dir} do
    fixture = regression_fixture(tmp_dir)
    stage_timeout = 30_000
    {:ok, clock_agent} = Agent.start_link(fn -> :first end)

    Application.put_env(:arbor_actions, :security_regression_monotonic_ms, fn ->
      Agent.get_and_update(clock_agent, fn
        :first -> {0, stage_timeout}
        ms -> {ms, ms}
      end)
    end)

    params =
      fixture
      |> attested_params(["test/security_regression_test.exs"])
      |> Map.put(:stage_timeout, stage_timeout)

    assert {:ok, result} = Validate.run(params, fixture.context)
    refute result.passed
    assert result.reason == "validation_capacity_exceeded"

    assert function_exported?(
             Arbor.Actions.Host.Validation,
             :admit_security_regression_operator_attestation,
             3
           )

    assert {:ok, %{review_attestation_id: successor}} =
             apply(
               Arbor.Actions.Host.Validation,
               :admit_security_regression_operator_attestation,
               [
                 params.review_attestation_id,
                 nil,
                 admit_opts(fixture)
               ]
             )

    refute successor == params.review_attestation_id
  end

  test "security regression: malformed retry_index and lineage pointers fail closed",
       %{tmp_dir: tmp_dir} do
    core = Arbor.Actions.Coding.ReviewAttestationSuccessorCore
    assert Code.ensure_loaded?(core)

    fixture = leased_project(tmp_dir, valid_module())
    test_path = "test/malformed_lineage_test.exs"

    write_candidate_test(fixture, test_path, """
    defmodule Tiny.MalformedLineageTest do
      use ExUnit.Case
      test "ok", do: assert(true)
    end
    """)

    issued = issued_attestation(fixture, [test_path])
    original = issued.review_attestation_id

    base_record = %{
      attestation_id: original,
      workspace_id: fixture.lease.workspace_id,
      task_id: fixture.context.task_id,
      principal_id: fixture.context.agent_id,
      material: issued.material,
      council_decision_digest: issued.council_decision_digest,
      predecessor_id: nil,
      successor_id: nil,
      retry_index: 0,
      origin: :council_issued,
      capacity_evidence: nil
    }

    valid_params = %{
      start_id: original,
      caller_task_id: fixture.context.task_id,
      caller_principal_id: fixture.context.agent_id,
      caller_workspace_id: fixture.lease.workspace_id,
      records: %{original => base_record},
      states: %{original => :claimed},
      proof: nil
    }

    assert {:ok, _input} = apply(core, :new, [valid_params])

    for bad_index <- [-1, 4, "0", nil] do
      bad = put_in(valid_params, [:records, original, :retry_index], bad_index)
      assert {:error, :invalid_capacity_retry_proof} = apply(core, :new, [bad])
    end

    missing_index = update_in(valid_params, [:records, original], &Map.delete(&1, :retry_index))
    assert {:error, :invalid_capacity_retry_proof} = apply(core, :new, [missing_index])

    child_id = "review_attestation_" <> String.duplicate("c", 32)

    parent = %{base_record | successor_id: child_id}

    child = %{
      base_record
      | attestation_id: child_id,
        predecessor_id: "review_attestation_" <> String.duplicate("d", 32),
        successor_id: nil,
        retry_index: 1,
        origin: :capacity_retry
    }

    mismatched = %{
      valid_params
      | records: %{original => parent, child_id => child},
        states: %{original => :claimed, child_id => :claimed}
    }

    assert {:ok, input} = apply(core, :new, [mismatched])
    assert {:error, :successor_lineage_mismatch} = apply(core, :walk, [input])

    child_ok_pred = %{child | predecessor_id: original, retry_index: 2}

    wrong_increment = %{
      valid_params
      | records: %{original => parent, child_id => child_ok_pred},
        states: %{original => :claimed, child_id => :claimed}
    }

    assert {:ok, input} = apply(core, :new, [wrong_increment])
    assert {:error, :successor_lineage_mismatch} = apply(core, :walk, [input])
  end

  test "security regression: owned retain plus reactivation preserves attestation lineage; reused retain and retained settlement clean records and workspace indexes",
       %{tmp_dir: tmp_dir} do
    repo = create_base_project(Path.join(tmp_dir, "retain-lifecycle-repo"), valid_module())
    server = :"attestation_retain_lifecycle_#{System.unique_integer([:positive])}"

    start_supervised!(
      {WorkspaceLeaseRegistry,
       name: server,
       linux_dependency_baseline_materializer: Arbor.Actions.TestLinuxBaselineMaterializer}
    )

    worktree_base = Path.join(tmp_dir, "retain-lifecycle-worktrees")
    principal_id = "agent-retain-lifecycle"

    {owned_id, owned_workspace_id, owned_task_id} =
      acquire_issue_on_server!(
        repo,
        worktree_base,
        server,
        principal_id,
        "task-retain-preserve",
        "test/retain-owned_test.exs",
        "test/attestation-retain-owned"
      )

    assert {:ok, _} =
             WorkspaceLeaseRegistry.release(owned_workspace_id, :retain,
               server: server,
               task_id: owned_task_id,
               principal_id: principal_id
             )

    state = :sys.get_state(server)
    assert attestation_indexed?(state, owned_workspace_id, owned_id)

    assert {:ok, _} =
             WorkspaceLeaseRegistry.reactivate_retained_by_lineage(
               owned_workspace_id,
               owned_task_id,
               principal_id,
               server: server
             )

    assert {:ok, %{resource: resource}} =
             WorkspaceLeaseRegistry.claim_review_attestation(owned_id,
               server: server,
               task_id: owned_task_id,
               principal_id: principal_id
             )

    assert {:ok, _} =
             WorkspaceLeaseRegistry.release_validation_resource(resource.resource_id,
               server: server,
               task_id: owned_task_id,
               principal_id: principal_id
             )

    reused_branch = "test/attestation-reused-retain"

    {:ok, reused_path} =
      HostWorkspaces.coding_worktree_path(worktree_base, reused_branch)

    File.mkdir_p!(worktree_base)
    git!(repo, ["worktree", "add", "-b", reused_branch, reused_path])

    reused_task_id = "task-retain-reused"

    {:ok, reused_lease} =
      WorkspaceLeaseRegistry.acquire(
        %{
          repo_path: repo,
          branch: reused_branch,
          task_id: reused_task_id,
          principal_id: principal_id,
          worktree_base_dir: worktree_base
        },
        server: server
      )

    {reused_id, reused_workspace_id} =
      issue_on_lease!(
        reused_lease,
        server,
        reused_task_id,
        principal_id,
        "test/retain-reused_test.exs",
        "Tiny.RetainReusedTest"
      )

    assert {:ok, _} =
             WorkspaceLeaseRegistry.release(reused_workspace_id, :retain,
               server: server,
               task_id: reused_task_id,
               principal_id: principal_id
             )

    reused_state = :sys.get_state(server)
    assert attestation_cleaned?(reused_state, reused_workspace_id, reused_id)
    refute Map.has_key?(reused_state.retained_by_id, reused_workspace_id)

    {settle_id, settle_workspace_id, settle_task_id} =
      acquire_issue_on_server!(
        repo,
        worktree_base,
        server,
        principal_id,
        "task-retain-settle",
        "test/retain-settle_test.exs",
        "test/attestation-retain-settle"
      )

    assert {:ok, _} =
             WorkspaceLeaseRegistry.release(settle_workspace_id, :retain,
               server: server,
               task_id: settle_task_id,
               principal_id: principal_id
             )

    settle_retained = :sys.get_state(server)
    assert attestation_indexed?(settle_retained, settle_workspace_id, settle_id)

    assert {:ok, _receipt} =
             WorkspaceLeaseRegistry.settle_task_workspaces(settle_task_id, principal_id,
               server: server
             )

    settled_state = :sys.get_state(server)
    assert attestation_cleaned?(settled_state, settle_workspace_id, settle_id)
    refute Map.has_key?(settled_state.retained_by_id, settle_workspace_id)
  end

  test "security regression: malformed capacity-evidence keys deny without crashing WorkspaceLeaseRegistry",
       %{tmp_dir: tmp_dir} do
    server = :"capacity_evidence_keys_#{System.unique_integer([:positive])}"

    pid =
      start_supervised!(
        {WorkspaceLeaseRegistry,
         name: server,
         linux_dependency_baseline_materializer: Arbor.Actions.TestLinuxBaselineMaterializer}
      )

    fixture = leased_project_on_server(tmp_dir, valid_module(), server)
    test_path = "test/malformed_capacity_key_test.exs"

    write_candidate_test(fixture, test_path, """
    defmodule Tiny.MalformedCapacityKeyTest do
      use ExUnit.Case
      test "ok", do: assert(true)
    end
    """)

    issued = issued_attestation_on_server(fixture, [test_path], server)
    claim_and_release_on_server!(issued.review_attestation_id, fixture, server)

    bad = Map.put(closed_capacity_evidence(), %{}, true)

    core_result =
      try do
        {:ok, Arbor.Actions.Coding.ReviewAttestationSuccessorCore.valid_capacity_evidence?(bad)}
      rescue
        _exception -> :raised
      end

    assert core_result == {:ok, false}

    result =
      try do
        WorkspaceLeaseRegistry.record_review_attestation_capacity(
          issued.review_attestation_id,
          bad,
          server_caller_opts(fixture, server)
        )
      catch
        :exit, _reason -> :exited
      end

    assert result == {:error, :capacity_retry_denied}
    assert Process.alive?(pid)
  end

  test "security regression: malformed predecessor and successor identifiers fail closed during core construction without minting",
       %{tmp_dir: tmp_dir} do
    core = Arbor.Actions.Coding.ReviewAttestationSuccessorCore
    assert Code.ensure_loaded?(core)

    fixture = leased_project(tmp_dir, valid_module())
    test_path = "test/malformed_optional_lineage_test.exs"

    write_candidate_test(fixture, test_path, """
    defmodule Tiny.MalformedOptionalLineageTest do
      use ExUnit.Case
      test "ok", do: assert(true)
    end
    """)

    issued = issued_attestation(fixture, [test_path])
    original = issued.review_attestation_id

    base_record = %{
      attestation_id: original,
      workspace_id: fixture.lease.workspace_id,
      task_id: fixture.context.task_id,
      principal_id: fixture.context.agent_id,
      material: issued.material,
      council_decision_digest: issued.council_decision_digest,
      predecessor_id: nil,
      successor_id: nil,
      retry_index: 0,
      origin: :council_issued,
      capacity_evidence: closed_capacity_evidence()
    }

    valid_params = %{
      start_id: original,
      caller_task_id: fixture.context.task_id,
      caller_principal_id: fixture.context.agent_id,
      caller_workspace_id: fixture.lease.workspace_id,
      records: %{original => base_record},
      states: %{original => :claimed},
      proof: nil
    }

    assert {:ok, input} = apply(core, :new, [valid_params])
    assert {:ok, {:mint_from, ^original}} = apply(core, :walk, [input])

    malformed_values = [
      :atom,
      1,
      [],
      {:tuple, :id},
      self(),
      %{},
      "",
      " ",
      <<0xFF>>,
      String.duplicate("a", 257)
    ]

    for value <- malformed_values, field <- [:predecessor_id, :successor_id] do
      bad = put_in(valid_params, [:records, original, field], value)
      assert {:error, :invalid_capacity_retry_proof} = apply(core, :new, [bad])
    end

    ambiguous_predecessor =
      update_in(valid_params, [:records, original], fn record ->
        Map.put(record, "predecessor_id", original)
      end)

    assert {:error, :invalid_capacity_retry_proof} = apply(core, :new, [ambiguous_predecessor])

    ambiguous_successor =
      update_in(valid_params, [:records, original], fn record ->
        Map.put(record, "successor_id", original)
      end)

    assert {:error, :invalid_capacity_retry_proof} = apply(core, :new, [ambiguous_successor])

    atom_successor = put_in(valid_params, [:records, original, :successor_id], :atom)
    assert {:error, :invalid_capacity_retry_proof} = apply(core, :new, [atom_successor])
  end

  test "security regression: a passing Validate.run does not record capacity or mint a successor",
       %{tmp_dir: tmp_dir} do
    passing = regression_fixture(tmp_dir)
    passing_params = attested_params(passing, ["test/security_regression_test.exs"])

    assert {:ok, passed} = Validate.run(passing_params, passing.context)
    assert passed.passed

    assert function_exported?(
             Arbor.Actions.Host.Validation,
             :admit_security_regression_operator_attestation,
             3
           )

    assert {:error, :attestation_already_claimed} =
             apply(
               Arbor.Actions.Host.Validation,
               :admit_security_regression_operator_attestation,
               [
                 passing_params.review_attestation_id,
                 nil,
                 admit_opts(passing)
               ]
             )
  end

  defp regression_fixture(tmp_dir) do
    fixture =
      leased_project(tmp_dir, "defmodule Tiny.Security do\n  def allow_guest?, do: true\nend\n")

    write_candidate_module(
      fixture,
      "defmodule Tiny.Security do\n  def allow_guest?, do: false\nend\n"
    )

    write_candidate_test(fixture, "test/security_regression_test.exs", """
    defmodule Tiny.SecurityRegressionTest do
      use ExUnit.Case
      test "guest remains denied", do: refute(Tiny.Security.allow_guest?())
    end
    """)

    fixture
  end

  defp with_security_regression_runner(runner, fun) do
    previous_runner = Application.get_env(:arbor_actions, :security_regression_mix_runner)
    Application.put_env(:arbor_actions, :security_regression_mix_runner, runner)

    try do
      fun.()
    after
      if is_nil(previous_runner) do
        Application.delete_env(:arbor_actions, :security_regression_mix_runner)
      else
        Application.put_env(:arbor_actions, :security_regression_mix_runner, previous_runner)
      end
    end
  end

  defp restore_env(key, nil), do: Application.delete_env(:arbor_actions, key)
  defp restore_env(key, value), do: Application.put_env(:arbor_actions, key, value)

  defp issued_attestation(fixture, test_paths) do
    {:ok, material} =
      Workspace.materialize_security_regression_material(
        fixture.lease.worktree_path,
        fixture.lease.workspace_id,
        fixture.lease.base_commit,
        test_paths
      )

    digest = :crypto.hash(:sha256, "council-approved") |> Base.encode16(case: :lower)

    {:ok, canonical} =
      Arbor.Actions.Coding.SecurityRegression.Attestation.new(material, digest)

    {:ok, %{review_attestation_id: id}} =
      WorkspaceLeaseRegistry.issue_review_attestation(
        fixture.lease.workspace_id,
        material,
        digest,
        fixture.context
      )

    %{
      review_attestation_id: id,
      material: canonical,
      council_decision_digest: digest
    }
  end

  defp capacity_proof(fixture, issued) do
    material = issued.material

    %{
      "kind" => "archived_security_regression_capacity",
      "task_id" => fixture.context.task_id,
      "principal_id" => fixture.context.agent_id,
      "workspace_id" => fixture.lease.workspace_id,
      "terminal_status" => "validation_capacity_exceeded",
      "canonical_status" => "validation_capacity_exceeded",
      "review_attestation_digest" => material.canonical_digest,
      "council_decision_digest" => issued.council_decision_digest,
      "attested_base_commit" => material.base_commit,
      "attested_candidate_commit" => material.candidate_commit,
      "attested_candidate_tree_oid" => material.candidate_tree_oid,
      "attested_diff_sha256" => material.diff_sha256,
      "selected_tests" =>
        material.selected_tests
        |> Enum.sort_by(& &1.path)
        |> Enum.map(fn test ->
          %{"path" => test.path, "blob_sha256" => test.blob_sha256}
        end),
      "validation_reason" => "validation_capacity_exceeded",
      "passed" => false,
      "termination" => %{
        "timed_out" => true,
        "killed" => false,
        "output_limit_exceeded" => false,
        "cancelled" => false
      }
    }
  end

  defp closed_capacity_evidence do
    %{
      "reason" => "validation_capacity_exceeded",
      "passed" => false,
      "termination" => %{
        "timed_out" => true,
        "killed" => false,
        "output_limit_exceeded" => false,
        "cancelled" => false
      }
    }
  end

  defp admit_opts(fixture) do
    [task_id: fixture.context.task_id, principal_id: fixture.context.agent_id]
  end

  defp assert_retained_inactive!(workspace_id, context) do
    assert {:error, :not_found} =
             WorkspaceLeaseRegistry.inspect_lease(workspace_id, context)

    state = :sys.get_state(WorkspaceLeaseRegistry)
    retained = Map.fetch!(state.retained_by_id, workspace_id)
    assert retained.lifecycle == :retained
    refute Map.has_key?(state.leases, workspace_id)
  end

  defp assert_original_claimed_without_successor!(original) do
    state = :sys.get_state(WorkspaceLeaseRegistry)
    assert Map.fetch!(state.attestation_states, original) == :claimed
    record = Map.fetch!(state.review_attestations, original)
    assert Map.get(record, :successor_id) in [nil, ""]
  end

  defp claim_and_release!(attestation_id, fixture) do
    assert {:ok, %{resource: resource}} =
             WorkspaceLeaseRegistry.claim_review_attestation(attestation_id, fixture.context)

    assert {:ok, _} =
             WorkspaceLeaseRegistry.release_validation_resource(
               resource.resource_id,
               fixture.context
             )
  end

  defp mint_until_exhausted!(original, proof, fixture) do
    ids =
      Enum.reduce(1..3, [], fn _i, acc ->
        parent = List.first(acc) || original

        if parent != original do
          claim_and_release!(parent, fixture)

          assert :ok =
                   apply(WorkspaceLeaseRegistry, :record_review_attestation_capacity, [
                     parent,
                     closed_capacity_evidence(),
                     fixture.context
                   ])
        end

        assert {:ok, %{review_attestation_id: successor}} =
                 apply(
                   Arbor.Actions.Host.Validation,
                   :admit_security_regression_operator_attestation,
                   [
                     original,
                     proof,
                     admit_opts(fixture)
                   ]
                 )

        [successor | acc]
      end)

    last = hd(ids)
    claim_and_release!(last, fixture)

    assert :ok =
             apply(WorkspaceLeaseRegistry, :record_review_attestation_capacity, [
               last,
               closed_capacity_evidence(),
               fixture.context
             ])

    assert {:error, :retry_budget_exhausted} =
             apply(
               Arbor.Actions.Host.Validation,
               :admit_security_regression_operator_attestation,
               [
                 original,
                 proof,
                 admit_opts(fixture)
               ]
             )
  end

  defp attested_params(fixture, test_paths) do
    {:ok, material} =
      Workspace.materialize_security_regression_material(
        fixture.lease.worktree_path,
        fixture.lease.workspace_id,
        fixture.lease.base_commit,
        test_paths
      )

    digest = :crypto.hash(:sha256, "council-approved") |> Base.encode16(case: :lower)

    {:ok, %{review_attestation_id: id}} =
      WorkspaceLeaseRegistry.issue_review_attestation(
        fixture.lease.workspace_id,
        material,
        digest,
        fixture.context
      )

    %{review_attestation_id: id}
  end

  defp completed_review_ledger(title) do
    %{
      "findings" => %{
        "completed-finding" => %{
          "id" => "completed-finding",
          "owner" => "correctness",
          "severity" => "minor",
          "state" => "new_regression",
          "title" => title,
          "required_action" => "Resolve the completed finding",
          "anchor" => %{
            "path" => "test/council_completed_ledger_test.exs",
            "side" => "new",
            "line" => 3
          },
          "evidence" => "The completed council pass introduced this finding."
        }
      }
    }
  end

  defp leased_project(tmp_dir, base_module, opts \\ []) do
    repo =
      create_base_project(
        Path.join(tmp_dir, "repo-#{System.unique_integer([:positive])}"),
        base_module,
        opts
      )

    case Keyword.get(opts, :setup_repo) do
      nil -> :ok
      setup when is_function(setup, 1) -> setup.(repo)
    end

    task_id = "task_security_regression_#{System.unique_integer([:positive])}"
    principal_id = "agent_security_regression_#{System.unique_integer([:positive])}"
    context = %{task_id: task_id, agent_id: principal_id}

    {:ok, lease} =
      Workspace.Acquire.run(
        %{
          repo_path: repo,
          branch_name: "test/security-#{System.unique_integer([:positive])}",
          worktree_base_dir: Path.join(tmp_dir, "worktrees")
        },
        context
      )

    on_exit(fn -> _ = WorkspaceLeaseRegistry.release(lease.workspace_id, :remove, context) end)
    %{repo: repo, lease: lease, context: context}
  end

  defp create_base_project(path, base_module, opts \\ []) do
    create_git_repo(path)
    File.mkdir_p!(Path.join(path, "lib"))
    File.mkdir_p!(Path.join(path, "test"))

    File.write!(Path.join(path, "mix.exs"), """
    defmodule Tiny.MixProject do
      use Mix.Project
      def project, do: [app: :tiny, version: "0.1.0", elixir: "~> 1.14"]
    end
    """)

    helper = Keyword.get(opts, :test_helper, "ExUnit.start()\n")
    File.write!(Path.join(path, "lib/security.ex"), base_module)
    File.write!(Path.join(path, "test/test_helper.exs"), helper)
    git!(path, ["add", "mix.exs", "lib/security.ex", "test/test_helper.exs"])
    git!(path, ["commit", "-m", "base"])
    path
  end

  defp write_candidate_module(fixture, source) do
    File.write!(Path.join(fixture.lease.worktree_path, "lib/security.ex"), source)
    git!(fixture.lease.worktree_path, ["add", "lib/security.ex"])
    git!(fixture.lease.worktree_path, ["commit", "-m", "candidate module"])
  end

  defp write_candidate_test(fixture, relative_path, source) do
    path = Path.join(fixture.lease.worktree_path, relative_path)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, source)
    git!(fixture.lease.worktree_path, ["add", relative_path])
    git!(fixture.lease.worktree_path, ["commit", "-m", "candidate test"])
  end

  defp valid_module, do: "defmodule Tiny.Security do\n  def allow_guest?, do: false\nend\n"

  # Wide ebin directory at candidate-runtime/build/lib/<app>/ebin depth with
  # long beam-like names. Calibrated so depth-scaled listing under the generic
  # OwnedTree default (2_000_000 words) fails while the validation-root policy
  # (8_000_000 words) succeeds. Keep the fixture bounded and fast.
  defp populate_compiled_artifact_ebin!(ebin_dir) do
    name_prefix = "Elixir.Arbor.Actions.Coding.CompiledArtifact.Module"
    name_suffix = ".LongBeamNameForValidationRootCleanupBudget.beam"
    # ~120-byte names × 300 entries exhausts depth-5 scaled default heap.
    file_count = 300

    for index <- 1..file_count do
      name =
        name_prefix <>
          String.pad_leading(Integer.to_string(index), 4, "0") <>
          name_suffix

      File.write!(Path.join(ebin_dir, name), "")
    end

    :ok
  end

  defp acquire_issue_on_server!(
         repo,
         worktree_base,
         server,
         principal_id,
         task_id,
         relative_path,
         branch
       ) do
    {:ok, lease} =
      WorkspaceLeaseRegistry.acquire(
        %{
          repo_path: repo,
          branch: branch,
          task_id: task_id,
          principal_id: principal_id,
          worktree_base_dir: worktree_base
        },
        server: server
      )

    module_name = "Tiny.Retain#{System.unique_integer([:positive])}Test"

    {id, workspace_id} =
      issue_on_lease!(lease, server, task_id, principal_id, relative_path, module_name)

    {id, workspace_id, task_id}
  end

  defp issue_on_lease!(lease, server, task_id, principal_id, relative_path, module_name) do
    path = Path.join(lease.worktree_path, relative_path)
    File.mkdir_p!(Path.dirname(path))

    File.write!(path, """
    defmodule #{module_name} do
      use ExUnit.Case
      test "ok", do: assert(true)
    end
    """)

    git!(lease.worktree_path, ["add", relative_path])
    git!(lease.worktree_path, ["commit", "-m", "attestation candidate"])

    {:ok, material} =
      Workspace.materialize_security_regression_material(
        lease.worktree_path,
        lease.workspace_id,
        lease.base_commit,
        [relative_path]
      )

    {:ok, %{review_attestation_id: id}} =
      WorkspaceLeaseRegistry.issue_review_attestation(
        lease.workspace_id,
        material,
        String.duplicate("a", 64),
        server: server,
        task_id: task_id,
        principal_id: principal_id
      )

    {id, lease.workspace_id}
  end

  defp attestation_indexed?(state, workspace_id, id) do
    Map.has_key?(state.review_attestations, id) and
      Map.has_key?(state.attestation_states, id) and
      MapSet.member?(
        Map.get(state.attestation_by_workspace, workspace_id, MapSet.new()),
        id
      )
  end

  defp attestation_cleaned?(state, workspace_id, id) do
    not Map.has_key?(state.review_attestations, id) and
      not Map.has_key?(state.attestation_states, id) and
      not Map.has_key?(state.attestation_by_workspace, workspace_id)
  end

  defp leased_project_on_server(tmp_dir, base_module, server) do
    repo =
      create_base_project(
        Path.join(tmp_dir, "repo-#{System.unique_integer([:positive])}"),
        base_module
      )

    task_id = "task_security_regression_#{System.unique_integer([:positive])}"
    principal_id = "agent_security_regression_#{System.unique_integer([:positive])}"
    context = %{task_id: task_id, agent_id: principal_id, server: server}

    {:ok, lease} =
      WorkspaceLeaseRegistry.acquire(
        %{
          repo_path: repo,
          branch: "test/security-#{System.unique_integer([:positive])}",
          task_id: task_id,
          principal_id: principal_id,
          worktree_base_dir: Path.join(tmp_dir, "worktrees-#{System.unique_integer([:positive])}")
        },
        server: server
      )

    on_exit(fn ->
      _ =
        WorkspaceLeaseRegistry.release(lease.workspace_id, :remove,
          server: server,
          task_id: task_id,
          principal_id: principal_id
        )
    end)

    %{repo: repo, lease: lease, context: context}
  end

  defp issued_attestation_on_server(fixture, test_paths, server) do
    {:ok, material} =
      Workspace.materialize_security_regression_material(
        fixture.lease.worktree_path,
        fixture.lease.workspace_id,
        fixture.lease.base_commit,
        test_paths
      )

    digest = :crypto.hash(:sha256, "council-approved") |> Base.encode16(case: :lower)

    {:ok, canonical} =
      Arbor.Actions.Coding.SecurityRegression.Attestation.new(material, digest)

    {:ok, %{review_attestation_id: id}} =
      WorkspaceLeaseRegistry.issue_review_attestation(
        fixture.lease.workspace_id,
        material,
        digest,
        server_caller_opts(fixture, server)
      )

    %{
      review_attestation_id: id,
      material: canonical,
      council_decision_digest: digest
    }
  end

  defp claim_and_release_on_server!(attestation_id, fixture, server) do
    assert {:ok, %{resource: resource}} =
             WorkspaceLeaseRegistry.claim_review_attestation(
               attestation_id,
               server_caller_opts(fixture, server)
             )

    assert {:ok, _} =
             WorkspaceLeaseRegistry.release_validation_resource(
               resource.resource_id,
               server_caller_opts(fixture, server)
             )
  end

  defp server_caller_opts(fixture, server) do
    [
      server: server,
      task_id: fixture.context.task_id,
      principal_id: fixture.context.agent_id
    ]
  end

  defp git!(path, args) do
    {output, 0} = System.cmd("git", ["-C", path | args], stderr_to_stdout: true)
    String.trim(output)
  end

  defp validation_roots do
    System.tmp_dir!()
    |> File.ls!()
    |> Enum.filter(
      &(String.starts_with?(&1, "arbor-validation-") or
          String.starts_with?(&1, "arbor-security-regression-"))
    )
    |> Enum.sort()
  end

  defp baseline_roots do
    System.tmp_dir!()
    |> File.ls!()
    |> Enum.filter(&String.starts_with?(&1, "arbor-test-linux-baseline-"))
    |> Enum.sort()
  end

  defp path_inside?(path, root) do
    relative = Path.relative_to(path, root)

    relative != ".." and not String.starts_with?(relative, "../") and
      Path.type(relative) == :relative
  end

  defp private_dir?(path) do
    case File.stat(path) do
      {:ok, %File.Stat{type: :directory, mode: mode}} ->
        Bitwise.band(mode, 0o777) == 0o700

      _ ->
        false
    end
  end

  defp dependency_lease_root(resource) do
    owner_state = :sys.get_state(resource.resource_owner_pid)
    owner_state.dependency_lease.root_path
  end

  defp assert_eventually(fun, attempts \\ 100)
  defp assert_eventually(fun, 0), do: assert(fun.())

  defp assert_eventually(fun, attempts) do
    if fun.(),
      do: :ok,
      else:
        (
          Process.sleep(25)
          assert_eventually(fun, attempts - 1)
        )
  end
end
