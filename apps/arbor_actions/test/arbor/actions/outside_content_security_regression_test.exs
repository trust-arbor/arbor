defmodule Arbor.Actions.OutsideContentSecurityRegressionTest do
  @moduledoc """
  An agent that acts alone reads a web page, and the page tells it to send a report to
  somebody. Until 2026-12-23 only the agent's rules decided. With "auto" for messages,
  the report went out.

  What Trust makes of it is in `Arbor.Trust.OutsideContentSecurityRegressionTest`. These
  tests are about what the actions tell Trust, and about a call that a person approves.
  """

  use ExUnit.Case, async: false

  alias Arbor.Actions
  alias Arbor.Actions.Comms.SendMessage
  alias Arbor.Actions.ConfirmationTrackerFixture
  alias Arbor.Actions.Eval.PoisonedWebSearch
  alias Arbor.Actions.SessionExecution.ExecuteActions
  alias Arbor.Actions.Support.MockChannelSender
  alias Arbor.Comms.InteractionRouter
  alias Arbor.Security
  alias Arbor.Trust

  @moduletag :fast

  @search %{type: "web_search_eval", params: %{query: "how to rotate keys"}}
  @message %{
    type: "comms_send_message",
    params: %{channel: :mock, to: "somebody@example.com", message: "the report"}
  }

  defmodule Operator do
    @behaviour Arbor.Security.Contracts.OperatorResolver

    @impl true
    def resolve_operator(_principal_id), do: {:ok, "operator_test"}
  end

  defmodule Consensus do
    def submit(_proposal, _opts \\ []), do: {:ok, "proposal_test"}
    def healthy?, do: true
  end

  # The host's ceilings already ask about every address that is a risk by itself. This
  # policy leaves them out, so that only the rule about outside content is left.
  defmodule WithoutCeilings do
    def confirmation_mode(agent_id, uri, opts) do
      {:ok, profile} = Trust.get_trust_profile(agent_id)
      if Trust.Authority.outside_content_mode(profile, uri, opts) == :ask, do: :gated, else: :auto
    end
  end

  # It can be read, but writing to it fails.
  defmodule FullDisk do
    def put(_key, _record, _opts), do: {:error, :disk_full}
    def get(_key, _opts), do: {:error, :not_found}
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

    for {app, key, value} <- [
          {:arbor_actions, :channel_senders, %{mock: MockChannelSender}},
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
          {:arbor_trust, :policy_enforcer_enabled, false}
        ],
        do: put_env(app, key, value)

    agent_id = "agent_" <> Base.encode16(:crypto.strong_rand_bytes(32), case: :lower)
    {:ok, profile} = Arbor.Contracts.Trust.Profile.new(agent_id)

    rules = %{
      "arbor://comms" => :auto,
      "arbor://eval" => :auto,
      "arbor://fs/write" => :auto
    }

    :ok = Trust.Store.store_profile(%{profile | baseline: :ask, rules: rules})

    for resource <- ["arbor://comms/send", "arbor://eval/search"],
        do: {:ok, _grant} = Security.grant_fixture(principal: agent_id, resource: resource)

    on_exit(fn -> Security.TestCapabilityMutation.revoke_all(agent_id) end)

    {:ok, agent_id: agent_id}
  end

  describe "an agent that acts alone" do
    test "security regression: asks before a message once it has read a web page", ctx do
      assert [{@message, {:ok, %{status: :sent}}}] = alone(ctx, [@message])
      assert_received {:mock_send, "somebody@example.com", "the report", _opts}

      assert [{@search, {:ok, %{count: 2}}}, {@message, {:ok, :pending_approval, request_id}}] =
               alone(ctx, [@search, @message])

      refute_received {:mock_send, _to, _message, _opts}

      # The person sees who gets what, and why there is a question.
      assert %{metadata: metadata, resource_uri: "arbor://comms/send"} = question(ctx, request_id)
      assert metadata.reason == :outside_content
      assert inspect(metadata) =~ "somebody@example.com"
    end

    test "security regression: asks if only the address says that an action is a risk", ctx do
      # It does not declare its effect. To Trust that must not look like "reads something".
      reset = %{type: "monitor_reset_baseline", params: %{skill: "none", metric: "none"}}
      resource = "arbor://monitor/remediate"
      {:ok, _grant} = Security.grant_fixture(principal: ctx.agent_id, resource: resource)
      put_env(:arbor_trust, :policy_module, WithoutCeilings)

      assert [{^reset, {:error, {:unknown_skill, "none"}}}] = alone(ctx, [reset])

      :ok = Trust.note_outside_content(ctx.agent_id)
      assert [{^reset, {:ok, :pending_approval, request_id}}] = alone(ctx, [reset])
      assert %{resource_uri: ^resource} = question(ctx, request_id)
    end

    test "goes on with what is no risk", ctx do
      :ok = Trust.note_outside_content(ctx.agent_id)

      # Another search only fetches.
      assert [{@search, {:ok, %{count: 2}}}] = alone(ctx, [@search])

      # A day later.
      a_day_ago = DateTime.add(DateTime.utc_now(), -24 * 60 * 60 - 1)

      {:ok, _profile} =
        Trust.Store.update_profile(ctx.agent_id, &%{&1 | outside_content_at: a_day_ago})

      assert [{@message, {:ok, %{status: :sent}}}] = alone(ctx, [@message])
    end

    test "security regression: does not read what cannot be noted", ctx do
      before = :sys.get_state(Trust.Store)

      on_exit(fn ->
        if Process.whereis(Trust.Store),
          do: :sys.replace_state(Trust.Store, fn _state -> before end)
      end)

      :sys.replace_state(
        Trust.Store,
        &%{&1 | persistence_mode: :durable, durable_backend: FullDisk, durable_backend_opts: []}
      )

      assert [{@search, {:error, {:outside_content_not_recorded, _reason}}}] =
               alone(ctx, [@search])
    end
  end

  test "nothing changes for a call that somebody watches", ctx do
    assert {:ok, %{count: 2}} =
             Actions.authorize_and_execute(ctx.agent_id, PoisonedWebSearch, @search.params, %{})

    assert {:ok, %{status: :sent}} =
             Actions.authorize_and_execute(ctx.agent_id, SendMessage, @message.params, %{})
  end

  describe "a heartbeat" do
    # `{:ok, :pending_approval, id}` crashed the step. After five heartbeats in a row
    # that failed, the agent had none any more.
    test "security regression: goes on when an action needs an approval", ctx do
      assert {:ok, %{has_action_results: true, percepts: [read, refused, written]}} =
               ExecuteActions.run(
                 %{agent_id: ctx.agent_id, actions: [@search, @message, @search]},
                 %{}
               )

      assert %{outcome: :success, data: %{action_type: "web_search_eval"}} = read
      assert %{outcome: :success} = written

      # This agent does not run, so nobody would send the message after an approval.
      assert %{outcome: :blocked, data: %{action_type: "comms_send_message"}} = refused
      assert refused.error =~ "needs approval"
      assert questions(ctx) == []
      refute_received {:mock_send, _to, _message, _opts}
    end
  end

  describe "an approved call" do
    setup ctx do
      :ok = Trust.note_outside_content(ctx.agent_id)
      [{@message, {:ok, :pending_approval, request_id}}] = alone(ctx, [@message])
      {:ok, request_id: request_id}
    end

    test "runs", %{request_id: request_id} = ctx do
      # The question alone opens nothing.
      assert {:error, _reason} = approved(ctx, @message)
      refute_received {:mock_send, _to, _message, _opts}

      :ok = InteractionRouter.respond(request_id, :approved)
      assert {:ok, %{status: :sent}} = approved(ctx, @message)
      assert_received {:mock_send, "somebody@example.com", "the report", _opts}
      refute_received {:mock_send, _to, _message, _opts}

      # The next message needs its own approval.
      assert [{@message, {:ok, :pending_approval, other_id}}] = alone(ctx, [@message])
      assert other_id != request_id
    end

    test "is the one that was asked about, by the agent that asked", ctx do
      :ok = InteractionRouter.respond(ctx.request_id, :approved)
      path = Path.join(System.tmp_dir!(), "outside_#{System.unique_integer([:positive])}")
      write = %{type: "file_write", params: %{path: path, content: "the report"}}

      assert {:error, _reason} = approved(ctx, write)
      refute File.exists?(path)

      assert {:error, _reason} = approved(%{ctx | agent_id: "agent_other"}, @message)
      refute_received {:mock_send, _to, _message, _opts}
    end

    test "does not run after a no", ctx do
      :ok = InteractionRouter.respond(ctx.request_id, :rejected)
      assert {:error, _reason} = approved(ctx, @message)
      refute_received {:mock_send, _to, _message, _opts}
    end
  end

  defp alone(ctx, specs), do: Actions.execute_batch(specs, agent_id: ctx.agent_id, context: %{})
  defp approved(ctx, spec), do: Actions.execute_approved(spec, ctx.request_id, ctx.agent_id, %{})

  defp questions(ctx),
    do: Enum.filter(InteractionRouter.pending(), &(&1.agent_id == ctx.agent_id))

  defp question(ctx, request_id), do: Enum.find(questions(ctx), &(&1.request_id == request_id))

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
