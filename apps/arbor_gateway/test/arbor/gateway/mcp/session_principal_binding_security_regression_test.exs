defmodule Arbor.Gateway.MCP.SessionPrincipalBindingSecurityRegressionTest do
  @moduledoc """
  Security regression: `/mcp` sessions were not bound to the caller that
  created them.

  The gateway mounted `ExMCP.HttpPlug` without its `:principal_id` option, so
  every session was stored without a principal and any authenticated caller
  could use any `mcp-session-id`: attach over GET/SSE (which closes the
  owner's stream and replays its buffered events), POST into the session, or
  DELETE it.

  Every request goes through the real Router and its authentication plugs, in
  a process of its own as under a web server.
  """
  use ExUnit.Case, async: false

  import Plug.Conn
  import Plug.Test

  alias Arbor.Contracts.Security.SignedRequest
  alias Arbor.Gateway.Router
  alias Arbor.Security
  alias ExMCP.HttpPlug.SessionRegistry
  alias ExMCP.SessionManager

  @moduletag :fast

  @env_var "ARBOR_GATEWAY_API_KEY"
  @api_key "session-principal-binding-api-key"
  @buffered "BUFFERED-EVENT-OF-THE-SESSION-OWNER"
  @stream_wait_ms 1_000

  setup do
    previous_app = Application.fetch_env(:arbor_gateway, :api_key)
    previous_env = System.get_env(@env_var)
    System.delete_env(@env_var)
    Application.put_env(:arbor_gateway, :api_key, @api_key)

    on_exit(fn ->
      case previous_app do
        {:ok, key} -> Application.put_env(:arbor_gateway, :api_key, key)
        :error -> Application.delete_env(:arbor_gateway, :api_key)
      end

      if previous_env, do: System.put_env(@env_var, previous_env)
    end)

    owner = register_agent!("owner")

    %{
      owner: owner,
      agent: register_agent!("other"),
      api_key: {"x-api-key", @api_key},
      session_id: open_session!(owner)
    }
  end

  for {caller, label} <- [agent: "another agent", api_key: "an API-key caller"] do
    test "security regression: #{label} cannot attach to an agent's session over GET/SSE", ctx do
      buffer_event!(ctx.session_id)
      stream = open_stream!(ctx.owner, ctx.session_id)

      assert {:response, conn} = get_sse(ctx[unquote(caller)], ctx.session_id)
      assert_unknown_session(conn)

      assert SessionRegistry.lookup(ctx.session_id) == {:ok, stream}
      assert Process.alive?(stream)
    end

    test "security regression: #{label} cannot POST into an agent's session", ctx do
      assert_unknown_session(post(ctx[unquote(caller)], ctx.session_id, tools_list(2)))

      # Request ids are single use, so this also shows that the refused POST
      # did not claim the owner's id.
      assert post(ctx.owner, ctx.session_id, tools_list(2)).status == 200
    end

    test "security regression: #{label} cannot DELETE an agent's session", ctx do
      stream = open_stream!(ctx.owner, ctx.session_id)

      assert_unknown_session(
        request(ctx[unquote(caller)], :delete, "/mcp", session: ctx.session_id)
      )

      assert SessionRegistry.lookup(ctx.session_id) == {:ok, stream}
      assert post(ctx.owner, ctx.session_id, tools_list(2)).status == 200
    end

    test "security regression: #{label} cannot use the deprecated HTTP+SSE routes on it", ctx do
      stream = open_stream!(ctx.owner, ctx.session_id, "/mcp/sse")
      caller = ctx[unquote(caller)]
      message_path = "/mcp/message?sessionId=" <> ctx.session_id

      # A response to this POST would be written into the owner's stream.
      assert_unknown_session(request(caller, :post, message_path, body: tools_list(2)))
      refute streamed(stream) =~ ~s("jsonrpc")

      assert {:response, conn} = get_sse(caller, ctx.session_id, "/mcp/sse")
      assert_unknown_session(conn)
      assert_unknown_session(request(caller, :delete, "/mcp/sse/" <> ctx.session_id))
      assert SessionRegistry.lookup(ctx.session_id) == {:ok, stream}

      assert request(ctx.owner, :post, message_path, body: tools_list(2)).status == 202
      assert eventually(fn -> streamed(stream) =~ ~s("jsonrpc") end)
    end
  end

  test "security regression: an agent cannot use an API-key caller's session", ctx do
    session_id = open_session!(ctx.api_key)

    assert_unknown_session(post(ctx.agent, session_id, tools_list(2)))
    assert post(ctx.api_key, session_id, tools_list(2)).status == 200
  end

  test "security regression: an API-key session stores a fingerprint of the key, not the key",
       ctx do
    session_id = open_session!(ctx.api_key)
    {:ok, session} = SessionManager.get_session(session_id)

    assert session.principal_id ==
             "apikey:" <> Base.encode16(:crypto.hash(:sha256, @api_key), case: :lower)

    refute inspect(session, limit: :infinity, printable_limit: :infinity) =~ @api_key
  end

  test "security regression: a request without a principal gets no session" do
    # Not reachable through the Router: its authentication plugs refuse the
    # request first. If one of them ever lets a request through, the MCP plug
    # must not hand out a session that every other such request could use.
    conn =
      :post
      |> conn("/", initialize())
      |> put_req_header("content-type", "application/json")
      |> ExMCP.HttpPlug.call(ExMCP.HttpPlug.init(Router.mcp_http_init_opts()))

    assert conn.status == 500
    assert get_resp_header(conn, "mcp-session-id") == []
  end

  test "the owner can use its session and reconnect to it, with replay", ctx do
    first = open_stream!(ctx.owner, ctx.session_id)
    assert post(ctx.owner, ctx.session_id, tools_list(2)).status == 200
    buffer_event!(ctx.session_id)

    second = open_stream!(ctx.owner, ctx.session_id)
    assert second != first
    refute Process.alive?(first)
    assert eventually(fn -> streamed(second) =~ @buffered end)

    assert request(ctx.owner, :delete, "/mcp", session: ctx.session_id).status == 204
    assert_unknown_session(post(ctx.owner, ctx.session_id, tools_list(3)))
  end

  test "all holders of the shared API key are one principal, whichever header they use", ctx do
    session_id = open_session!(ctx.api_key)

    assert post({"authorization", "Bearer " <> @api_key}, session_id, tools_list(2)).status == 200
  end

  # --- Sessions and streams ---

  defp open_session!(caller) do
    conn = post(caller, nil, initialize())
    assert conn.status == 200, "initialize failed: #{conn.status} #{conn.resp_body}"
    [session_id] = get_resp_header(conn, "mcp-session-id")

    initialized = Jason.encode!(%{jsonrpc: "2.0", method: "notifications/initialized"})
    assert post(caller, session_id, initialized).status == 202
    session_id
  end

  defp buffer_event!(session_id) do
    {:ok, _event} = SessionManager.append_event(session_id, "message", %{"text" => @buffered})
  end

  # Opens a stream that lives until the test ends and returns its SSE handler.
  defp open_stream!(caller, session_id, path \\ "/mcp") do
    previous = SessionRegistry.lookup(session_id)

    start_supervised!(
      {Task, fn -> request(caller, :get, path, session: session_id, accept: :sse) end},
      id: make_ref()
    )

    assert eventually(fn ->
             match?({:ok, _}, SessionRegistry.lookup(session_id)) and
               SessionRegistry.lookup(session_id) != previous
           end)

    {:ok, stream} = SessionRegistry.lookup(session_id)
    stream
  end

  # A refused GET is answered. An accepted one keeps its request process
  # blocked for the life of the stream, so report what the caller was sent.
  defp get_sse(caller, session_id, path \\ "/mcp") do
    opts = [session: session_id, accept: :sse]
    task = Task.async(fn -> request(caller, :get, path, opts) end)

    case Task.yield(task, @stream_wait_ms) do
      {:ok, conn} ->
        {:response, conn}

      nil ->
        {:ok, stream} = SessionRegistry.lookup(session_id)
        body = streamed(stream)
        Task.shutdown(task, :brutal_kill)
        {:streaming, body}
    end
  end

  defp streamed(stream), do: :sys.get_state(stream).conn.resp_body || ""

  defp eventually(check, attempts \\ 100) do
    cond do
      check.() ->
        true

      attempts == 0 ->
        false

      true ->
        Process.sleep(10)
        eventually(check, attempts - 1)
    end
  end

  defp assert_unknown_session(conn) do
    assert {conn.status, conn.resp_body =~ "Session not found"} == {404, true},
           "expected an unknown-session refusal, got #{conn.status}: #{conn.resp_body}"

    refute conn.resp_body =~ @buffered
  end

  # --- Requests ---

  defp post(caller, session_id, body),
    do: request(caller, :post, "/mcp", session: session_id, body: body)

  defp request(caller, method, path, opts \\ []) do
    fn ->
      body = Keyword.get(opts, :body, "")

      method
      |> conn(path, body)
      |> Map.put(:remote_ip, {10, 21, 10, 21})
      |> put_req_header("content-type", "application/json")
      |> put_optional_header("mcp-session-id", opts[:session])
      |> put_optional_header("accept", if(opts[:accept] == :sse, do: "text/event-stream"))
      |> authenticate(caller, body)
      |> Router.call(Router.init([]))
    end
    |> Task.async()
    |> Task.await(:infinity)
  end

  defp put_optional_header(conn, _name, nil), do: conn
  defp put_optional_header(conn, name, value), do: put_req_header(conn, name, value)

  defp authenticate(conn, {header, value}, _body), do: put_req_header(conn, header, value)

  defp authenticate(conn, identity, body) do
    payload = conn.method <> "\n" <> conn.request_path <> "\n" <> body
    {:ok, signed} = SignedRequest.sign(payload, identity.agent_id, identity.private_key)

    envelope =
      Jason.encode!(%{
        "agent_id" => signed.agent_id,
        "timestamp" => DateTime.to_iso8601(signed.timestamp),
        "nonce" => Base.encode64(signed.nonce),
        "signature" => Base.encode64(signed.signature)
      })

    put_req_header(
      conn,
      "authorization",
      "Signature " <> Base.encode64(envelope, padding: false)
    )
  end

  defp register_agent!(name) do
    {:ok, identity} = Security.generate_identity(name: "mcp-session-#{name}")
    :ok = Security.register_identity_fixture(identity)
    on_exit(fn -> Security.deregister_identity_fixture(identity.agent_id) end)
    identity
  end

  defp initialize do
    Jason.encode!(%{
      jsonrpc: "2.0",
      id: 1,
      method: "initialize",
      params: %{
        protocolVersion: "2025-03-26",
        capabilities: %{},
        clientInfo: %{name: "session-principal-binding", version: "0.0.1"}
      }
    })
  end

  defp tools_list(id),
    do: Jason.encode!(%{jsonrpc: "2.0", id: id, method: "tools/list", params: %{}})
end
