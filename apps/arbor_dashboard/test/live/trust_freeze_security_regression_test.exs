defmodule Arbor.Dashboard.Live.TrustFreezeSecurityRegressionTest do
  @moduledoc """
  A person freezes the trust of an agent on its page, and lifts the freeze there.

  The real security kernel decides who may. Only the login session is put together
  here.
  """
  use Arbor.Dashboard.ConnCase, async: false

  alias Arbor.Dashboard.TestBrowser
  alias Arbor.Security
  alias Arbor.Security.SessionToken
  alias Arbor.Signals.TestSupport.Runtime, as: SignalsRuntime
  alias Arbor.Trust

  @moduletag :fast
  @moduletag :security_regression

  setup do
    :ok = Security.TestBootstrap.start!()
    # The trust store subscribes to changes on other nodes.
    :ok = SignalsRuntime.restore_runtime_fixture()

    for {module, opts} <- [
          {Trust.EventStore, []},
          {Trust.Store, []},
          {Trust.Manager, [circuit_breaker: false, decay: false, event_store: true]}
        ],
        is_nil(Process.whereis(module)),
        do: start_supervised!({module, opts})

    put_env(:arbor_capabilities, :session_token_secret, "isolated-trust-freeze-session-secret")
    put_env(:arbor_capabilities, :session_token_module, SessionToken)

    person = TestBrowser.register_person!("trust-freezer")
    {:ok, token} = SessionToken.generate(person)

    agent = "agent_freeze_button_#{System.unique_integer([:positive])}"
    {:ok, _profile} = Trust.create_trust_profile(agent)

    %{agent: agent, person: person, conn: session(person, token)}
  end

  test "a person with the permission freezes the agent and lifts the freeze", ctx do
    allow!(ctx.person, "arbor://trust/write/#{ctx.agent}")
    view = open_agent(ctx.conn, ctx.agent)
    refute has_element?(view, "#trust-frozen")

    html = view |> element("[phx-click='trust-freeze:freeze']") |> render_click()
    assert html =~ "Frozen. The agent asks from now on."
    assert has_element?(view, "#trust-frozen", "frozen_by_person")

    assert {:ok, %{frozen: true, frozen_reason: :frozen_by_person}} =
             Trust.get_trust_profile(ctx.agent)

    html = view |> element("[phx-click='trust-freeze:lift']") |> render_click()
    assert html =~ "The freeze is lifted."
    refute has_element?(view, "#trust-frozen")
    assert {:ok, %{frozen: false}} = Trust.get_trust_profile(ctx.agent)
  end

  test "security regression guard: nobody else changes a freeze", ctx do
    # The right to change another agent is not the right to change this one.
    allow!(ctx.person, "arbor://trust/write/#{ctx.agent}_other")
    view = open_agent(ctx.conn, ctx.agent)

    assert render_click(view, "trust-freeze:freeze", %{}) =~ "Refused."
    assert {:ok, %{frozen: false}} = Trust.get_trust_profile(ctx.agent)

    :ok = Trust.freeze_trust(ctx.agent, :incident)
    view = open_agent(ctx.conn, ctx.agent)
    assert has_element?(view, "#trust-frozen", "incident")

    assert view |> element("[phx-click='trust-freeze:lift']") |> render_click() =~ "Refused."
    # An event cannot name another agent, either.
    allow!(ctx.person, "arbor://trust/write/#{ctx.agent}_other")
    render_click(view, "trust-freeze:lift", %{"id" => ctx.agent <> "_other"})
    assert {:ok, %{frozen: true}} = Trust.get_trust_profile(ctx.agent)
  end

  test "security regression guard: a login without a session proof changes nothing", ctx do
    allow!(ctx.person, "arbor://trust/write/#{ctx.agent}")
    view = open_agent(session(nil, nil), ctx.agent)

    assert render_click(view, "trust-freeze:freeze", %{}) =~ "Refused."
    assert {:ok, %{frozen: false}} = Trust.get_trust_profile(ctx.agent)
  end

  test "without a selected agent there is nothing to freeze", ctx do
    {:ok, view, _html} = live(ctx.conn, "/agents")
    render_click(view, "trust-freeze:freeze", %{})
    assert Process.alive?(view.pid)
  end

  defp open_agent(conn, agent) do
    {:ok, view, _html} = live(conn, "/agents")
    render_click(view, "select-agent", %{"id" => agent})
    view
  end

  defp allow!(person, resource) do
    {:ok, capability} = Security.grant_fixture(principal: person, resource: resource)
    on_exit(fn -> Security.revoke_fixture(capability.id) end)
  end

  defp session(person, token) do
    %{Phoenix.ConnTest.build_conn() | host: "localhost"}
    |> Plug.Test.init_test_session(%{
      "agent_id" => person,
      "session_token" => token,
      "local_dev_operator" => is_nil(person)
    })
  end

  defp put_env(app, key, value) do
    previous = Application.fetch_env(app, key)
    Application.put_env(app, key, value)

    on_exit(fn ->
      case previous do
        {:ok, old} -> Application.put_env(app, key, old)
        :error -> Application.delete_env(app, key)
      end
    end)
  end
end
