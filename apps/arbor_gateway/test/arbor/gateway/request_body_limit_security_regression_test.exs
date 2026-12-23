defmodule Arbor.Gateway.RequestBodyLimitSecurityRegressionTest do
  @moduledoc """
  Security regression: the Gateway read and decoded large request bodies for
  callers it had not authenticated.

  A signature covers the body, so the body is read before the signature can be
  checked. Any well-formed `Authorization: Signature` header made the Gateway
  read up to 8 MB. Without that header, the JSON parser ran before the API key
  and JWT checks, again with 8 MB.

  The tests about how much is read talk to a real listener, because the web
  server decides how a body is cut into chunks.
  """
  use ExUnit.Case, async: false

  import Plug.Conn
  import Plug.Test

  alias Arbor.Contracts.Security.SignedRequest
  alias Arbor.Gateway.Router
  alias Arbor.Security

  @moduletag :integration

  @env_var "ARBOR_GATEWAY_API_KEY"
  @api_key "request-body-limit-test-key"
  @json {"content-type", "application/json"}
  @limit 1_048_576

  setup do
    previous = Map.new([:api_key, :rate_limit], &{&1, Application.fetch_env(:arbor_gateway, &1)})
    previous_env = System.get_env(@env_var)

    System.delete_env(@env_var)
    Application.put_env(:arbor_gateway, :api_key, @api_key)
    Application.put_env(:arbor_gateway, :rate_limit, max_requests: 10_000, window_seconds: 60)

    {:ok, identity} = Security.generate_identity(name: "request-body-limit")
    :ok = Security.register_identity_fixture(identity)

    listener = {__MODULE__, make_ref()}
    {:ok, _} = Plug.Cowboy.http(Router, [], ref: listener, ip: {127, 0, 0, 1}, port: 0)

    on_exit(fn ->
      :ok = Plug.Cowboy.shutdown(listener)
      Security.deregister_identity_fixture(identity.agent_id)
      if previous_env, do: System.put_env(@env_var, previous_env)

      for {key, value} <- previous do
        case value do
          {:ok, value} -> Application.put_env(:arbor_gateway, key, value)
          :error -> Application.delete_env(:arbor_gateway, key)
        end
      end
    end)

    %{identity: identity, port: :ranch.get_port(listener)}
  end

  test "security regression: a bogus signature cannot make the Gateway read a large body", ctx do
    # The client announces four times the limit and stops sending 128 KiB after
    # it. A server that wants to read on would leave it without an answer.
    socket = open!(ctx.port, "/mcp", [@json, bogus_signature()], 4 * @limit)
    :ok = :gen_tcp.send(socket, padding(@limit + 131_072))

    assert status!(socket) == 413
  end

  test "security regression: valid credentials do not raise the limit", ctx do
    # One byte over, which the web server can return as a complete body.
    body = padding(@limit + 1)

    for credential <- [signature(ctx.identity, "/api/nowhere", body), {"x-api-key", @api_key}] do
      socket = open!(ctx.port, "/api/nowhere", [@json, credential], byte_size(body))
      :ok = :gen_tcp.send(socket, body)

      assert status!(socket) == 413
    end
  end

  test "security regression: a caller without credentials is refused before its body is read",
       ctx do
    socket = open!(ctx.port, "/api/memory/recall", [@json], @limit)

    assert status!(socket) == 401
  end

  test "security regression: a body is not decoded for a caller that is refused" do
    malformed = "{"

    for {label, headers} <- [
          {"no credentials", []},
          {"a wrong API key", [{"x-api-key", "wrong"}]},
          {"a bogus signature", [bogus_signature()]}
        ] do
      conn = call(:post, "/api/memory/recall", malformed, [@json | headers])

      assert conn.status == 401, "#{label}: #{conn.status}"
      assert %Plug.Conn.Unfetched{} = conn.body_params
    end
  end

  test "security regression: the unauthenticated health route does not decode a body" do
    conn = call(:post, "/health", "{", [@json])

    assert conn.status == 404
    assert %Plug.Conn.Unfetched{} = conn.body_params
  end

  test "a body read for a failed signature still reaches the route", ctx do
    # The web server hands a body out once. Here the API key authenticates the
    # caller after the signature has failed.
    body = Jason.encode!(%{"agent_id" => ctx.identity.agent_id, "query" => "anything"})
    headers = [@json, bogus_signature(), {"x-api-key", @api_key}]
    socket = open!(ctx.port, "/api/memory/recall", headers, byte_size(body))
    :ok = :gen_tcp.send(socket, body)

    # An API key names no agent, so the route refuses it. Without the body it
    # would answer 400.
    assert status!(socket) == 403
  end

  test "a body of exactly the limit is accepted from a signed and from an API-key caller", ctx do
    body = padding(@limit)

    for credential <- [signature(ctx.identity, "/api/nowhere", body), {"x-api-key", @api_key}] do
      conn = call(:post, "/api/nowhere", body, [@json, credential])

      # There is no such route, so the request got past authentication and
      # parsing.
      assert conn.status == 404
      assert conn.body_params == Jason.decode!(body)
    end
  end

  # A JSON document of exactly `size` bytes.
  defp padding(size) do
    empty = ~s({"pad":""})
    ~s({"pad":") <> String.duplicate("a", size - byte_size(empty)) <> ~s("})
  end

  defp bogus_signature do
    envelope(
      "agent_" <> String.duplicate("ab", 32),
      DateTime.utc_now(),
      :crypto.strong_rand_bytes(16),
      :crypto.strong_rand_bytes(64)
    )
  end

  defp signature(identity, path, body) do
    {:ok, signed} =
      SignedRequest.sign("POST\n#{path}\n" <> body, identity.agent_id, identity.private_key)

    envelope(signed.agent_id, signed.timestamp, signed.nonce, signed.signature)
  end

  defp envelope(agent_id, timestamp, nonce, signature) do
    encoded =
      %{
        "agent_id" => agent_id,
        "timestamp" => DateTime.to_iso8601(timestamp),
        "nonce" => Base.encode64(nonce),
        "signature" => Base.encode64(signature)
      }
      |> Jason.encode!()
      |> Base.encode64(padding: false)

    {"authorization", "Signature " <> encoded}
  end

  defp call(method, path, body, headers) do
    headers
    |> Enum.reduce(conn(method, path, body), fn {name, value}, conn ->
      put_req_header(conn, name, value)
    end)
    |> Router.call(Router.init([]))
  end

  defp open!(port, path, headers, content_length) do
    {:ok, socket} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false], 5_000)
    on_exit(fn -> :gen_tcp.close(socket) end)

    lines =
      for {name, value} <- headers ++ [{"content-length", "#{content_length}"}],
          do: "#{name}: #{value}\r\n"

    :ok =
      :gen_tcp.send(socket, ["POST #{path} HTTP/1.1\r\nhost: 127.0.0.1\r\n", lines, "\r\n"])

    socket
  end

  # Well under the time the web server waits for the rest of a body (15 s).
  defp status!(socket) do
    assert {:ok, "HTTP/1.1 " <> <<status::binary-size(3)>>} = :gen_tcp.recv(socket, 12, 5_000)
    String.to_integer(status)
  end
end
