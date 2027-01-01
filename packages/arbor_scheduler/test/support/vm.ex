defmodule Arbor.Scheduler.Test.VM do
  @moduledoc false

  use Boundary, top_level?: true, deps: [ExUnit.Assertions], exports: []

  import ExUnit.Assertions

  @config Path.expand("../../config/config.exs", __DIR__)

  def run!(source) do
    # These are isolated, short-lived OTP application tests. The child has its
    # own hard stop as well as the outer ExUnit timeout, so a failed startup
    # cannot leave an orphaned VM running after the test process exits.
    script = """
    spawn(fn -> receive do after 30_000 -> System.halt(124) end end)
    import ExUnit.Assertions
    Application.put_all_env(Config.Reader.read!(#{inspect(@config)}, env: :test, target: :host))
    :ok = Application.load(:arbor_scheduler)
    #{source}
    IO.puts("scheduler-core-child-ok")
    """

    allowed = ~w(PATH HOME USER LOGNAME LANG LC_ALL TZ)
    removed = for {key, _} <- System.get_env(), key not in allowed, do: {key, nil}
    paths = Enum.flat_map(:code.get_path(), &["-pa", List.to_string(&1)])

    {output, status} =
      System.cmd(System.find_executable("elixir"), paths ++ ["-e", script],
        env: removed ++ [{"ERL_FLAGS", "+S 2:2"}],
        stderr_to_stdout: true
      )

    assert status == 0, output
    assert output =~ "scheduler-core-child-ok", output
  end
end
