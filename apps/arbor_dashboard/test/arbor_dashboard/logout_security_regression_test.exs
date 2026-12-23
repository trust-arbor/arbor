defmodule Arbor.Dashboard.LogoutSecurityRegressionTest do
  # Logout used to drop the browser's cookie and nothing else. The bearer token
  # inside it stayed valid for up to an hour, for anyone holding a copy, and
  # every LiveView already open kept passing its per-event check.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog
  import Phoenix.ConnTest, only: [get: 2]
  import Phoenix.LiveViewTest

  alias Arbor.Dashboard.TestBrowser
  alias Arbor.Security
  alias Phoenix.Socket.Broadcast

  @endpoint Arbor.Dashboard.Endpoint
  @moduletag :fast

  defmodule UnavailableSecurity do
    defdelegate verify_human_session(principal, token), to: Security
    defdelegate identity_active?(principal), to: Security
    def revoke_human_session(_principal, _token), do: raise("registry down")
  end

  setup do
    %{subject: TestBrowser.start_stubbed_provider!()}
  end

  for method <- [:get, :delete] do
    test "security regression: #{method} /auth/logout ends the session behind the cookie",
         %{subject: subject} do
      TestBrowser.start_pubsub!()
      login = TestBrowser.log_in()
      token = Plug.Conn.get_session(login, "session_token")

      assert :ok = Security.verify_human_session(subject, token)
      assert TestBrowser.request(:get, "/settings", login).status == 200

      logout = TestBrowser.request(unquote(method), "/auth/logout", login)

      assert logout.status == 302
      assert_sent_to_login(TestBrowser.request(:get, "/settings", logout))

      assert {:error, :unauthorized} = Security.verify_human_session(subject, token)
      # The cookie as it was before logout, replayed by whoever copied it.
      assert_sent_to_login(TestBrowser.request(:get, "/settings", login))
    end
  end

  test "security regression: a LiveView left open is refused on its next event after logout" do
    TestBrowser.start_pubsub!()
    login = TestBrowser.log_in()
    {:ok, view, _html} = live(TestBrowser.request(:get, "/settings", login))

    TestBrowser.request(:delete, "/auth/logout", login)

    assert {:error, {:redirect, %{to: "/auth/login"}}} = render_click(view, "any-event")
  end

  test "security regression: logout closes that browser's LiveView sockets and no other" do
    TestBrowser.start_pubsub!()
    page = TestBrowser.request(:get, "/settings", TestBrowser.log_in())
    other_browser = TestBrowser.request(:get, "/settings", TestBrowser.log_in())

    {_, %{id: topic}} = live_socket = TestBrowser.open_live_socket(page)
    {_, %{id: other_topic}} = TestBrowser.open_live_socket(other_browser)

    assert is_binary(topic) and is_binary(other_topic) and topic != other_topic

    TestBrowser.request(:delete, "/auth/logout", page)

    assert_receive %Broadcast{topic: ^topic, event: "disconnect"} = message

    assert {:stop, {:shutdown, :disconnected}, _state} =
             Phoenix.LiveView.Socket.handle_info(message, live_socket)

    refute_received %Broadcast{topic: ^other_topic}
    assert TestBrowser.request(:get, "/settings", other_browser).status == 200
  end

  # A tab whose token expired logs in again by itself, which replaces the cookie
  # under the tabs that are still open. Logout has to reach those as well.
  test "security regression: logout closes tabs opened before a second login in that browser" do
    TestBrowser.start_pubsub!()
    first_page = TestBrowser.request(:get, "/settings", TestBrowser.log_in())
    {_, %{id: topic}} = TestBrowser.open_live_socket(first_page)
    assert is_binary(topic)

    second_login = TestBrowser.log_in(first_page)
    TestBrowser.request(:delete, "/auth/logout", second_login)

    assert_receive %Broadcast{topic: ^topic, event: "disconnect"}
  end

  # No PubSub in this one, so closing the LiveViews fails as well.
  test "security regression: a logout that cannot end the session says so and drops the cookie",
       %{subject: subject} do
    login = TestBrowser.log_in()
    token = Plug.Conn.get_session(login, "session_token")
    Application.put_env(:arbor_dashboard, :session_auth_api, UnavailableSecurity)

    log =
      capture_log(fn ->
        logout = TestBrowser.request(:delete, "/auth/logout", login)

        assert logout.status == 302
        assert_sent_to_login(TestBrowser.request(:get, "/settings", logout))
      end)

    assert log =~ "session token was not revoked"
    refute log =~ token
    assert :ok = Security.verify_human_session(subject, token)
  end

  defp assert_sent_to_login(conn) do
    assert conn.status == 302
    assert Plug.Conn.get_resp_header(conn, "location") == ["/auth/login"]
  end
end
