defmodule Arbor.Actions.FileSearchScopeSecurityRegressionTest do
  @moduledoc """
  Security regression: `file_search` returned lines from files that the agent
  may not read.

  Only the searched directory was authorized. A link in it could lead out of the
  granted directory, and a file that the grant excludes was searched like any
  other. `file_read` refuses both.
  """
  use ExUnit.Case, async: false

  alias Arbor.Actions.File.Read
  alias Arbor.Actions.File.Search
  alias Arbor.Security

  @moduletag :fast
  @moduletag :security

  setup do
    unique = System.unique_integer([:positive])
    root = Path.join(Path.expand(System.tmp_dir!()), "file_search_scope_#{unique}")
    granted = Path.join(root, "granted")
    outside = Path.join(root, "outside")
    Enum.each([granted, outside], &File.mkdir_p!/1)
    on_exit(fn -> File.rm_rf!(root) end)

    agent = "agent_file_search_scope_#{unique}"

    {:ok, capability} =
      Security.grant_fixture(
        principal: agent,
        resource: "arbor://fs/read#{granted}/**",
        constraints: %{exclude: ["*.key"]}
      )

    on_exit(fn -> Security.revoke_fixture(capability.id) end)

    # Names sort the refused files first, so that they would use up a limit.
    File.write!(Path.join(outside, "secret.txt"), "needle outside\n")
    File.ln_s!(outside, Path.join(granted, "a_directory"))
    File.ln_s!(Path.join(outside, "secret.txt"), Path.join(granted, "b_file.txt"))
    File.write!(Path.join(granted, "c.key"), "needle excluded\n")
    File.write!(Path.join(granted, "notes.txt"), "needle allowed\n")

    %{agent: agent, granted: granted}
  end

  for strategy <- [:ripgrep, :grep, :beam] do
    test "security regression: #{strategy} shows only files the agent may read", ctx do
      Process.put(:__arbor_file_search_force_strategy__, unquote(strategy))
      allowed = Path.join(ctx.granted, "notes.txt")

      # The limit of one shows that refused matches do not use it up. If they
      # did, the answer would tell whether a refused file matches.
      for limit <- [50, 1] do
        assert {:ok, %{matches: [%{file: ^allowed}], count: 1}} =
                 Search.run(
                   %{pattern: "needle", path: ctx.granted, max_results: limit},
                   %{agent_id: ctx.agent}
                 )
      end
    end
  end

  test "security regression: a search through the public API agrees with file_read", ctx do
    for {name, readable?} <- [
          {"a_directory/secret.txt", false},
          {"b_file.txt", false},
          {"c.key", false},
          {"notes.txt", true}
        ] do
      path = Path.join(ctx.granted, name)

      assert match?({:ok, _}, run(ctx, Read, %{path: path})) == readable?, name

      assert match?({:ok, %{count: 1}}, run(ctx, Search, %{pattern: "needle", path: path})) ==
               readable?,
             name
    end

    assert {:ok, %{count: 1}} = run(ctx, Search, %{pattern: "needle", path: ctx.granted})
  end

  # No grant reaches these files, see `Arbor.Common.HomeCredentialPaths`.
  test "security regression: a search does not show a credential file behind a link", ctx do
    home = System.get_env("HOME")
    reflexes = Application.fetch_env(:arbor_capabilities, :reflex_checking_enabled)

    on_exit(fn ->
      if home, do: System.put_env("HOME", home), else: System.delete_env("HOME")

      case reflexes do
        {:ok, value} -> Application.put_env(:arbor_capabilities, :reflex_checking_enabled, value)
        :error -> Application.delete_env(:arbor_capabilities, :reflex_checking_enabled)
      end
    end)

    System.put_env("HOME", ctx.granted)
    Application.put_env(:arbor_capabilities, :reflex_checking_enabled, true)

    credentials = Path.join(ctx.granted, ".aws/credentials")
    File.mkdir_p!(Path.dirname(credentials))
    File.write!(credentials, "needle key\n")
    File.ln_s!(credentials, Path.join(ctx.granted, "a_link.txt"))

    assert {:ok, %{matches: [%{file: file}]}} =
             Search.run(%{pattern: "needle", path: ctx.granted}, %{agent_id: ctx.agent})

    assert file == Path.join(ctx.granted, "notes.txt")
  end

  test "a grant for one use pays for one search, whatever it finds", ctx do
    once = "agent_file_search_once_#{System.unique_integer([:positive])}"
    File.write!(Path.join(ctx.granted, "more.txt"), "needle too\n")

    {:ok, _capability} =
      Security.grant_fixture(
        principal: once,
        resource: "arbor://fs/read#{ctx.granted}/**",
        max_uses: 1
      )

    search = fn ->
      Search.run(%{pattern: "needle", path: ctx.granted, glob: "*.txt"}, %{agent_id: once})
    end

    assert {:ok, %{count: 2}} = search.()
    assert {:error, _reason} = search.()
  end

  test "a grant for just the searched directory finds the files in it", ctx do
    plain = "agent_file_search_plain_#{System.unique_integer([:positive])}"

    {:ok, capability} =
      Security.grant_fixture(principal: plain, resource: "arbor://fs/read#{ctx.granted}")

    on_exit(fn -> Security.revoke_fixture(capability.id) end)

    assert {:ok, %{matches: matches}} =
             Search.run(%{pattern: "needle", path: ctx.granted}, %{agent_id: plain})

    assert matches |> Enum.map(&Path.basename(&1.file)) |> Enum.sort() == ["c.key", "notes.txt"]
  end

  test "a call without an agent still searches everything", ctx do
    assert {:ok, %{count: 4}} = Search.run(%{pattern: "needle", path: ctx.granted}, %{})
  end

  defp run(ctx, action, params),
    do: Arbor.Actions.authorize_and_execute(ctx.agent, action, params, %{})
end
