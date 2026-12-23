defmodule Arbor.Web.LoopbackHostSecurityRegressionTest do
  use ExUnit.Case, async: false

  import Plug.Test

  alias Arbor.Web.LoopbackHost

  @moduletag :fast

  defmodule Endpoint do
    use Arbor.Web.Endpoint, otp_app: :arbor_web, check_host: {__MODULE__, :open?, []}

    def open?, do: Application.get_env(:arbor_web, :loopback_host_test_open?, true)
  end

  setup do
    keys = [Endpoint, :dev_allowed_hosts, :dev_allow_any_host, :loopback_host_test_open?]
    previous = Enum.map(keys, &{&1, Application.fetch_env(:arbor_web, &1)})
    Enum.each(keys, &Application.delete_env(:arbor_web, &1))

    Application.put_env(:arbor_web, Endpoint,
      server: false,
      secret_key_base: String.duplicate("test-only-secret", 8),
      check_origin: :conn
    )

    start_supervised!(Endpoint)

    on_exit(fn ->
      Enum.each(previous, fn
        {key, {:ok, value}} -> Application.put_env(:arbor_web, key, value)
        {key, :error} -> Application.delete_env(:arbor_web, key)
      end)
    end)
  end

  test "security regression: only hosts that no web page can claim are allowed" do
    for host <- ["localhost", "LOCALHOST", "127.0.0.1", "10.42.42.6", "[::1]", "[fd00::4001]"] do
      assert {host, LoopbackHost.allowed_host?(host)} == {host, true}
    end

    for host <- [
          "attacker.example",
          "localhost.attacker.example",
          "127.0.0.1.attacker.example",
          "10.42.42",
          "[attacker.example]",
          ""
        ] do
      assert {host, LoopbackHost.allowed_host?(host)} == {host, false}
    end
  end

  test "security regression: a refused Host reaches neither sockets nor static files" do
    for path <- ["/live/websocket?vsn=2.0.0", "/assets/phoenix/phoenix.mjs", "/tidewave/mcp"] do
      conn = call(path, "attacker.example")
      assert {path, conn.status, conn.halted} == {path, 403, true}
    end

    assert call("/live/websocket?vsn=2.0.0", "localhost").state == :upgraded
    assert call("/assets/phoenix/phoenix.mjs", "localhost").status == 200
  end

  test "an IPv6 address in the Host matches the same address in the Origin" do
    # Cowboy keeps the brackets in conn.host and URI.parse/1 drops them.
    assert call("/live/websocket?vsn=2.0.0", "[::1]").state == :upgraded
  end

  test "the endpoint's own policy decides on each request whether the Host is checked" do
    Application.put_env(:arbor_web, :loopback_host_test_open?, false)
    assert call("/assets/phoenix/phoenix.mjs", "arbor.example").status == 200

    Application.put_env(:arbor_web, :loopback_host_test_open?, true)
    assert call("/assets/phoenix/phoenix.mjs", "arbor.example").status == 403
  end

  defp call(path, host) do
    conn = conn(:get, "http://localhost:4001" <> path)

    headers = [
      {"host", host <> ":4001"},
      {"origin", "http://" <> host <> ":4001"},
      {"connection", "upgrade"},
      {"upgrade", "websocket"},
      {"sec-websocket-version", "13"},
      {"sec-websocket-key", "dGhlIHNhbXBsZSBub25jZQ=="}
    ]

    Endpoint.call(%{conn | host: host, req_headers: headers}, [])
  end
end
