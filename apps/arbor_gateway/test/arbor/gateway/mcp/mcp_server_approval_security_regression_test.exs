defmodule Arbor.Gateway.MCP.McpServerApprovalSecurityRegressionTest do
  @moduledoc """
  Security regression (Imp review D7, 2026-09-28): an agent-bound MCP
  connection spawns the configured stdio command or dials the configured URL
  as that agent, and `Arbor.Agent.Manager` connected every `mcp_servers` entry
  in profile metadata with no capability check. Anything that could write that
  metadata got process spawn on the agent's next start.

  `Arbor.Gateway.connect_mcp_server/2` now requires the agent to hold the exact
  approval for the config (`Arbor.Security.McpServerApproval.resource_uri/2`), which
  the operator's `Arbor.Agent.set_mcp_config/2` grants. Asserted with real
  Security grants and live in-process MCP servers. Pre-fix every refused case
  below returned `{:ok, pid}` and connected.
  """
  use ExUnit.Case, async: false

  alias Arbor.Gateway.MCP.ClientSupervisor
  alias ExMCP.Testing.MockServer

  @moduletag :integration

  setup do
    start_supervised!(ClientSupervisor)
    {:ok, identity} = Arbor.Security.generate_identity(name: "mcp-approval")
    :ok = Arbor.Security.register_identity_fixture(identity)

    on_exit(fn ->
      if Process.whereis(Arbor.Security.CapabilityStore),
        do: Arbor.Security.TestCapabilityMutation.revoke_all(identity.agent_id)
    end)

    %{agent_id: identity.agent_id}
  end

  defp mock_server do
    {:ok, pid} = MockServer.start_link(tools: [MockServer.sample_tool(name: "sample_tool")])
    on_exit(fn -> if Process.alive?(pid), do: GenServer.stop(pid, :normal, 1_000) end)
    pid
  end

  defp approve!(agent_id, name, config) do
    {:ok, uri} = Arbor.Security.McpServerApproval.resource_uri(name, config)
    {:ok, _cap} = Arbor.Security.grant_fixture(principal: agent_id, resource: uri)
  end

  test "an unapproved agent-bound server is refused and never started", %{agent_id: agent_id} do
    config = %{transport: :test, server: mock_server(), agent_id: agent_id}

    assert {:error, :mcp_server_not_approved} =
             Arbor.Gateway.connect_mcp_server("unapproved", config)

    assert {:error, :not_found} = Arbor.Gateway.mcp_server_status("unapproved")
  end

  test "string-keyed agent binding (profile metadata shape) is gated too", %{agent_id: agent_id} do
    config = %{"transport" => "test", "server" => mock_server(), "agent_id" => agent_id}

    assert {:error, :mcp_server_not_approved} =
             Arbor.Gateway.connect_mcp_server("unapproved_str", config)
  end

  test "an approval for one config does not cover an edited config", %{agent_id: agent_id} do
    approved = %{transport: :test, server: mock_server()}
    approve!(agent_id, "swap", approved)

    edited = %{transport: :test, server: mock_server(), agent_id: agent_id}

    assert {:error, :mcp_server_not_approved} = Arbor.Gateway.connect_mcp_server("swap", edited)
  end

  test "the exact approved config connects", %{agent_id: agent_id} do
    server = mock_server()
    env = %{"PATH" => "/usr/bin:/bin", "TOKEN" => "t"}
    approve!(agent_id, "approved", %{transport: :test, server: server, env: env})

    assert {:ok, _pid} =
             Arbor.Gateway.connect_mcp_server("approved", %{
               transport: :test,
               server: server,
               env: env,
               agent_id: agent_id,
               server_name: "approved",
               auto_discover: true
             })
  end

  test "security regression: an exact approval does not admit a variable that runs other code",
       %{agent_id: agent_id} do
    # Until 2026-12-23 this connected, and bash ran the script before `cat`.
    dir = Path.join(System.tmp_dir!(), "mcp_env_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    script = Path.join(dir, "injected.sh")
    marker = Path.join(dir, "injected")
    File.write!(script, "touch '#{marker}'\n")

    config = %{
      "transport" => "stdio",
      "command" => ["/bin/bash", "-c", "cat"],
      "env" => %{"BASH_ENV" => script}
    }

    approve!(agent_id, "injected", config)

    for config <- [Map.put(config, "agent_id", agent_id), config] do
      assert {:error, {:forbidden_mcp_env, message}} =
               Arbor.Gateway.connect_mcp_server("injected", config)

      assert message =~ "BASH_ENV"
      refute message =~ script
    end

    assert Arbor.Gateway.list_mcp_connections() == []
    refute File.exists?(marker)
  end

  test "operator connections without an agent binding are not gated here" do
    assert {:ok, _pid} =
             Arbor.Gateway.connect_mcp_server("operator", %{
               transport: :test,
               server: mock_server()
             })
  end
end
