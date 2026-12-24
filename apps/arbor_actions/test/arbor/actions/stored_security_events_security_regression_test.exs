defmodule Arbor.Actions.StoredSecurityEventsSecurityRegressionTest do
  @moduledoc """
  Security regression: a changed trust profile and a call that a person approved leave a
  record that can be read after a restart, and without the record neither takes effect.

  Until 2026-12-23 there was no store for such events. `trust_apply_profile` therefore
  refused every change, and of an approval nothing was left after a restart.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Arbor.Actions
  alias Arbor.Actions.ConfirmationTrackerFixture
  alias Arbor.Actions.Historian.{QueryEvents, TaintTrace}
  alias Arbor.Actions.Support.MockChannelSender
  alias Arbor.Actions.TaintEvents
  alias Arbor.Actions.Trust.ApplyProfile
  alias Arbor.AI.AcpSession.Handler
  alias Arbor.Comms.InteractionRouter
  alias Arbor.Contracts.Trust.Profile
  alias Arbor.Historian
  alias Arbor.Security
  alias Arbor.Trust

  @moduletag :database
  @moduletag :integration

  @message %{
    type: "comms_send_message",
    params: %{channel: :mock, to: "somebody@example.com", message: "the report"}
  }

  @tool "arbor://acp/tool/web_search"

  defmodule Repo do
    @moduledoc false
    use Ecto.Repo, otp_app: :arbor_actions, adapter: Ecto.Adapters.SQLite3
  end

  defmodule Operator do
    @behaviour Arbor.Security.Contracts.OperatorResolver

    @impl true
    def resolve_operator(_principal_id), do: {:ok, "operator_test"}
  end

  defmodule Consensus do
    def submit(_proposal, _opts \\ []), do: {:ok, "proposal_test"}
    def healthy?, do: true
  end

  defmodule Presence do
    def active_channels(_user_id), do: [:dashboard]
  end

  setup do
    for {name, child} <- [
          {Trust.EventStore, Trust.EventStore},
          {Trust.Store, Trust.Store},
          {Trust.Manager, {Trust.Manager, circuit_breaker: false, decay: false}},
          {Arbor.Comms.PubSub, {Phoenix.PubSub, name: Arbor.Comms.PubSub}},
          {Arbor.Comms.InteractionRegistry, Arbor.Comms.InteractionRegistry}
        ],
        Process.whereis(name) == nil,
        do: start_supervised!(child)

    ConfirmationTrackerFixture.ensure!()

    dir = Path.join(System.tmp_dir!(), "stored_events_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    key = Path.join(dir, "master.key")
    File.write!(key, :crypto.strong_rand_bytes(32))

    for {app, key, value} <- [
          {:arbor_actions, :channel_senders, %{mock: MockChannelSender}},
          {:arbor_ai, :presence_module, Presence},
          {:arbor_ai, :trust_policy_module, Trust.Policy},
          {:arbor_capabilities, :reflex_checking_enabled, false},
          {:arbor_capabilities, :capability_signing_required, false},
          {:arbor_capabilities, :strict_identity_mode, false},
          {:arbor_capabilities, :uri_registry_enforcement, false},
          {:arbor_capabilities, :consensus_escalation_enabled, true},
          {:arbor_capabilities, :consensus_module, Consensus},
          {:arbor_capabilities, :use_interaction_router_for_approval, true},
          {:arbor_capabilities, :interaction_router, InteractionRouter},
          {:arbor_capabilities, :operator_resolver, Operator},
          {:arbor_trust, :approval_guard_enabled, true},
          {:arbor_trust, :policy_enforcer_enabled, false},
          # What the product runs with, see config/config.exs and config/runtime.exs.
          {:arbor_trust, :observation, Arbor.Trust.Host.Observation},
          {:arbor_signals, :restricted_sink_module, Arbor.Historian.Host.RestrictedSink},
          {:arbor_historian, :audit_cipher, Arbor.Historian.Host.AuditCipher},
          {:arbor_historian, :durable_event_log_target,
           %{
             name: :stored_security_events,
             backend: Arbor.Persistence.EventLog.Ecto,
             opts: [repo: Repo]
           }},
          {:arbor_capabilities, :master_key_path, key}
        ],
        do: put_env(app, key, value)

    database = Path.join(dir, "events.sqlite3")
    start_repo(database)
    migrations = Application.app_dir(:arbor_persistence_sql, "priv/repo/migrations")
    _ = Ecto.Migrator.run(Repo, migrations, :up, all: true, log: false)

    agent_id = "agent_" <> Base.encode16(:crypto.strong_rand_bytes(32), case: :lower)
    {:ok, profile} = Profile.new(agent_id)
    :ok = Trust.Store.store_profile(%{profile | baseline: :ask, rules: %{}})

    for resource <- ["arbor://comms/send", @tool],
        do: {:ok, _} = Security.grant_fixture(principal: agent_id, resource: resource)

    on_exit(fn -> Security.TestCapabilityMutation.revoke_all(agent_id) end)

    {:ok, agent_id: agent_id, database: database}
  end

  test "security regression: both can be read after a restart", ctx do
    assert {:ok, _result} = apply_profile(ctx)
    assert {:ok, %{baseline: :allow}} = Trust.get_trust_profile(ctx.agent_id)

    request_id = approved_request(ctx)
    assert {:ok, %{status: :sent}} = execute_approved(ctx, request_id)
    assert_received {:mock_send, "somebody@example.com", "the report", _opts}

    stop_supervised!(Repo)
    start_repo(ctx.database)

    # The request stands there first, so a crash in between does not hide the change.
    assert [requested] = stored(ctx, :trust_profile_change_requested)
    assert [changed] = stored(ctx, :trust_profile_changed)
    assert DateTime.compare(requested.timestamp, changed.timestamp) == :lt

    for event <- [requested, changed] do
      assert %{"baseline" => "allow", "actor" => "agent_who_asks"} = event.data
      assert event.data["rules"] == %{"arbor://comms" => "ask"}
    end

    # One question and one answer, with the same ID, and the call counts as granted once.
    assert [%{data: %{"proposal_id" => ^request_id, "resource_uri" => "arbor://comms/send"}}] =
             stored(ctx, :authorization_pending)

    assert [%{data: %{"request_id" => ^request_id, "resource_uri" => "arbor://comms/send"}}] =
             stored(ctx, :approval_granted)

    assert [_used] = stored(ctx, :authorization_granted)
  end

  test "security regression: nothing is stored as granted before the person has answered", ctx do
    request_id = pending_request(ctx)
    assert [] = stored(ctx, :authorization_granted)
    assert [%{data: %{"proposal_id" => ^request_id}}] = stored(ctx, :authorization_pending)
  end

  test "security regression: an attempt without the right to it is stored", ctx do
    Security.TestCapabilityMutation.revoke_all(ctx.agent_id)

    assert [{@message, {:error, :unauthorized}}] =
             Actions.execute_batch([@message], agent_id: ctx.agent_id, context: %{})

    assert [%{data: %{"resource_uri" => "arbor://comms/send", "reason" => ":unauthorized"}}] =
             stored(ctx, :authorization_denied)
  end

  test "security regression: what a rule refuses by itself is stored", ctx do
    own = "arbor://historian/query/" <> Historian.agent_stream_id(ctx.agent_id)
    file = "arbor://fs/read/srv/notes/secret.txt"
    {:ok, profile} = Trust.get_trust_profile(ctx.agent_id)
    :ok = Trust.Store.store_profile(%{profile | rules: %{own => :block, file => :block}})

    # The rule for the agent's own events, below an address that it may use.
    assert {:error, :unauthorized} =
             Actions.authorize_and_execute(ctx.agent_id, QueryEvents, %{}, %{})

    assert [%{data: %{"resource_uri" => ^own, "reason" => ":policy_denied"}}] =
             stored(ctx, :authorization_denied)

    # The rule for a file that an action meets while it runs.
    assert {:error, {:unauthorized, :policy_denied}} =
             Actions.File.check_path_rules(ctx, "/srv/notes/secret.txt", :read)

    assert [%{data: %{"resource_uri" => ^file, "reason" => ":policy_denied"}}, _own] =
             stored(ctx, :authorization_denied)
  end

  test "security regression: the answers to a coding agent's questions are stored", ctx do
    assert "allow_once" = ask_as_coding_agent(ctx, :approved)
    assert "reject_once" = ask_as_coding_agent(ctx, :rejected)

    # Newest first.
    assert [refused, approved] = stored(ctx, :authorization_pending)
    assert %{"proposal_id" => refused_id} = refused.data
    assert %{"proposal_id" => approved_id, "resource_uri" => @tool} = approved.data

    assert [%{data: %{"request_id" => ^approved_id, "resource_uri" => @tool}}] =
             stored(ctx, :approval_granted)

    assert [%{data: %{"request_id" => ^refused_id, "decision" => "deny"}}] =
             stored(ctx, :approval_refused)
  end

  test "security regression: a coding agent may not use an approval without its record", ctx do
    stop_supervised!(Repo)

    log = capture_log(fn -> assert "reject_once" = ask_as_coding_agent(ctx, :approved) end)
    assert log =~ "security event not stored: security.approval_granted"
  end

  test "security regression: without the store neither takes effect", ctx do
    request_id = approved_request(ctx)
    {:ok, before} = Trust.get_trust_profile(ctx.agent_id)
    stop_supervised!(Repo)

    log =
      capture_log(fn ->
        assert {:error, message} = apply_profile(ctx)
        assert message =~ "was not changed"
        assert {:ok, ^before} = Trust.get_trust_profile(ctx.agent_id)

        assert {:error, :approval_not_recorded} = execute_approved(ctx, request_id)
        refute_received {:mock_send, _to, _message, _opts}
      end)

    assert log =~ "security event not stored: security.trust_profile_change_requested"
    assert log =~ "security event not stored: security.approval_granted"
    refute log =~ ctx.agent_id
  end

  test "security regression: whoever asks for taint is told where to find it", ctx do
    query = %{query_type: :summary, agent_id: ctx.agent_id}
    assert {:error, message} = TaintTrace.run(query, %{})
    assert message =~ "does not mean that there was none"

    :ok = TaintEvents.emit_taint_blocked(ApplyProfile, :baseline, :hostile, :control, ctx)

    # The two values that the message names.
    assert message =~ "category security and type taint_blocked"

    assert {:ok, %{events: [blocked]}} =
             QueryEvents.run(%{category: "security", type: "taint_blocked"}, %{})

    assert %{"agent_id" => agent_id, "taint_level" => "hostile"} = blocked.data
    assert agent_id == ctx.agent_id
  end

  test "a day, a time without a zone and a type that no module names are understood", ctx do
    :ok = TaintEvents.emit_taint_blocked(ApplyProfile, :baseline, :hostile, :control, ctx)
    query = %{category: "security", type: "taint_blocked"}
    tomorrow = Date.utc_today() |> Date.add(1) |> Date.to_iso8601()

    for {filter, count} <- [
          {%{from: Date.to_iso8601(Date.utc_today())}, 1},
          {%{to: tomorrow <> "T00:00:00"}, 1},
          {%{from: tomorrow}, 0},
          {%{type: "event_of_a_later_version"}, 0}
        ],
        do: assert({:ok, %{count: ^count}} = QueryEvents.run(Map.merge(query, filter), %{}))
  end

  defp apply_profile(ctx) do
    ApplyProfile.run(
      %{agent_id: ctx.agent_id, baseline: "allow", rules: %{"arbor://comms" => "ask"}},
      %{agent_id: "agent_who_asks"}
    )
  end

  defp approved_request(ctx) do
    request_id = pending_request(ctx)
    :ok = InteractionRouter.respond(request_id, :approved)
    request_id
  end

  defp pending_request(ctx) do
    assert [{@message, {:ok, :pending_approval, request_id}}] =
             Actions.execute_batch([@message], agent_id: ctx.agent_id, context: %{})

    request_id
  end

  # The path of a request that Claude Code or Codex sends before it uses a tool.
  defp ask_as_coding_agent(ctx, answer) do
    {:ok, state} =
      Handler.init(
        session_pid: self(),
        agent_id: ctx.agent_id,
        provider: :claude,
        permission_timeout_ms: 5_000
      )

    options = for kind <- ~w(allow_once reject_once), do: %{"optionId" => kind, "kind" => kind}
    spawn_link(fn -> answer_question(ctx.agent_id, answer) end)

    {:ok, %{"outcome" => %{"optionId" => option}}, _state} =
      Handler.handle_permission_request("s1", %{"tool_name" => "web_search"}, options, state)

    option
  end

  defp answer_question(agent_id, answer) do
    topic = Arbor.Contracts.Comms.Interaction.response_topic_for_agent(agent_id)
    question = Enum.find(InteractionRouter.pending(), &(&1.agent_id == agent_id))

    if question && Registry.lookup(Arbor.Comms.PubSub, topic) != [] do
      :ok = InteractionRouter.respond(question.request_id, answer)
    else
      Process.sleep(5)
      answer_question(agent_id, answer)
    end
  end

  defp execute_approved(ctx, request_id),
    do: Actions.execute_approved(@message, request_id, ctx.agent_id, %{})

  defp stored(ctx, type) do
    {:ok, events} = Historian.read_security_events(type: type, principal_id: ctx.agent_id)
    events
  end

  defp start_repo(database) do
    start_supervised!(
      {Repo,
       database: database,
       pool: DBConnection.ConnectionPool,
       pool_size: 1,
       journal_mode: :wal,
       log: false}
    )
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
