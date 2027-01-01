defmodule Arbor.Pipelines.UpstreamDepsCheckTest do
  @moduledoc """
  Smoke checks for the upstream-deps-check reference pipeline + script.

  The full end-to-end (orchestrator runs the pipeline → script writes
  report) is verified manually during development — see the script's
  module docstring for the one-liner. These tests just guard the
  artifacts ship correctly:

  - Pipeline DOT file exists and references the right script
  - Script exists, is executable, and runs cleanly when no config
    file is present (writes the "no config" placeholder report)
  """

  use ExUnit.Case, async: false

  @moduletag :integration

  @pipeline_path "priv/pipelines/upstream_deps_check.dot"
  @script_path "priv/scripts/upstream_deps_check.sh"

  setup do
    app_dir = Path.expand("../../..", __DIR__)

    %{
      pipeline_abs: Path.join(app_dir, @pipeline_path),
      script_abs: Path.join(app_dir, @script_path)
    }
  end

  describe "pipeline artifact" do
    test "DOT file exists", %{pipeline_abs: pipeline_abs} do
      assert File.exists?(pipeline_abs),
             "Expected the upstream-deps-check pipeline at #{pipeline_abs}"
    end

    test "DOT file references the bundled script", %{pipeline_abs: pipeline_abs} do
      source = File.read!(pipeline_abs)

      assert source =~ "apps/arbor_scheduler/priv/scripts/upstream_deps_check.sh",
             "Pipeline should invoke the bundled script (relative-to-repo path)"
    end

    test "DOT file has the expected top-level graph structure", %{pipeline_abs: pipeline_abs} do
      source = File.read!(pipeline_abs)

      assert source =~ "digraph UpstreamDepsCheck"
      assert source =~ ~r/start\s*\[shape=Mdiamond\]/
      assert source =~ ~r/done\s*\[shape=Msquare\]/
      assert source =~ ~r/run_check\s*\[/
    end
  end

  describe "script artifact" do
    test "script exists", %{script_abs: script_abs} do
      assert File.exists?(script_abs), "Expected script at #{script_abs}"
    end

    test "script is executable", %{script_abs: script_abs} do
      stat = File.stat!(script_abs)
      mode = stat.mode |> Bitwise.band(0o111)
      assert mode != 0, "Script should be executable (chmod +x)"
    end

    @tag :upstream_fixture_target
    test "script produces a 'no config' report when no config file exists",
         %{script_abs: script_abs} do
      # Move any existing config aside so the test exercises the
      # missing-file branch deterministically. Restore on exit.
      config_path = Path.expand("~/.arbor/upstream_deps.conf")
      backup_path = config_path <> ".test_backup_#{System.unique_integer([:positive])}"

      had_config = File.exists?(config_path)
      if had_config, do: File.rename!(config_path, backup_path)

      on_exit(fn ->
        if had_config and File.exists?(backup_path) do
          File.rename!(backup_path, config_path)
        end
      end)

      report_path = Path.expand("~/.arbor/reports/upstream-deps/#{Date.utc_today()}.md")
      # Don't assume we control whether the report exists — just snapshot
      # mtime if it does, so we can verify the script touched it.
      before_mtime =
        case File.stat(report_path) do
          {:ok, stat} -> stat.mtime
          _ -> nil
        end

      {output, exit_code} = System.cmd("bash", [script_abs], stderr_to_stdout: true)

      assert exit_code == 0, "Script should exit 0; got #{exit_code}, output:\n#{output}"

      assert String.trim(output) == report_path,
             "Script should print the report path to stdout; got: #{inspect(output)}"

      assert File.exists?(report_path)

      # mtime advanced (or the file is new — both prove the script wrote)
      new_mtime = File.stat!(report_path).mtime
      assert before_mtime == nil or new_mtime >= before_mtime

      contents = File.read!(report_path)
      assert contents =~ "Upstream deps check"
      assert contents =~ "No config file"
      assert contents =~ "Comments and blank lines are ignored"
    end
  end

  describe "fixture isolation" do
    @tag :upstream_fixture_regression
    test "security regression: no-config fixture preserves operator files" do
      root = private_root!()
      operator_home = Path.join(root, "operator-home")
      child_tmp = Path.join(root, "child-tmp")
      config_dir = Path.join(operator_home, ".arbor")
      report_dir = Path.join(config_dir, "reports/upstream-deps")
      config_path = Path.join(config_dir, "upstream_deps.conf")
      report_name = "#{Date.utc_today()}.md"
      report_path = Path.join(report_dir, report_name)
      File.mkdir_p!(report_dir)
      File.mkdir!(child_tmp)
      File.write!(config_path, "operator config sentinel\n")
      File.write!(report_path, "operator report sentinel\n")

      runner = ~S"""
      ExUnit.start(autorun: false, exclude: [:test], include: [:upstream_fixture_target],
        max_cases: 1, seed: 0)
      Code.require_file(hd(System.argv()))
      stats = ExUnit.run()
      selected = stats.total - stats.excluded
      IO.puts("UPSTREAM_FIXTURE_CASES=#{selected}")
      System.halt(if selected == 1 and stats.skipped == 0 and stats.failures == 0, do: 0, else: 1)
      """

      elixir = System.find_executable("elixir")
      assert is_binary(elixir), "the pinned Elixir executable must be available"

      {output, exit_code} =
        System.cmd(elixir, ["-e", runner, "--", __ENV__.file],
          env: [{"HOME", operator_home}, {"TMPDIR", child_tmp}],
          stderr_to_stdout: true
        )

      assert exit_code == 0, output
      assert output =~ "UPSTREAM_FIXTURE_CASES=1"
      assert File.read!(config_path) == "operator config sentinel\n"
      assert File.read!(report_path) == "operator report sentinel\n"
      assert Enum.sort(File.ls!(config_dir)) == ["reports", "upstream_deps.conf"]
      assert File.ls!(report_dir) == [report_name]
    end
  end

  defp private_root! do
    root =
      Path.join(
        System.tmp_dir!(),
        "arbor-upstream-fixture-#{System.pid()}-#{System.unique_integer([:positive, :monotonic])}"
      )

    File.mkdir!(root)
    on_exit(fn -> File.rm_rf!(root) end)
    root
  end
end
