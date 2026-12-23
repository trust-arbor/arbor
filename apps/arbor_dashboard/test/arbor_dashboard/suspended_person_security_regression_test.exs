defmodule Arbor.Dashboard.SuspendedPersonSecurityRegressionTest do
  # A session token proves who logged in, for up to an hour. The dashboard asked
  # for nothing else, so a person who was suspended in the meantime kept every
  # page that checks no capability of its own, the agents' memory among them.
  #
  # NOT async: changes the global OIDC settings.
  use ExUnit.Case, async: false

  import Phoenix.ConnTest, only: [get: 2]
  import Phoenix.LiveViewTest

  alias Arbor.Dashboard.TestBrowser
  alias Arbor.Security.TestIdentityMutation

  @endpoint Arbor.Dashboard.Endpoint
  @moduletag :fast

  setup do
    subject = TestBrowser.start_stubbed_provider!()
    TestBrowser.start_pubsub!()

    login = TestBrowser.log_in()
    assert TestBrowser.request(:get, "/settings", login).status == 200

    %{subject: subject, login: login}
  end

  for change <- [:suspend, :revoke] do
    test "security regression: #{change} ends a dashboard session that is already open",
         %{subject: subject, login: login} do
      {:ok, view, _html} = live(TestBrowser.request(:get, "/settings", login))

      assert :ok = apply(TestIdentityMutation, unquote(change), [subject])

      assert {:error, {:redirect, %{to: "/auth/login"}}} = render_click(view, "any-event")

      page = TestBrowser.request(:get, "/settings", login)
      assert page.status == 302
      assert Plug.Conn.get_resp_header(page, "location") == ["/auth/login"]
    end
  end
end
