defmodule Arbor.Dashboard.ChatStateInitTest do
  use ExUnit.Case, async: true

  @moduletag :fast

  test "concurrent init callers avoid duplicate named-table errors" do
    ebin = Arbor.Dashboard.ChatState |> :code.which() |> List.to_string() |> Path.dirname()

    script = """
    failures =
      1..8_000
      |> Task.async_stream(
        fn _ ->
          try do
            Arbor.Dashboard.ChatState.init()
          rescue
            ArgumentError -> :duplicate_name
          end
        end,
        max_concurrency: 64,
        ordered: false,
        timeout: 10_000
      )
      |> Enum.count(&(&1 != {:ok, :ok}))

    IO.puts("failures=" <> Integer.to_string(failures))
    """

    {output, exit_status} =
      System.cmd(System.find_executable("elixir"), ["-pa", ebin, "-e", script],
        stderr_to_stdout: true
      )

    assert exit_status == 0, output
    assert output =~ "failures=0", output
  end
end
