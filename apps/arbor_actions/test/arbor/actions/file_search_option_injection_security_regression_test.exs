defmodule Arbor.Actions.FileSearchOptionInjectionSecurityRegressionTest do
  @moduledoc """
  Security regression: a search pattern could run commands.

  `file_search` handed a literal pattern to ripgrep as a bare argument, so a
  pattern like `--pre=/bin/sh` was an option. ripgrep then ran every searched
  file as a shell script. A grant to read the files was enough, with no shell
  capability and no shell approval.
  """
  use ExUnit.Case, async: false

  alias Arbor.Actions.File.Search
  alias Arbor.Security

  @moduletag :fast
  @moduletag :security

  @pattern "--pre=/bin/sh"

  setup do
    unique = System.unique_integer([:positive])
    dir = Path.join(Path.expand(System.tmp_dir!()), "file_search_options_#{unique}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)

    # Without a pattern ripgrep takes the first file name for it, so the script
    # is the second file.
    File.write!(Path.join(dir, "a.txt"), "first\n")
    File.write!(Path.join(dir, "b.txt"), "echo ran > '#{dir}/ran'\n")

    %{agent: "agent_file_search_options_#{unique}", dir: dir}
  end

  unless System.find_executable("rg"), do: @tag(skip: "ripgrep is not installed")

  test "security regression: a pattern cannot make the search run a command", ctx do
    {:ok, capability} =
      Security.grant_fixture(principal: ctx.agent, resource: "arbor://fs/read#{ctx.dir}/**")

    on_exit(fn -> Security.revoke_fixture(capability.id) end)

    result =
      Arbor.Actions.authorize_and_execute(
        ctx.agent,
        Search,
        %{pattern: @pattern, path: ctx.dir},
        %{}
      )

    refute File.exists?(Path.join(ctx.dir, "ran"))
    assert {:ok, %{matches: [], count: 0}} = result
  end

  test "a pattern that looks like an option is searched for", ctx do
    File.write!(Path.join(ctx.dir, "c.txt"), "before\nrg #{@pattern} x\n")

    for strategy <- [:ripgrep, :grep, :beam], regex <- [false, true] do
      Process.put(:__arbor_file_search_force_strategy__, strategy)

      assert {:ok, %{matches: [%{line: 2}], count: 1}} =
               Search.run(%{pattern: @pattern, path: ctx.dir, regex: regex}, %{})
    end
  end
end
