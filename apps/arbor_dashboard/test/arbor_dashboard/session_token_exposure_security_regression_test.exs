defmodule Arbor.Dashboard.SessionTokenExposureSecurityRegressionTest do
  # LiveView signs a page's session into the page itself, where anything that can
  # read the page can read it. The dashboard put the login's bearer token there,
  # within reach of every script on the page and in every saved copy of it.
  use ExUnit.Case, async: false

  import Phoenix.ConnTest, only: [get: 2]
  import Phoenix.LiveViewTest

  alias Arbor.Dashboard.ProjectConfig
  alias Arbor.Dashboard.TestBrowser
  alias Arbor.Security
  alias Arbor.Security.SessionToken

  @endpoint Arbor.Dashboard.Endpoint
  @moduletag :fast

  setup do
    subject = TestBrowser.start_stubbed_provider!()
    TestBrowser.start_pubsub!()

    login = TestBrowser.log_in()
    token = Plug.Conn.get_session(login, "session_token")
    page = TestBrowser.request(:get, "/events", login)
    assert is_binary(token) and page.status == 200

    %{login: login, page: page, subject: subject, token: token}
  end

  test "security regression: a page does not carry the session token", %{
    page: page,
    subject: subject,
    token: token
  } do
    session = page_session(page)

    # That the page names its user shows that this reads the right thing.
    assert session =~ subject
    refute session =~ token
    refute page.resp_body =~ token
  end

  test "security regression: a page opens no LiveView without its own user's cookie", %{
    page: page
  } do
    other = "human_somebody_else"
    {:ok, other_token} = SessionToken.generate(other)
    assert :ok = Security.verify_human_session(other, other_token)

    for cookie <- [%{}, %{"agent_id" => other, "session_token" => other_token}] do
      socket = Plug.Conn.put_private(page, :live_view_connect_info, %{session: cookie})
      assert {:error, {:redirect, %{to: "/auth/login"}}} = live(socket)
    end
  end

  test "a LiveView gets the token from the cookie and its events are accepted", %{
    page: page,
    token: token
  } do
    {_, socket} = TestBrowser.open_live_socket(page)
    assert socket.private.connect_info.session["session_token"] == token

    {:ok, view, _html} = live(page)
    assert render_click(view, "refresh") =~ "Events"
  end

  test "security regression: the login cookie is encrypted, and Secure when told it is on HTTPS",
       %{login: login, token: token} do
    refute readable_cookie(login) =~ token
    assert "samesite=lax" in cookie_attributes(login)
    refute "secure" in cookie_attributes(login)

    boot_with!(%{"ARBOR_DASHBOARD_SECURE_COOKIE" => "1"})

    assert "secure" in cookie_attributes(TestBrowser.log_in())
  end

  # The session that LiveView signed into the page, as anyone can decode it.
  defp page_session(page) do
    [signed] =
      page.resp_body
      |> Floki.parse_document!()
      |> Floki.attribute("[data-phx-main]", "data-phx-session")

    readable(signed)
  end

  defp readable_cookie(conn) do
    [cookie] = Map.values(conn.resp_cookies)
    readable(cookie.value)
  end

  # A signed value is its base64-encoded parts joined by dots.
  defp readable(signed) do
    signed
    |> String.split(".")
    |> Enum.map_join(&Base.url_decode64!(&1, padding: false))
  end

  defp cookie_attributes(conn) do
    [header] = Plug.Conn.get_resp_header(conn, "set-cookie")
    [_name_and_value | attributes] = String.split(header, "; ")
    Enum.map(attributes, &String.downcase/1)
  end

  # The session settings the project's own config files give the endpoint.
  defp boot_with!(variables) do
    running = Application.fetch_env!(:arbor_dashboard, @endpoint)
    on_exit(fn -> :ok = @endpoint.config_change([{@endpoint, running}], []) end)

    options =
      ProjectConfig.read(:dev, variables)[:arbor_dashboard][@endpoint][:session_options] || []

    changed = Keyword.put(running, :session_options, options)
    :ok = @endpoint.config_change([{@endpoint, changed}], [])
  end
end
