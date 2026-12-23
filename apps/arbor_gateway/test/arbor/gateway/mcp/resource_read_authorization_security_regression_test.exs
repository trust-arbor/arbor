defmodule Arbor.Gateway.MCP.ResourceReadAuthorizationSecurityRegressionTest do
  @moduledoc """
  Security regression: `Arbor.Gateway.read_mcp_resource/3` authorized a name
  derived from the requested URI and then read the URI. For a URI that the
  server did not advertise the name was the URI's basename, so a grant for
  `config.json` read any `.../config.json` the server would serve. Names, which
  the external server chooses, went into the capability URI unescaped, and
  `skip_auth: true` turned authorization off for tools and resources alike.

  Asserted through the public facade with real capability grants against an
  in-process MCP server that serves every URI it is asked for and counts the
  requests it receives.
  """
  use ExUnit.Case, async: false

  alias Arbor.Gateway
  alias Arbor.Gateway.MCP.ClientSupervisor
  alias Arbor.Security
  alias ExMCP.Testing.MockServer

  @moduletag :integration

  @server "resource_auth"
  @advertised "file:///app/config.json"

  setup do
    start_supervised!(ClientSupervisor)
    {:ok, identity} = Security.generate_identity(name: "mcp-resource-auth")
    :ok = Security.register_identity_fixture(identity)

    on_exit(fn ->
      Security.TestCapabilityMutation.revoke_all(identity.agent_id)
      Security.deregister_identity_fixture(identity.agent_id)
    end)

    %{agent_id: identity.agent_id}
  end

  test "an advertised resource is readable with its grant, and only with it", ctx do
    server = connect!(resources: [resource(@advertised, "config.json")])

    assert {:error, :unauthorized, _} = read(ctx, @advertised)
    assert requests(server, "resources/read") == 0

    grant!(ctx, "resource/config.json")
    assert {:ok, %{value: [%{"text" => text}], taint: taint}} = read(ctx, @advertised)
    assert text =~ @advertised
    assert taint.level == :untrusted
  end

  test "security regression: a grant does not read other URIs with the same basename", ctx do
    server = connect!(resources: [resource(@advertised, "config.json")])
    grant!(ctx, "resource/config.json")

    for uri <- [
          "file:///home/someone/.ssh/config.json",
          "file:///app/config.json?version=1",
          "FILE:///app/config.json",
          "db://prod/config.json",
          "config.json"
        ] do
      assert {:error, :unauthorized, _} = read(ctx, uri)
    end

    assert requests(server, "resources/read") == 0
  end

  test "security regression: a name shared by two advertised URIs authorizes neither", ctx do
    other = "file:///secrets/config.json"

    server =
      connect!(resources: [resource(@advertised, "config.json"), resource(other, "config.json")])

    grant!(ctx, "resource/config.json")

    assert {:error, :unauthorized, _} = read(ctx, other)
    assert {:error, :unauthorized, _} = read(ctx, @advertised)
    assert requests(server, "resources/read") == 0
  end

  test "security regression: a resource name cannot place itself under another grant", ctx do
    # Each grant covers something else: a subtree, a tool called "resource",
    # or a path that the name would climb out of.
    names = %{
      "file:///1" => "public/secret",
      "file:///2" => "public/../secret",
      "file:///3" => "",
      "file:///4" => "."
    }

    server = connect!(resources: for({uri, name} <- names, do: resource(uri, name)))
    grant!(ctx, "resource/public/**")
    grant!(ctx, "resource/secret")
    grant!(ctx, "resource")

    # A grant for the name "." cannot exist, so nothing covers that one.
    assert {:error, {:invalid_resource_uri, _uri}} = grant(ctx, "resource/.")

    for {uri, name} <- names do
      assert match?({:error, :unauthorized, _}, read(ctx, uri)),
             "read the resource named #{inspect(name)}"
    end

    assert requests(server, "resources/read") == 0
  end

  test "security regression: a resource name that is URI syntax has no capability URI" do
    # An operator who grants the listed `capability_uri` of a resource called
    # `*` or `**` would grant every resource of the server.
    names = ["*", "**", "a/b", "a/*", "..", ".", "../sample_tool", "", "a b"]
    connect!(resources: for(name <- ["config.json" | names], do: resource("x://" <> name, name)))

    uris = Map.new(Gateway.list_mcp_resources(@server), &{&1.name, &1.capability_uri})

    assert uris["config.json"] == "arbor://mcp/#{@server}/resource/config.json"
    for name <- names, do: assert({name, uris[name]} == {name, nil})
  end

  test "security regression: skip_auth: true does not bypass authorization", ctx do
    server =
      connect!(
        tools: [MockServer.sample_tool(name: "sample_tool")],
        resources: [resource(@advertised, "config.json")]
      )

    call = &Gateway.call_mcp_tool(@server, "sample_tool", %{"input" => "x"}, &1)

    assert {:error, :missing_agent_id} = call.(skip_auth: true)
    assert {:error, :unauthorized, _} = call.(agent_id: ctx.agent_id, skip_auth: true)

    assert {:error, :missing_agent_id} =
             Gateway.read_mcp_resource(@server, @advertised, skip_auth: true)

    assert {:error, :unauthorized, _} =
             Gateway.read_mcp_resource(@server, @advertised,
               agent_id: ctx.agent_id,
               skip_auth: true
             )

    assert requests(server, "tools/call") == 0
    assert requests(server, "resources/read") == 0
  end

  defp read(ctx, uri), do: Gateway.read_mcp_resource(@server, uri, agent_id: ctx.agent_id)

  defp grant!(ctx, path), do: {:ok, _} = grant(ctx, path)

  defp grant(ctx, path) do
    Security.grant_fixture(
      principal: ctx.agent_id,
      resource: "arbor://mcp/#{@server}/#{path}"
    )
  end

  defp resource(uri, name), do: MockServer.sample_resource(uri: uri, name: name)

  defp requests(server, method), do: Map.get(MockServer.get_call_count(server), method, 0)

  defp connect!(opts) do
    {:ok, server} = MockServer.start_link(opts)
    {:ok, _pid} = Gateway.connect_mcp_server(@server, %{transport: :test, server: server})
    wait_until_connected!()
    server
  end

  defp wait_until_connected!(attempts \\ 100) do
    case Gateway.mcp_server_status(@server) do
      {:ok, %{connection_status: :connected}} ->
        :ok

      _ when attempts > 0 ->
        Process.sleep(20)
        wait_until_connected!(attempts - 1)

      other ->
        flunk("MCP server never connected: #{inspect(other)}")
    end
  end
end
