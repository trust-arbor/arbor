defmodule Arbor.Security.McpServerPackageAdmissionSecurityRegressionTest do
  @moduledoc """
  Security regression (found 2026-12-22): an MCP server approval covers the
  command as written. `npx @scope/server` was therefore an exact approval, and
  yet each start ran whatever the registry served, with the agent's environment.

  `McpServerApproval.admit/1` is the check that was missing.
  `Arbor.Agent.Manager.set_mcp_config/3` applies it before it grants anything.
  """
  use ExUnit.Case, async: true

  alias Arbor.Security.McpServerApproval

  @moduletag :fast

  @npm_runners [
    ["npx", "-y"],
    ["/usr/local/bin/npx"],
    ["C:\\nodejs\\NPX.cmd"],
    ["cmd", "/c", "npx"],
    ["npm", "exec", "--"],
    ["npm", "--yes", "x"],
    ["pnpm", "dlx"],
    ["pnpx"],
    ["yarn", "dlx", "-q"],
    ["bunx", "--bun"],
    ["bun", "x"]
  ]
  @pypi_runners [
    ["uvx", "--python", "3.12"],
    ["uv", "tool", "run"],
    ["uv", "-q", "tool", "run"],
    ["pipx", "run"]
  ]

  defp admit(command), do: McpServerApproval.admit(%{transport: :stdio, command: command})

  defp assert_admitted(command),
    do: assert(admit(command) == :ok, "expected #{inspect(command)} to be admitted")

  defp assert_refused(command, kind \\ :unpinned_mcp_package) do
    result = admit(command)

    assert match?({:error, {^kind, message}} when is_binary(message), result),
           "expected #{inspect(command)} to be refused as #{kind}, got: #{inspect(result)}"

    {:error, {_kind, message}} = result
    message
  end

  test "security regression: an npm runner needs the exact version of its package" do
    for runner <- @npm_runners do
      assert_refused(runner ++ ["@scope/server", "/data"])
      assert_admitted(runner ++ ["@scope/server@1.2.3", "/data"])
    end

    for spec <- [
          "server",
          "server@latest",
          "server@^1.2.3",
          "server@~1.2.3",
          "server@>=1.2.3",
          "server@1",
          "server@1.2",
          "server@1.2.x",
          "server@1.2.3 || 2.0.0",
          "server@1.2.3\n",
          "server@1.2.3-a..b",
          # npm takes a number above 2^53 or more than 256 characters for a tag.
          "server@1.2.99999999999999999999",
          "server@1.2.3-" <> String.duplicate("a", 300),
          "server@npm:other@1.2.3",
          "someone/server@1.2.3",
          "github:someone/server#v1.2.3",
          "git+https://example.com/server.git#v1.2.3",
          "https://example.com/server@1.2.3",
          "./server@example.com:1.2.3",
          ""
        ] do
      assert_refused(["npx", "-y", spec])
    end

    assert_admitted(["npx", "-y", "server@1.2.3-beta.1+build.5"])
  end

  test "security regression: a PyPI runner needs the exact version of its package" do
    for runner <- @pypi_runners do
      assert_refused(runner ++ ["server", "--port", "1"])
      assert_admitted(runner ++ ["server==1.2.3", "--port", "1"])
      assert_admitted(runner ++ ["server@1.2.3", "--port", "1"])
    end

    for spec <- [
          "server@latest",
          "server[cli]",
          "server>=1.2.3",
          "server~=1.2.3",
          "server==1.2",
          "server==1.2.*",
          "server==1.2.3,<2",
          "server==1.2.3\n",
          "server @ https://example.com/server-1.2.3.tar.gz",
          "git+https://example.com/server@1.2.3"
        ] do
      assert_refused(["uvx", spec])
    end

    assert_admitted(["uvx", "my_server.x[cli,http]==2025.4.8.post1"])
  end

  test "security regression: every package that the command names is checked" do
    for {package, other} <- [{"server@1.2.3", "other"}, {"server@1.2.3", "other@latest"}] do
      assert_refused(["npx", "-p", package, "-p", other, "server"])
      assert_refused(["npx", "--package=#{package}", "--package=#{other}", "server"])
      assert_refused(["pnpm", "--package=#{other}", "dlx", package])
      # npm reads its own options after the package as well.
      assert_refused(["npm", "exec", package, "--package=#{other}"])
      # bunx reads them after `--`.
      assert_refused(["bunx", "-p", package, "--", "--package=#{other}", "server"])
      assert_refused(["uvx", "--with", other, package])
      assert_refused(["uvx", "--from", package, "--with=#{other}", "server"])
      assert_refused(["uvx", "--with", "#{package},#{other}", package])
      assert_refused(["uvx", "--with", "./local,#{other}", package])
      assert_refused(["pipx", "run", "--spec", other, "server"])

      for option <- [["--with", other], ["--with=#{other}"], ["-w", other], ["-Uw", other]] do
        assert_refused(["uv", "--directory", "/srv", "run", "--frozen"] ++ option ++ ["server"])
        assert_refused(["uv", "run"] ++ option)
      end
    end

    assert_admitted(["npx", "-p", "server@1.2.3", "-p", "other@4.5.6", "server", "-p", "80"])
    assert_admitted(["pnpm", "--package=server@1.2.3", "dlx", "server"])
    assert_admitted(["uvx", "--from", "server==1.2.3", "--with", "other==4.5.6", "server"])
    assert_admitted(["uv", "run", "--with", "mcp[cli]==1.2.3", "mcp", "run", "server.py"])
    assert_admitted(["uv", "--directory", "/srv", "run", "server", "-w", "4"])
  end

  test "security regression: a runner is refused when its package cannot be determined" do
    for command <- [
          "npx",
          "npx -y server",
          ["cmd", "/c", "npx -y server"],
          ["npx", "-y"],
          ["npx", "-c", "server"],
          # An unknown option may take the next word, so the package may be `other`.
          ["npx", "--unknown", "server@1.2.3", "other"],
          ["npm", "--yes", "false", "exec", "other"],
          ["npm", "exec", "-p", "other", "server@1.2.3"],
          ["bunx", "./server"],
          ["pnpm", "--dir", "/srv", "dlx", "server@1.2.3"],
          ["uvx", "--with-requirements", "requirements.txt", "server@1.2.3"],
          ["pipx", "run", "--pip-args=--pre", "server==1.2.3"]
        ] do
      assert_refused(command)
    end

    for command <- [["npx", 1], [nil], %{}, 1] do
      assert admit(command) == {:error, :invalid_mcp_server}
    end

    assert McpServerApproval.admit(["npx", "server@1.2.3"]) == {:error, :invalid_mcp_server}
  end

  test "security regression: archived servers are refused at any version" do
    for version <- ["", "@latest", "@2025.4.8"] do
      message =
        assert_refused(
          ["npx", "-y", "@modelcontextprotocol/server-github" <> version],
          :archived_mcp_package
        )

      assert message =~ "ghcr.io/github/github-mcp-server"
    end

    assert_refused(
      ["npx", "-p", "@modelcontextprotocol/server-postgres@0.6.2", "mcp-server-postgres"],
      :archived_mcp_package
    )

    assert_refused(["uvx", "MCP_Server.SQLite==2025.4.25"], :archived_mcp_package)
    assert_admitted(["npx", "-y", "@modelcontextprotocol/server-filesystem@2.5.0", "/data"])
  end

  test "commands that name no registry package are admitted" do
    for command <- [
          ["/srv/bin/server", "--port", "1"],
          ["node", "/srv/server/index.js"],
          ["npx", "-y", "./server"],
          ["uvx", "--from", "/srv/server", "server"],
          ["npm", "run", "server"],
          ["npm", "--prefix", "/srv", "run", "server"],
          ["pnpm", "exec", "server"],
          ["uv", "--directory", "/srv", "run", "server"],
          ["docker", "run", "-i", "--rm", "ghcr.io/github/github-mcp-server:v2.4.2"],
          "/srv/bin/server"
        ] do
      assert_admitted(command)
    end

    assert McpServerApproval.admit(%{transport: :http, url: "https://mcp.example"}) == :ok
  end

  test "security regression: the key that the approval covers is the key that is checked" do
    pinned = ["npx", "server@1.2.3"]
    unpinned = ["npx", "server"]

    assert McpServerApproval.admit(%{"command" => pinned}) == :ok

    assert {:error, {:unpinned_mcp_package, _message}} =
             McpServerApproval.admit(%{"command" => unpinned})

    both = %{:command => unpinned, "command" => pinned}

    assert McpServerApproval.resource_uri("s", both) ==
             McpServerApproval.resource_uri("s", %{command: unpinned})

    assert {:error, {:unpinned_mcp_package, _message}} = McpServerApproval.admit(both)
  end

  test "a refusal says what to write and repeats no credentials" do
    assert assert_refused(["npx", "-y", "@scope/server@latest"]) =~ "@scope/server@x.y.z"
    assert assert_refused(["uvx", "server[cli]"]) =~ "server==x.y.z"
    assert assert_refused(["npm", "exec", "server@1.2.3", "--port", "1"]) =~ "--port"

    assert assert_refused("npx") =~ ~s(["npx", "-y", "<package>@x.y.z", "<arguments>"])
    assert assert_refused(["uv", "tool", "run"]) =~ ~s(["uv", "tool", "run", "<package>==x.y.z")

    for command <- [
          ["npx", "--registry=https://u:secret@example.com", "server@1.2.3"],
          ["npx", "https://u:secret@example.com/server.tgz"],
          ["uvx", "--from", "git+https://secret@example.com/server", "server"],
          ["uvx", "-ihttps://u:secret@example.com", "server"]
        ] do
      refute assert_refused(command) =~ "secret"
    end
  end
end
