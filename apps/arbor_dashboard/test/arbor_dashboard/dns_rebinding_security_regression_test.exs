defmodule Arbor.Dashboard.DnsRebindingSecurityRegressionTest do
  use ExUnit.Case, async: false

  import Plug.Conn, only: [get_resp_header: 2, get_session: 2]
  import Plug.Test

  alias Arbor.Dashboard.Endpoint
  alias Arbor.Dashboard.OidcAuth
  alias Arbor.Dashboard.ProjectConfig

  @moduletag :fast

  # A development dashboard needs no login: every request becomes the local
  # operator. Listening on loopback keeps other machines out, but not web pages.
  # A page at attacker.example that re-points its own name at 127.0.0.1 is, to
  # the browser, the same site as the dashboard, so it could read every view and
  # open LiveView sockets as the operator.

  @rebound "attacker.example:4001"
  @reachable ["localhost:4001", "127.0.0.1:4001", "[::1]:4001", "10.42.42.6:4001"]
  @settings [
    {:arbor_capabilities, :oidc},
    {:arbor_dashboard, :require_auth},
    {:arbor_dashboard, :local_dev_operator},
    {:arbor_web, :dev_allowed_hosts},
    {:arbor_web, :dev_allow_any_host}
  ]

  setup do
    previous =
      Enum.map(@settings, fn {app, key} -> {app, key, Application.fetch_env(app, key)} end)

    endpoint = Application.fetch_env!(:arbor_dashboard, Endpoint)

    on_exit(fn ->
      Enum.each(previous, fn
        {app, key, {:ok, value}} -> Application.put_env(app, key, value)
        {app, key, :error} -> Application.delete_env(app, key)
      end)

      :ok = Endpoint.config_change([{Endpoint, endpoint}], [])
    end)

    boot_development!(%{})
  end

  describe "a page that points its own host name at the dashboard" do
    test "security regression: gets no page and no operator session" do
      conn = get_page(@rebound)

      assert conn.status == 403
      assert conn.halted
      assert get_resp_header(conn, "set-cookie") == []
      refute conn.assigns[:current_agent_id]
      refute conn.resp_body =~ "attacker.example"
      assert conn.resp_body =~ "ARBOR_DEV_ALLOWED_HOSTS"
    end

    test "security regression: gets no LiveView socket, though its Origin matches its Host" do
      assert socket(@rebound, "http://" <> @rebound) == 403
    end

    test "security regression: is not made the operator by OidcAuth either" do
      conn =
        :get
        |> conn("http://" <> @rebound <> "/")
        |> init_test_session(%{})
        |> OidcAuth.call(OidcAuth.init([]))

      refute conn.assigns[:current_agent_id]
      refute get_session(conn, "agent_id")
    end
  end

  test "security regression: a LiveView socket opened by another site's page is refused" do
    for origin <- [
          "http://attacker.example",
          "http://" <> @rebound,
          "http://localhost:3000",
          "http://10.42.42.6:4001",
          "null"
        ] do
      assert {origin, socket("localhost:4001", origin)} == {origin, 403}
    end
  end

  test "localhost and IP addresses still reach the dashboard and its LiveViews" do
    # 14001 is the local end of the documented SSH tunnel to a remote node.
    for host <- ["localhost:14001" | @reachable] do
      conn = get_page(host)

      assert {host, conn.status} == {host, 200}
      assert conn.assigns.current_agent_id == OidcAuth.local_dev_operator_id()
      assert {host, socket(host, "http://" <> host)} == {host, :upgraded}
    end
  end

  test "security regression: ARBOR_DEV_ALLOWED_HOSTS adds the listed names and nothing else" do
    boot_development!(%{"ARBOR_DEV_ALLOWED_HOSTS" => "devbox.lan, Other.LAN ,"})

    for host <- ["devbox.lan:4001", "other.lan:4001", "localhost:4001"] do
      assert {host, get_page(host).status} == {host, 200}
      assert {host, socket(host, "http://" <> host)} == {host, :upgraded}
    end

    for host <- [@rebound, "sub.devbox.lan:4001", "devbox.lan.attacker.example:4001"] do
      assert {host, get_page(host).status} == {host, 403}
    end

    assert get_page("").status == 403
    assert socket("devbox.lan:4001", "http://attacker.example") == 403
  end

  test "ARBOR_DEV_ALLOW_ANY_HOST=1 turns both checks off" do
    boot_development!(%{"ARBOR_DEV_ALLOW_ANY_HOST" => "1"})

    assert get_page("arbor.example:4001").status == 200
    assert socket("arbor.example:4001", "https://arbor.example") == :upgraded
  end

  test "a dashboard that requires a login does not check the Host, as before" do
    Application.put_env(:arbor_dashboard, :require_auth, true)

    # Refused for its missing password, not for its name.
    assert get_page("arbor.example").status == 503
  end

  # Host and Origin settings as `mix arbor.start` reads them. The test
  # environment never had the open `check_origin` that development had, so
  # testing under it would hide half of the defect.
  defp boot_development!(variables) do
    unset = %{"ARBOR_DEV_ALLOWED_HOSTS" => nil, "ARBOR_DEV_ALLOW_ANY_HOST" => nil}
    config = ProjectConfig.read(:dev, Map.merge(unset, variables))

    operator? = Keyword.fetch!(config[:arbor_dashboard], :local_dev_operator)

    Application.put_env(:arbor_capabilities, :oidc, [])
    Application.delete_env(:arbor_dashboard, :require_auth)
    Application.put_env(:arbor_dashboard, :local_dev_operator, operator?)

    for key <- [:dev_allowed_hosts, :dev_allow_any_host] do
      case Keyword.fetch(config[:arbor_web], key) do
        {:ok, value} -> Application.put_env(:arbor_web, key, value)
        :error -> Application.delete_env(:arbor_web, key)
      end
    end

    origin = Keyword.fetch!(config[:arbor_dashboard][Endpoint], :check_origin)

    changed =
      :arbor_dashboard |> Application.fetch_env!(Endpoint) |> Keyword.put(:check_origin, origin)

    Endpoint.config_change([{Endpoint, changed}], [])
  end

  defp get_page(host), do: "/settings" |> request(host) |> Endpoint.call([])

  # The answer to a LiveView socket upgrade: `:upgraded` or the refusal's status.
  defp socket(host, origin) do
    conn = request("/live/websocket?vsn=2.0.0", host)

    upgrade_headers = [
      {"host", host},
      {"origin", origin},
      {"connection", "upgrade"},
      {"upgrade", "websocket"},
      {"sec-websocket-version", "13"},
      {"sec-websocket-key", "dGhlIHNhbXBsZSBub25jZQ=="}
    ]

    case Endpoint.call(%{conn | req_headers: upgrade_headers}, []) do
      %{state: :upgraded} -> :upgraded
      %{halted: true, status: status} -> status
    end
  end

  # Host and port as Cowboy reports them: an IPv6 address keeps its brackets,
  # and a request without a Host header has an empty one.
  defp request(path, ""), do: %{conn(:get, "http://localhost" <> path) | host: ""}

  defp request(path, "[" <> _ = host) do
    conn = conn(:get, "http://" <> host <> path)
    %{conn | host: "[" <> conn.host <> "]"}
  end

  defp request(path, host), do: conn(:get, "http://" <> host <> path)
end
