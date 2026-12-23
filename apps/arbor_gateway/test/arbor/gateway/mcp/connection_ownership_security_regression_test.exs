defmodule Arbor.Gateway.MCP.ConnectionOwnershipSecurityRegressionTest do
  @moduledoc """
  Security regression: an MCP connection's owning agent was stored and never
  read. `Arbor.Gateway.call_mcp_tool/4` authorized the caller and then used the
  first connection with a matching server name, so an agent could drive another
  agent's MCP server, with that agent's credentials. Same-named connections could
  be started without limit, and a disconnect stopped whichever came first. Tool
  names, which the external server chooses, went into the capability URI
  unescaped, so a grant to read resources could cover a tool.

  Asserted through the public facade with real approvals and capability grants
  against in-process MCP servers that say in every answer whose server they are.
  """
  use ExUnit.Case, async: false

  alias Arbor.Gateway
  alias Arbor.Gateway.MCP.{ClientConnection, ClientSupervisor, Handler}
  alias Arbor.Security
  alias Arbor.Security.McpServerApproval
  alias ExMCP.Testing.MockServer

  @moduletag :integration

  @server "github"
  @uri "repo://readme"

  defmodule LabelledServer do
    @moduledoc false
    def list_tools(state), do: Enum.map(state.tools, &MockServer.sample_tool(name: &1))

    def list_resources(_state),
      do: [MockServer.sample_resource(uri: "repo://readme", name: "readme")]

    def call_tool(_name, _arguments, state),
      do: %{"content" => [%{"type" => "text", "text" => state.label}]}

    def read_resource(uri, state),
      do: %{"contents" => [%{"uri" => uri, "mimeType" => "text/plain", "text" => state.label}]}
  end

  setup do
    start_supervised!(ClientSupervisor)
    :ok
  end

  test "security regression: same-named servers each serve only the agent that owns them" do
    [a, b] = [agent!(), agent!()]
    connect!("server of a", a)
    connect!("server of b", b)

    assert {call(a), read(a)} == {{:ok, "server of a"}, {:ok, "server of a"}}
    assert {call(b), read(b)} == {{:ok, "server of b"}, {:ok, "server of b"}}

    assert arbor_run(a) =~ "server of a"
    assert arbor_run(b) =~ "server of b"
  end

  test "security regression: a capability alone does not reach another agent's connection" do
    [a, b] = [agent!(), agent!()]
    server = connect!("server of a", a)

    assert call(b) == {:error, {:not_connected, @server}}
    assert read(b) == {:error, {:not_connected, @server}}
    assert arbor_run(b) =~ "not connected"
    assert requests(server, ["tools/call", "resources/read"]) == 0
  end

  test "an operator's connection serves agents that hold the capability and own none" do
    [a, b, ungranted] = [agent!(), agent!(), agent!(grants: [])]
    connect!("server of a", a)
    connect!("server of the operator", nil)

    assert call(a) == {:ok, "server of a"}
    assert call(b) == {:ok, "server of the operator"}
    assert read(b) == {:ok, "server of the operator"}
    assert {:error, :unauthorized, _} = call(ungranted)
  end

  test "an agent whose own connection is down is not served by the operator's" do
    a = agent!()
    operators = connect!("server of the operator", nil)

    # A's server is approved but gone, so its connection exists and keeps retrying.
    {gone, ref} = spawn_monitor(fn -> :ok end)
    assert_receive {:DOWN, ^ref, :process, ^gone, _}
    {:ok, pid} = start(gone, a)
    wait_for_status!(pid, :disconnected)

    assert {:error, %{outcome: :not_sent}} = call(a)
    assert read(a) == {:error, {:not_connected, :disconnected}}
    assert requests(operators, ["tools/call", "resources/read"]) == 0
  end

  test "security regression: a second connection with the same owner and name is refused" do
    for owner <- [agent!(), nil] do
      servers = for n <- 1..8, do: labelled_server!("server #{n}")
      Enum.each(servers, &approve!(&1, owner))

      results =
        servers
        |> Task.async_stream(&Gateway.connect_mcp_server(@server, config(&1, owner)),
          max_concurrency: 8
        )
        |> Enum.map(fn {:ok, result} -> result end)

      assert {[{:ok, pid}], refused} = Enum.split_with(results, &match?({:ok, _}, &1))
      assert Enum.uniq(refused) == [{:error, :already_connected}]
      assert Process.alive?(pid)
    end

    assert length(Gateway.list_mcp_connections()) == 2
  end

  test "security regression: a disconnect stops only the connection of the named owner" do
    [a, b, c] = [agent!(), agent!(), agent!()]
    connect!("server of a", a)
    connect!("server of b", b)
    connect!("server of the operator", nil)

    assert :ok = Gateway.disconnect_mcp_server(@server)
    assert call(a) == {:ok, "server of a"}
    assert call(b) == {:ok, "server of b"}
    assert call(c) == {:error, {:not_connected, @server}}

    assert {:error, :not_found} = Gateway.disconnect_mcp_server(@server)
    assert {:error, :not_found} = Gateway.disconnect_mcp_server(@server, agent_id: c)
    assert :ok = Gateway.disconnect_mcp_server(@server, agent_id: b)
    assert call(a) == {:ok, "server of a"}
    assert call(b) == {:error, {:not_connected, @server}}

    # The name is free again for the owner that disconnected.
    connect!("new server of b", b)
    assert call(b) == {:ok, "new server of b"}
  end

  test "security regression: the owner that was approved is the owner that is recorded" do
    [a, b] = [agent!(), agent!()]
    server = labelled_server!("server of a")
    approve!(server, a)

    config = %{:transport => :test, :server => server, :agent_id => nil, "agent_id" => a}
    {:ok, pid} = Gateway.connect_mcp_server(@server, config)
    wait_for_status!(pid, :connected)

    assert call(b) == {:error, {:not_connected, @server}}
    assert call(a) == {:ok, "server of a"}
  end

  test "security regression: a grant to read resources does not authorize a tool" do
    # `resource/**` also matches `resource`, the URI of a tool with that name.
    a = agent!(grants: ["resource/**"])
    tools = ["resource/readme", "resource", "resource/../whoami", "*", "**", ".", "..", ""]
    server = connect!("server of a", a, tools: tools)

    assert Enum.reject(tools, &match?({:error, :unauthorized, _}, call(a, &1))) == []
    assert requests(server, ["tools/call"]) == 0
    assert read(a) == {:ok, "server of a"}

    listed = Map.new(Gateway.list_mcp_tools(@server), &{&1.mcp_tool_name, &1.capability_uri})
    assert listed == Map.new(tools, &{&1, nil})
  end

  test "security regression: a server name cannot give a tool the URI of a resource" do
    # Server `github/resource` with tool `readme` reads like resource `readme` of `github`.
    a = agent!(grants: ["resource/readme"])
    server = labelled_server!("server of the operator")
    name = @server <> "/resource"
    {:ok, pid} = Gateway.connect_mcp_server(name, config(server, nil))
    wait_for_status!(pid, :connected)

    assert {:error, :unauthorized, _} =
             Gateway.call_mcp_tool(name, "readme", %{}, agent_id: a)

    assert requests(server, ["tools/call"]) == 0
  end

  defp call(agent_id, tool \\ "whoami") do
    with {:ok, %{value: label}} <- Gateway.call_mcp_tool(@server, tool, %{}, agent_id: agent_id),
         do: {:ok, label}
  end

  defp read(agent_id) do
    with {:ok, %{value: [%{"text" => label}]}} <-
           Gateway.read_mcp_resource(@server, @uri, agent_id: agent_id),
         do: {:ok, label}
  end

  # The MCP tool through which an external client reaches these servers.
  defp arbor_run(agent_id) do
    Process.put(:arbor_authenticated_agent_id, agent_id)
    args = %{"action" => "mcp.#{@server}.whoami", "params" => %{}}
    {:ok, %{content: [%{text: text}]}, _state} = Handler.handle_call_tool("arbor_run", args, %{})
    text
  after
    Process.delete(:arbor_authenticated_agent_id)
  end

  defp requests(server, methods) do
    counts = MockServer.get_call_count(server)
    methods |> Enum.map(&Map.get(counts, &1, 0)) |> Enum.sum()
  end

  defp agent!(opts \\ []) do
    {:ok, identity} = Security.generate_identity(name: "mcp-ownership")
    :ok = Security.register_identity_fixture(identity)

    for path <- Keyword.get(opts, :grants, ["whoami", "resource/readme"]) do
      grant!(identity.agent_id, "arbor://mcp/#{@server}/#{path}")
    end

    on_exit(fn ->
      Security.TestCapabilityMutation.revoke_all(identity.agent_id)
      Security.deregister_identity_fixture(identity.agent_id)
    end)

    identity.agent_id
  end

  defp grant!(agent_id, uri),
    do: {:ok, _} = Security.grant_fixture(principal: agent_id, resource: uri)

  defp labelled_server!(label, opts \\ []) do
    state = %{label: label, tools: Keyword.get(opts, :tools, ["whoami"])}
    {:ok, server} = MockServer.start_link(handler: LabelledServer, state: state)
    server
  end

  defp connect!(label, owner, opts \\ []) do
    server = labelled_server!(label, opts)
    {:ok, pid} = start(server, owner)
    wait_for_status!(pid, :connected)
    server
  end

  defp start(server, owner) do
    approve!(server, owner)
    Gateway.connect_mcp_server(@server, config(server, owner))
  end

  defp config(server, nil), do: %{transport: :test, server: server}
  defp config(server, owner), do: Map.put(config(server, nil), :agent_id, owner)

  defp approve!(_server, nil), do: :ok

  defp approve!(server, owner) do
    {:ok, uri} = McpServerApproval.resource_uri(@server, config(server, nil))
    grant!(owner, uri)
  end

  defp wait_for_status!(pid, wanted, attempts \\ 100) do
    case ClientConnection.status(pid) do
      {:ok, %{connection_status: ^wanted, connect_attempts: tries}}
      when wanted == :connected or tries > 0 ->
        :ok

      _ when attempts > 0 ->
        Process.sleep(20)
        wait_for_status!(pid, wanted, attempts - 1)

      other ->
        flunk("MCP connection never became #{wanted}: #{inspect(other)}")
    end
  end
end
