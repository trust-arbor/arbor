defmodule Arbor.RepoGuards.McpServerApprovalPublicSurfaceTest do
  use ExUnit.Case, async: true

  @moduletag :fast

  @consumer_apps [:arbor_agent, :arbor_ai, :arbor_gateway]
  @root_imports [
    {Arbor.Security, :mcp_server_approval_uri, 2},
    {Arbor.Security, :mcp_server_approval_prefix, 0}
  ]

  test "compiled consumers use the MCP server approval facade" do
    root_callers =
      Enum.flat_map(@consumer_apps, fn app ->
        beam_paths = Path.wildcard(Path.join(Application.app_dir(app, "ebin"), "Elixir.*.beam"))
        assert beam_paths != [], "missing compiled modules for #{app}"

        Enum.flat_map(beam_paths, fn path ->
          {:ok, {module, [imports: imports]}} =
            :beam_lib.chunks(String.to_charlist(path), [:imports])

          for import <- imports, import in @root_imports, do: {module, import}
        end)
      end)

    assert root_callers == [],
           "modules call root MCP approval methods: #{inspect(root_callers)}"
  end
end
