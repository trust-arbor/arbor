defmodule Arbor.Dashboard.LiveViewJoinSecurityRegressionTest do
  @moduledoc """
  Security regression: no dashboard page connects without the session check.

  `Arbor.Dashboard.Nav` checks the session in an `on_mount` hook of the
  router's `live_session`. LiveView runs those hooks only when it knows the
  route, and phoenix_live_view before 1.2.14 accepted a join that named none
  (CVE-2026-126334). Whoever still had a page's signed token could connect the
  page again after logout or expiry.

  The test sends the frame a browser sends, so it covers the LiveView version
  in `mix.lock` as well as our router.
  """
  use Arbor.Dashboard.ConnCase, async: false

  alias Arbor.Dashboard.TestBrowser
  alias Arbor.Security.SessionToken
  alias Phoenix.LiveView.Socket

  @moduletag :fast
  @moduletag :security_regression
  @subject TestBrowser.person_id("join-subject")

  setup do
    config = [
      {:arbor_capabilities, :oidc,
       [providers: [%{issuer: "https://login.example", client_id: "dashboard"}]]},
      {:arbor_capabilities, :session_token_secret, "isolated-dashboard-session-secret"},
      {:arbor_capabilities, :session_token_module, SessionToken},
      {:arbor_dashboard, :session_auth_api, Arbor.Security}
    ]

    previous = for {app, key, _value} <- config, do: {app, key, Application.fetch_env(app, key)}
    for {app, key, value} <- config, do: Application.put_env(app, key, value)

    on_exit(fn ->
      for {app, key, value} <- previous do
        case value do
          {:ok, value} -> Application.put_env(app, key, value)
          :error -> Application.delete_env(app, key)
        end
      end
    end)

    @subject = TestBrowser.register_person!("join-subject")
    :ok
  end

  test "security regression: a page joined without its route does not skip the session check",
       %{conn: conn} do
    page = open_page(conn, "/monitor")

    # While the session is valid the page connects the way a browser does it.
    assert %{"status" => "ok"} = join(page, %{"url" => page.url})

    # Session proofs made with the old secret stop verifying. The signed page
    # token does not depend on it, so the browser can still present that.
    Application.put_env(:arbor_capabilities, :session_token_secret, "rotated-test-secret")

    assert %{"status" => "error", "response" => %{"redirect" => %{"to" => "/auth/login"}}} =
             join(page, %{"url" => page.url})

    assert %{"status" => "error", "response" => response} = join(page, %{})
    refute Map.has_key?(response, "rendered")
  end

  defp open_page(conn, path) do
    {:ok, proof} = SessionToken.generate(@subject)

    cookie = %{
      "agent_id" => @subject,
      "user_display_name" => "Join test",
      "session_token" => proof
    }

    html = conn |> init_test_session(cookie) |> get(path) |> html_response(200)

    [tag] = Regex.run(~r/<div[^>]*data-phx-main[^>]*>/, html)

    %{
      cookie: cookie,
      id: attribute(tag, "id"),
      session: attribute(tag, "data-phx-session"),
      static: attribute(tag, "data-phx-static"),
      url: "http://www.example.com" <> path
    }
  end

  defp attribute(tag, name) do
    [_, value] = Regex.run(~r/ #{name}="([^"]+)"/, tag)
    value
  end

  # One browser connection: a fresh socket with the session cookie, and a
  # `phx_join` text frame.
  defp join(page, route_params) do
    {:ok, state} =
      Socket.connect(%{
        endpoint: @endpoint,
        transport: :websocket,
        options: [serializer: [{Phoenix.Socket.V2.JSONSerializer, "~> 2.0.0"}]],
        params: %{"vsn" => "2.0.0"},
        connect_info: %{session: page.cookie}
      })

    {:ok, state} = Socket.init(state)

    payload =
      Map.merge(
        %{"session" => page.session, "static" => page.static, "params" => %{"_mounts" => 0}},
        route_params
      )

    frame = Jason.encode!(["1", "1", "lv:" <> page.id, "phx_join", payload])

    {:reply, _status, {:text, reply}, _state} = Socket.handle_in({frame, opcode: :text}, state)

    [_join_ref, _ref, _topic, "phx_reply", reply] =
      reply |> IO.iodata_to_binary() |> Jason.decode!()

    reply
  end
end
