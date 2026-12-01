defmodule Arbor.Commands.Test.StandaloneDevBuild do
  @moduledoc false

  import ExUnit.Assertions, only: [flunk: 1]

  def prepare!(root) do
    # Keep the isolated dev build: the test configuration disables Shell
    # children, while the normal dev build can retain a different DB adapter.
    env = [
      {"MIX_ENV", "dev"},
      {"ARBOR_DB", "sqlite"},
      {"MIX_DEPS_PATH", System.get_env("MIX_DEPS_PATH") || Path.join(root, "deps")},
      {"MIX_BUILD_PATH", Mix.Project.build_path() <> "-standalone-dev"}
    ]

    # The packaging tasks require `compile`. Prepare that cold build before
    # the standalone checks so their 300-second clocks measure task runtime.
    {output, status} =
      System.cmd(Path.join(root, "bin/mix"), ["compile"],
        cd: root,
        env: env,
        stderr_to_stdout: true
      )

    case status do
      0 -> env
      _ -> flunk("standalone dev build failed (exit #{status}):\n#{output}")
    end
  end
end
