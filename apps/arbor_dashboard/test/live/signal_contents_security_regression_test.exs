defmodule Arbor.Dashboard.Live.SignalContentsSecurityRegressionTest do
  # Signals carry what an agent thinks, looks up, writes down and answers. The Signals
  # page showed them whole to whoever could log in, without the permission that the
  # memory page asks for.
  #
  # NOT async: changes the login settings and the signal settings.
  use Arbor.Dashboard.ConnCase, async: false

  alias Arbor.Dashboard.TestBrowser
  alias Arbor.Security
  alias Arbor.Security.SessionToken
  alias Arbor.Signals
  alias Arbor.Signals.Config.Testing, as: SignalsConfig
  alias Arbor.Signals.TestSupport.Runtime, as: SignalsRuntime

  @moduletag :fast
  @moduletag :integration

  # Signals that name their agent, by either kind of key, and signals that name none.
  @of_an_agent [
    {:memory, :thought_recorded, :thought_preview},
    {:agent, :heartbeat_complete, :agent_thinking},
    {:bridge, :intent, :intent},
    {:orchestrator, :stage_completed, "context_updates"}
  ]
  @of_nobody [
    {:action, :started, :params},
    {:agent, :chat_message, :content},
    # The page has a list of its own for these.
    {:comms, :message_failed, :reason}
  ]

  setup_all do
    :ok = Arbor.Security.TestBootstrap.start!()
    :ok
  end

  setup do
    keys = [
      {:arbor_capabilities, :oidc},
      {:arbor_capabilities, :session_token_secret},
      {:arbor_dashboard, :memory_readers}
    ]

    previous = Enum.map(keys, fn {app, key} -> {app, key, Application.fetch_env(app, key)} end)

    on_exit(fn ->
      Enum.each(previous, fn
        {app, key, {:ok, value}} -> Application.put_env(app, key, value)
        {app, key, :error} -> Application.delete_env(app, key)
      end)
    end)

    Application.put_env(:arbor_capabilities, :oidc,
      providers: [%{issuer: "https://login.example", client_id: "dashboard"}]
    )

    Application.put_env(
      :arbor_capabilities,
      :session_token_secret,
      "isolated-signals-session-secret-32-bytes"
    )

    Application.put_env(:arbor_dashboard, :memory_readers, [])

    SignalsConfig.isolate_namespace()
    SignalsConfig.put(:restricted_topics, [:security, :identity])
    :ok = SignalsRuntime.restore_runtime_fixture()

    n = System.unique_integer([:positive])
    person = TestBrowser.register_person!("signal-visitor-#{n}")
    {:ok, token} = SessionToken.generate(person)

    conn =
      Plug.Test.init_test_session(
        %{build_conn() | host: "localhost"},
        %{"agent_id" => person, "session_token" => token, "local_dev_operator" => false}
      )

    %{conn: conn, person: person, agent: "agent_#{n}"}
  end

  for {category, type, _field} = kind <- @of_an_agent ++ @of_nobody do
    @kind kind

    test "security regression: a person without the permission sees that #{category}.#{type} was sent, not what it says",
         %{conn: conn, agent: agent} do
      before = emit!(@kind, agent)
      {:ok, view, _html} = live(conn, "/signals")
      during = emit!(@kind, agent)
      settled!(view)
      live = render(view)
      render_click(view, "toggle-pause")
      paused = emit!(@kind, agent)
      settled!(view)
      sent = [before, during, paused]

      pages =
        [
          live,
          render_click(view, "toggle-pause"),
          render_click(view, "clear-filters"),
          render_click(view, "filter-select-all"),
          render_click(view, "filter-time", %{"range" => "hour"})
        ] ++ for(signal <- sent, do: open(view, signal))

      for page <- pages, do: refute(page =~ "whispered")
      for signal <- sent, do: assert(has_element?(view, "#signals-#{signal.id}"))
    end
  end

  test "security regression: a step of a real pipeline does not show what it wrote", %{conn: conn} do
    directory = Path.join(System.tmp_dir!(), "signal-contents-#{System.unique_integer()}")
    on_exit(fn -> File.rm_rf!(directory) end)

    # The step with which a conversation's pipeline ends.
    assert {:ok, _result} =
             Arbor.Orchestrator.run(
               """
               digraph Answer {
                 start [shape=Mdiamond]
                 format [type="transform", transform="identity", source_key="last_response", output_key="session.response"]
                 done [shape=Msquare]
                 start -> format -> done
               }
               """,
               initial_values: %{"last_response" => "whispered"},
               logs_root: directory
             )

    assert {:ok, signals} = Signals.query(category: :orchestrator, type: :stage_completed)
    assert [_ | _] = steps = Enum.filter(signals, &(inspect(&1.data) =~ "whispered"))

    {:ok, view, html} = live(conn, "/signals")

    for page <- [html | for(step <- steps, do: open(view, step))], do: refute(page =~ "whispered")
  end

  test "the permission for an agent opens the signals that name it", %{
    conn: conn,
    person: person,
    agent: agent
  } do
    grant!(person, "arbor://memory/read/#{agent}")
    {:ok, view, _html} = live(conn, "/signals")

    own = for kind <- @of_an_agent, do: emit!(kind, agent)
    # An id that only begins like the permitted one, and signals that name no agent.
    foreign = for kind <- @of_an_agent, do: emit!(kind, agent <> "1")
    nameless = for kind <- @of_nobody, do: emit!(kind, agent)
    settled!(view)

    for signal <- own, part <- parts(view, signal), do: assert(part =~ "whispered")

    for signal <- foreign ++ nameless,
        part <- parts(view, signal),
        do: refute(part =~ "whispered")
  end

  test "who may read every agent's memory reads every signal", %{
    conn: conn,
    person: person,
    agent: agent
  } do
    odd = emit!(hd(@of_an_agent), "no valid/agent id")
    signals = [odd | for(kind <- @of_an_agent ++ @of_nobody, do: emit!(kind, agent))]
    {:ok, view, _html} = live(conn, "/signals")
    for signal <- signals, do: refute(open(view, signal) =~ "whispered")

    grant = grant!(person, "arbor://memory/read/**")
    for signal <- signals, do: assert(open(view, signal) =~ "whispered")
    assert :ok = Security.revoke_fixture(grant.id)
    for signal <- signals, do: refute(open(view, signal) =~ "whispered")

    Application.put_env(:arbor_dashboard, :memory_readers, [person])
    for signal <- signals, do: assert(open(view, signal) =~ "whispered")
  end

  test "security regression: a permission lost during a pause counts when the page goes on", %{
    conn: conn,
    person: person,
    agent: agent
  } do
    grant = grant!(person, "arbor://memory/read/#{agent}")
    {:ok, view, _html} = live(conn, "/signals")
    render_click(view, "toggle-pause")
    signal = emit!(hd(@of_an_agent), agent)
    settled!(view)

    assert :ok = Security.revoke_fixture(grant.id)

    refute render_click(view, "toggle-pause") =~ "whispered"
    assert has_element?(view, "#signals-#{signal.id}")
  end

  test "security regression: a permission that is gone hides new signals from the next refresh on",
       %{conn: conn, person: person, agent: agent} do
    grant = grant!(person, "arbor://memory/read/#{agent}")
    {:ok, view, _html} = live(conn, "/signals")
    before = emit!(hd(@of_an_agent), agent)
    settled!(view)
    assert has_element?(view, "#signals-#{before.id}", "whispered")

    assert :ok = Security.revoke_fixture(grant.id)
    send(view.pid, :refresh_stats)
    signal = emit!(hd(@of_an_agent), agent)
    settled!(view)

    for part <- parts(view, signal), do: refute(part =~ "whispered")
  end

  test "signals can be filtered by agent without the permission", %{conn: conn, agent: agent} do
    signal = emit!(hd(@of_an_agent), agent)
    other = emit!(hd(@of_an_agent), "agent_somebody_else")
    {:ok, view, _html} = live(conn, "/signals")

    render_click(view, "filter-agent", %{"agent" => agent})

    assert has_element?(view, "#signals-#{signal.id}")
    refute has_element?(view, "#signals-#{other.id}")
  end

  # The whole page with the details of a signal open.
  defp open(view, signal), do: render_click(view, "select-signal", %{"id" => signal.id})

  # What the page says about one signal: its line in the list, and its details.
  defp parts(view, signal) do
    open(view, signal)
    for part <- ["#signals-#{signal.id}", "#signal-detail"], do: view |> element(part) |> render()
  end

  defp emit!({category, type, field} = kind, agent) do
    said = %{field => %{text: "whispered"}}
    key = if is_binary(field), do: "agent_id", else: :agent_id
    data = if kind in @of_nobody, do: said, else: Map.put(said, key, agent)
    send!(category, type, data, %{note: "whispered"})
  end

  defp send!(category, type, data, metadata) do
    correlation = "signal_contents_#{System.unique_integer([:positive, :monotonic])}"

    assert :ok =
             Signals.emit(category, type, data,
               metadata: metadata,
               correlation_id: correlation,
               scope: :local,
               async: false
             )

    assert {:ok, [signal]} = Signals.query(correlation_id: correlation)
    signal
  end

  # A signal reaches the page through the bus. One sent after it tells when it has.
  defp settled!(view) do
    marker = send!(:checkpoint, :saved, %{}, %{})

    Enum.any?(1..300, fn _ ->
      Process.sleep(10)
      %{assigns: assigns} = :sys.get_state(view.pid).socket

      Enum.any?(assigns.buffered_signals, &(&1.id == marker.id)) or
        has_element?(view, "#signals-#{marker.id}")
    end) || flunk("the signal did not reach the page")
  end

  defp grant!(person, resource) do
    assert {:ok, grant} = Security.grant_fixture(principal: person, resource: resource)
    on_exit(fn -> Security.revoke_fixture(grant.id) end)
    grant
  end
end
