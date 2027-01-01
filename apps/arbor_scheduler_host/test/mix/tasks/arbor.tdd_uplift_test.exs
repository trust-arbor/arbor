defmodule Mix.Tasks.Arbor.TddUpliftTest do
  use ExUnit.Case, async: true

  @moduletag :fast
  @host Path.expand("../../..", __DIR__)

  test "retired task refuses locally before server discovery or RPC" do
    task =
      :arbor_scheduler_host
      |> Application.app_dir("ebin/Elixir.Mix.Tasks.Arbor.TddUplift.beam")
      |> Path.rootname()

    run_child!("""
    defmodule Mix.Tasks.Arbor.Helpers do
      def require_server!, do: raise("server discovery must not run")
      def rpc(_, _, _, _), do: raise("RPC must not run")
    end
    assert {:module, Mix.Tasks.Arbor.TddUplift} =
      :code.load_abs(String.to_charlist(#{inspect(task)}))
    assert_raise Mix.Error, ~r/legacy TDD-uplift runner is retired/, fn ->
      Mix.Tasks.Arbor.TddUplift.run([])
    end
    """)
  end

  test "retained script entrypoint returns a closed error without starting applications" do
    run_child!("""
    before = Application.started_applications()
    assert {{:error, :legacy_tdd_uplift_runner_retired}, _} =
      Code.eval_file(#{inspect(Path.join(@host, "priv/pipelines/run_tdd_uplift.exs"))})
    assert RunTddUplift.run() == {:error, :legacy_tdd_uplift_runner_retired}
    assert Application.started_applications() == before
    """)
  end

  defp run_child!(source) do
    script = """
    spawn(fn -> receive do after 15_000 -> System.halt(124) end end)
    import ExUnit.Assertions
    Mix.start()
    #{source}
    IO.puts("retired-runner-closed")
    """

    # Only standard toolchain paths are available. Load the exact compiled task
    # without adding any product ebin directory; its compile-time Boundary
    # dependency is unnecessary here, and the Helpers tripwire cannot reach a
    # real server even when this test is run against the old task.
    allowed = ~w(PATH HOME USER LOGNAME LANG LC_ALL TZ)
    removed = for {key, _} <- System.get_env(), key not in allowed, do: {key, nil}

    {output, status} =
      System.cmd(System.find_executable("elixir"), ["-e", script],
        env: removed ++ [{"ERL_FLAGS", "+S 2:2"}],
        stderr_to_stdout: true
      )

    assert status == 0, output
    assert output =~ "retired-runner-closed", output
  end
end
