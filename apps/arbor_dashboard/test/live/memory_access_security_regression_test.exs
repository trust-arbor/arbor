defmodule Arbor.Dashboard.Live.MemoryAccessSecurityRegressionTest do
  # Whoever could log in could read every agent's memory: what it thinks, wants,
  # knows and believes about itself. That takes the permission
  # arbor://memory/read/<agent id>, a place on the operator's list of readers, or
  # being the operator of a development dashboard, who is the only person there.
  #
  # NOT async: changes the login settings and the list of readers.
  use Arbor.Dashboard.ConnCase, async: false

  alias Arbor.Contracts.Memory.Goal
  alias Arbor.Dashboard.{ChatState, OidcAuth, TestBrowser}
  alias Arbor.Memory
  alias Arbor.Memory.WorkingMemory
  alias Arbor.Security
  alias Arbor.Security.SessionToken

  @moduletag :fast

  # What opens each part of the memory page, and what there is to see in it.
  @sections [
    {"thoughts", :thought},
    {"concerns", :concern},
    {"curiosity", :curiosity},
    {"goals", :goal},
    {"proposals", :proposal},
    {"kg", :knowledge}
  ]
  @tabs [
    {"identity", :trait},
    {"goals", :goal},
    {"knowledge", :knowledge},
    {"preferences", :preference},
    {"proposals", :proposal},
    {"code", :code}
  ]

  # Whatever makes an open page load again.
  @loads [:refresh, :timer, :signal, :tab, :section]

  setup_all do
    :ok = Arbor.Security.TestBootstrap.start!()
    :ok = Arbor.Memory.TestBootstrap.start!()
    :ok
  end

  setup do
    keys = [
      {:arbor_capabilities, :oidc},
      {:arbor_capabilities, :session_token_secret},
      {:arbor_capabilities, :session_token_module},
      {:arbor_dashboard, :local_dev_operator},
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
      "isolated-memory-session-secret-32-bytes"
    )

    Application.put_env(:arbor_capabilities, :session_token_module, SessionToken)
    Application.put_env(:arbor_dashboard, :memory_readers, [])

    person = TestBrowser.register_person!("memory-visitor")
    %{person: person, conn: log_in(person)}
  end

  describe "the memory page, for a person without the permission" do
    test "security regression: shows nothing of an agent's memory in any part", %{conn: conn} do
      {agent, secrets} = agent_with_memory!()
      first = conn |> get("/memory/#{agent}") |> html_response(200)
      {:ok, view, html} = live(conn, "/memory/#{agent}")

      steps =
        [{"first request", first}, {"opening", html}] ++
          for({section, _} <- @sections, do: {"section #{section}", section(view, section)}) ++
          for({tab, _} <- @tabs, do: {"tab #{tab}", tab(view, tab)}) ++
          for(load <- @loads, do: {"#{load}", load(view, load)})

      assert for({step, page} <- steps, secret <- shown(page, secrets), do: {step, secret}) == []
    end

    test "security regression: does not tell whether the agent exists", %{conn: conn} do
      {agent, _secrets} = agent_with_memory!()
      unknown = "agent_never_made_#{System.unique_integer([:positive])}"

      assert text_of_page(conn, agent) == text_of_page(conn, unknown)
    end

    test "security regression: a grant for one agent opens no other", %{
      conn: conn,
      person: person
    } do
      {mine, my_secrets} = agent_with_memory!()
      {other, other_secrets} = agent_with_memory!()
      grant!(person, "arbor://memory/read/#{mine}")

      {:ok, view, _html} = live(conn, "/memory/#{mine}")
      assert shown(tab(view, "goals"), my_secrets) == [:goal]

      {:ok, view, _html} = live(conn, "/memory/#{other}")
      assert shown(tab(view, "goals"), other_secrets) == []
    end

    test "security regression: a grant that needs approval, or counts its uses, opens nothing", %{
      conn: conn,
      person: person
    } do
      for limit <- [
            [constraints: %{requires_approval: true}],
            [constraints: %{rate_limit: 100}],
            [max_uses: 100]
          ] do
        {agent, secrets} = agent_with_memory!()
        grant!(person, "arbor://memory/read/#{agent}", limit)

        {:ok, view, _html} = live(conn, "/memory/#{agent}")
        assert {limit, shown(tab(view, "goals"), secrets)} == {limit, []}
      end
    end

    test "security regression: the list of agents has only those whose memory they may read", %{
      conn: conn,
      person: person
    } do
      {mine, _} = agent_with_memory!()
      {other, _} = agent_with_memory!()
      ChatState.touch_agent(other)
      grant!(person, "arbor://memory/read/#{mine}")

      {:ok, view, html} = live(conn, "/memory")

      for page <- [html, render_click(view, "refresh")] do
        assert page =~ mine
        refute page =~ other
      end
    end

    test "says which permission is missing and what to put into .env", %{
      conn: conn,
      person: person
    } do
      for {path, agent} <- [
            {"/memory/agent_someone", "agent_someone"},
            {"/memory", "&lt;agent id&gt;"}
          ] do
        {:ok, _view, html} = live(conn, path)

        assert html =~ "arbor://memory/read/#{agent}"
        assert html =~ "ARBOR_DASHBOARD_MEMORY_READERS=#{person}"
      end
    end

    test "grants nothing by being looked at", %{conn: conn, person: person} do
      {agent, _secrets} = agent_with_memory!()
      held = Security.list_capabilities(person)

      {:ok, view, _html} = live(conn, "/memory/#{agent}")
      for load <- @loads, do: load(view, load)

      assert Security.list_capabilities(person) == held
    end
  end

  describe "the memory page, for a person with the permission" do
    for resource <- ["arbor://memory/read/<agent>", "arbor://memory/read/**", "arbor://**"] do
      test "#{resource} opens every part", %{conn: conn, person: person} do
        {agent, secrets} = agent_with_memory!()
        grant!(person, String.replace(unquote(resource), "<agent>", agent))
        {:ok, view, _html} = live(conn, "/memory/#{agent}")

        assert_every_part_readable(view, secrets)
      end
    end

    for load <- @loads do
      test "security regression: a permission that is gone empties the page at the next #{load}",
           %{conn: conn, person: person} do
        {agent, secrets} = agent_with_memory!()
        grant = grant!(person, "arbor://memory/read/#{agent}")
        {:ok, view, _html} = live(conn, "/memory/#{agent}")
        assert :thought in shown(section(view, "thoughts"), secrets)

        assert :ok = Security.revoke_fixture(grant.id)

        assert shown(load(view, unquote(load)), secrets) == []
        # Nor does the next step bring back what an earlier one had loaded.
        assert shown(section(view, "concerns"), secrets) == []
      end
    end
  end

  describe "the operator's list of readers" do
    test "opens every agent's memory to a person who holds no permission", %{
      conn: conn,
      person: person
    } do
      Application.put_env(:arbor_dashboard, :memory_readers, [person])
      {agent, secrets} = agent_with_memory!()
      {:ok, view, _html} = live(conn, "/memory/#{agent}")
      {:ok, _view, list} = live(conn, "/memory")

      assert_every_part_readable(view, secrets)
      assert list =~ agent
      assert {:ok, []} = Security.list_capabilities(person)
    end

    test "security regression: opens nothing to a person who is not on it", %{conn: conn} do
      Application.put_env(:arbor_dashboard, :memory_readers, [
        TestBrowser.person_id("somebody-else")
      ])

      {agent, secrets} = agent_with_memory!()
      {:ok, view, _html} = live(conn, "/memory/#{agent}")

      assert shown(tab(view, "goals"), secrets) == []
    end
  end

  describe "the operator of a development dashboard" do
    setup do
      Application.put_env(:arbor_capabilities, :oidc, [])
      Application.put_env(:arbor_dashboard, :local_dev_operator, true)
      :ok
    end

    test "reads every agent's memory" do
      {agent, secrets} = agent_with_memory!()
      {:ok, view, _html} = live(visitor(%{}), "/memory/#{agent}")

      assert_every_part_readable(view, secrets)
    end

    test "security regression: is not whoever brings its id, or an old marker, from elsewhere" do
      Application.put_env(:arbor_dashboard, :local_dev_operator, false)
      operator = OidcAuth.local_dev_operator_id()
      {agent, secrets} = agent_with_memory!()

      for session <- [
            %{"agent_id" => operator},
            %{"agent_id" => operator, "local_dev_operator" => true},
            %{"agent_id" => "human_other", "local_dev_operator" => true},
            %{}
          ] do
        {:ok, view, _html} = live(visitor(session), "/memory/#{agent}")
        assert {session, shown(tab(view, "goals"), secrets)} == {session, []}
      end
    end
  end

  describe "the agents page" do
    test "security regression: hides goals and thoughts from a person without the permission", %{
      conn: conn
    } do
      {agent, secrets} = agent_with_memory!()
      {:ok, view, _html} = live(conn, "/agents")

      html = render_click(view, "select-agent", %{"id" => agent})

      assert shown(html, secrets) == []
      # The rest of the panel stays, and says what is missing.
      assert html =~ "Agent: #{agent}"
      assert html =~ "arbor://memory/read/#{agent}"
    end

    test "shows them to a person with the permission", %{conn: conn, person: person} do
      {agent, secrets} = agent_with_memory!()
      grant!(person, "arbor://memory/read/#{agent}")
      {:ok, view, _html} = live(conn, "/agents")

      html = render_click(view, "select-agent", %{"id" => agent})

      assert shown(html, secrets) == [:goal, :thinking]
      refute html =~ "arbor://memory/read/#{agent}"
    end

    test "security regression: takes them away when the permission is gone", %{
      conn: conn,
      person: person
    } do
      {agent, secrets} = agent_with_memory!()
      grant = grant!(person, "arbor://memory/read/#{agent}")
      {:ok, view, _html} = live(conn, "/agents")
      assert shown(render_click(view, "select-agent", %{"id" => agent}), secrets) != []

      assert :ok = Security.revoke_fixture(grant.id)

      assert shown(deliver(view, :__signal_reload_tick__), secrets) == []
    end
  end

  # ── The memory page ────────────────────────────────────────────────

  defp section(view, section), do: render_click(view, "toggle-section", %{"section" => section})
  defp tab(view, tab), do: render_click(view, "change-tab", %{"tab" => tab})

  defp load(view, :refresh), do: render_click(view, "refresh")
  defp load(view, :timer), do: deliver(view, :refresh)
  # What a signal sets off after its half second of waiting.
  defp load(view, :signal), do: deliver(view, :__signal_reload_tick__)
  defp load(view, :tab), do: tab(view, "goals")
  defp load(view, :section), do: section(view, "goals")

  defp deliver(view, message) do
    send(view.pid, message)
    render(view)
  end

  defp assert_every_part_readable(view, secrets) do
    for {name, kind} <- @sections, do: assert(kind in shown(section(view, name), secrets), name)
    for {name, kind} <- @tabs, do: assert(kind in shown(tab(view, name), secrets), name)
  end

  # The kinds of memory that a page gives away.
  defp shown(page, secrets),
    do: for({kind, secret} <- Enum.sort(secrets), page =~ secret, do: kind)

  defp text_of_page(conn, agent) do
    conn
    |> get("/memory/#{agent}")
    |> html_response(200)
    |> Floki.parse_document!()
    |> Floki.text(sep: " ")
    |> String.replace(agent, "<agent>")
  end

  # ── What there is to read ──────────────────────────────────────────

  # An agent with something in every part of its memory, and how to recognise it.
  defp agent_with_memory! do
    n = System.unique_integer([:positive])
    agent = "agent_with_memory_#{n}"

    secrets =
      Map.new(
        [:thought, :concern, :curiosity, :goal, :proposal, :knowledge] ++
          [:trait, :preference, :code, :thinking],
        &{&1, "secret-#{&1}-#{n}"}
      )

    assert {:ok, _} = Memory.init_for_agent(agent)
    on_exit(fn -> Memory.cleanup_for_agent(agent) end)

    working_memory =
      agent
      |> WorkingMemory.new()
      |> WorkingMemory.add_thought(secrets.thought)
      |> WorkingMemory.add_concern(secrets.concern)
      |> WorkingMemory.add_curiosity(secrets.curiosity)

    assert :ok = Arbor.Memory.WorkingMemoryOps.save_working_memory(agent, working_memory)
    assert {:ok, _} = Memory.Goals.add_goal(agent, Goal.new(secrets.goal))

    assert {:ok, _} =
             Arbor.Memory.Proposals.create_proposal(agent, :goal, %{content: secrets.proposal})

    assert {:ok, _} =
             Arbor.Memory.KnowledgeOps.add_knowledge(agent, %{
               type: :fact,
               content: secrets.knowledge
             })

    assert {:ok, _} = Arbor.Memory.IdentityOps.add_insight(agent, secrets.trait, :trait)
    assert {:ok, _} = Arbor.Memory.ThinkingOps.record_thinking(agent, secrets.thinking)

    assert {:ok, _} =
             Memory.IdentityOps.adjust_preference(
               agent,
               :context_preference,
               {:style, secrets.preference}
             )

    assert {:ok, _} =
             Memory.Code.store_code(agent, %{
               code: secrets.code,
               language: "elixir",
               purpose: "test"
             })

    {agent, secrets}
  end

  # ── People ─────────────────────────────────────────────────────────

  defp log_in(person) do
    {:ok, token} = SessionToken.generate(person)

    visitor(%{"agent_id" => person, "session_token" => token, "local_dev_operator" => false})
  end

  defp visitor(session),
    do: Plug.Test.init_test_session(%{build_conn() | host: "localhost"}, session)

  defp grant!(person, resource, opts \\ []) do
    assert {:ok, grant} =
             Security.grant_fixture([principal: person, resource: resource] ++ opts)

    on_exit(fn -> Security.revoke_fixture(grant.id) end)
    grant
  end
end
