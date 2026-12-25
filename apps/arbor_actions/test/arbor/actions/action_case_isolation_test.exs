defmodule Arbor.Actions.ActionCaseIsolationTest do
  use ExUnit.Case, async: false

  test "temporary directories are distinct across BEAM processes" do
    helper = Path.expand("../../support/action_case.ex", __DIR__)

    script = """
    ExUnit.start(autorun: false)
    Code.require_file(System.fetch_env!("ACTION_CASE_HELPER"))

    defmodule ActionCaseIsolationProbe do
      use Arbor.Actions.ActionCase, async: false

      test "records its temporary directory", %{tmp_dir: tmp_dir} do
        File.write!(System.fetch_env!("ACTION_CASE_RESULT"), Enum.join([System.pid(), tmp_dir], <<10>>))
      end
    end

    %{failures: failures} = ExUnit.run()
    System.halt(failures)
    """

    results_dir =
      Path.join(
        System.tmp_dir!(),
        "action_case_isolation_#{System.pid()}_#{System.unique_integer([:positive])}"
      )

    File.mkdir!(results_dir)
    on_exit(fn -> File.rm_rf!(results_dir) end)

    paths =
      for index <- 1..2 do
        result = Path.join(results_dir, "result-#{index}")

        {output, status} =
          System.cmd("elixir", ["--erl", "+S 1", "-e", script],
            env: [{"ACTION_CASE_HELPER", helper}, {"ACTION_CASE_RESULT", result}],
            stderr_to_stdout: true
          )

        assert status == 0, output
        [pid, path] = result |> File.read!() |> String.split("\n", trim: true)
        assert String.starts_with?(Path.basename(path), "arbor_actions_test_#{pid}_")
        path
      end

    assert length(Enum.uniq(paths)) == 2
  end

  test "an occupied candidate is preserved while a fresh directory is chosen" do
    root = System.tmp_dir!()
    pid = System.pid()

    parent =
      for _ <- 1..16 do
        Path.join(root, "action_case_stale_#{pid}_#{System.unique_integer([:positive])}")
      end
      |> Arbor.Actions.ActionCase.create_tmp_dir!()

    on_exit(fn -> File.rm_rf!(parent) end)

    occupied = Path.join(parent, "occupied")
    fresh = Path.join(parent, "fresh")
    sentinel = Path.join(occupied, "sentinel")
    File.mkdir!(occupied)
    File.write!(sentinel, "preserve")

    assert Arbor.Actions.ActionCase.create_tmp_dir!([occupied, fresh]) == fresh
    assert File.read!(sentinel) == "preserve"
    assert File.dir?(fresh)
  end
end
