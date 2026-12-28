defmodule Arbor.Agent.Executor.ApprovedHeartbeatActionTest do
  @moduledoc """
  A heartbeat goes on while a person is asked about one of its actions. The agent's
  Executor waits for the answer and has the action run once.

  Real here are the heartbeat step, the Executor, Trust, the security kernel with the
  checks of production, and what asks the person: a consensus request, as in production,
  or an interaction, as in dev. Not real are the mail and the person who answers.
  """

  use ExUnit.Case, async: false

  alias Arbor.Actions.SessionExecution
  alias Arbor.Actions.SessionExecution.ExecuteActions
  alias Arbor.Agent.{Executor, Orchestration}
  alias Arbor.Agent.Test.TrustTopology
  alias Arbor.Contracts.Security.{AuthContext, SignedRequest}
  alias Arbor.Security
  alias Arbor.Trust

  @moduletag :integration

  @message %{
    "type" => "comms_send_message",
    "params" => %{"channel" => "mail", "to" => "somebody@example.com", "message" => "report 1"}
  }

  defmodule Operator do
    @behaviour Arbor.Security.Contracts.OperatorResolver

    @impl true
    def resolve_operator(_principal_id) do
      Process.get(:before_question, fn -> :ok end).()
      {:ok, "human_operator"}
    end
  end

  defmodule Outbox do
    def format_for_channel(message), do: message

    def send_message(to, message, _opts) do
      send(Arbor.Agent.Executor.ApprovedHeartbeatActionTest, {:sent, to, message})
      :ok
    end
  end

  setup do
    Process.register(self(), __MODULE__)
    TrustTopology.ensure_owned!()

    for {name, child} <- [
          {Trust.ConfirmationTracker, {Trust.ConfirmationTracker, test_isolated_owner: true}},
          {Arbor.Comms.PubSub, {Phoenix.PubSub, name: Arbor.Comms.PubSub}},
          {Arbor.Comms.InteractionRegistry, Arbor.Comms.InteractionRegistry},
          {Arbor.Consensus.TopicRegistry, Arbor.Consensus.TopicRegistry},
          {Arbor.Consensus.EventStore, Arbor.Consensus.EventStore},
          {Arbor.Consensus.Coordinator, Arbor.Consensus.Coordinator}
        ],
        Process.whereis(name) == nil,
        do: start_supervised!(child)

    for {app, key, value} <- [
          {:arbor_actions, :channel_senders, %{"mail" => Outbox}},
          {:arbor_capabilities, :identity_verification, true},
          {:arbor_capabilities, :strict_identity_mode, true},
          {:arbor_capabilities, :capability_signing_required, true},
          {:arbor_capabilities, :uri_registry_enforcement, true},
          {:arbor_capabilities, :egress_gate_enforcing, true},
          {:arbor_capabilities, :consensus_escalation_enabled, true},
          {:arbor_capabilities, :consensus_module, Arbor.Consensus},
          {:arbor_capabilities, :operator_resolver, Operator},
          {:arbor_consensus, :llm_topic_classification_enabled, false},
          {:arbor_trust, :approval_evidence_provider, Arbor.Agent.ApprovalEvidence},
          {:arbor_trust, :approval_guard_enabled, true},
          {:arbor_trust, :policy_enforcer_enabled, false}
        ],
        do: put_env(app, key, value)

    [identity, operator] =
      for _n <- 1..2 do
        {:ok, identity} = Security.generate_identity()
        :ok = Security.register_identity_fixture(identity)
        identity
      end

    agent_id = identity.agent_id

    {:ok, profile} = Arbor.Contracts.Trust.Profile.new(agent_id)
    :ok = Trust.Store.store_profile(%{profile | baseline: :ask})

    for {principal, resource} <- [
          {agent_id, "arbor://comms/send"},
          {operator.agent_id, "arbor://approval/answer/#{agent_id}"}
        ],
        do: {:ok, _grant} = Security.grant_fixture(principal: principal, resource: resource)

    {:ok, _pid} = Executor.start(agent_id)

    on_exit(fn ->
      Executor.stop(agent_id)
      Trust.Store.delete_profile(agent_id)

      for id <- [agent_id, operator.agent_id] do
        Security.TestCapabilityMutation.revoke_all(id)
        Security.deregister_identity_fixture(id)
      end
    end)

    {:ok, agent_id: agent_id, operator_id: operator.agent_id, context: verified_context(identity)}
  end

  for source <- [:interaction, :consensus] do
    describe "a person is asked by #{source}" do
      setup do
        put_env(
          :arbor_capabilities,
          :use_interaction_router_for_approval,
          unquote(source) == :interaction
        )
      end

      test "an approved action runs once", ctx do
        assert [%{outcome: :partial, data: %{status: :awaiting_approval}} = waiting] =
                 heartbeat(ctx, [@message])

        assert waiting.error =~ "Do not request it again"
        assert [%{source: unquote(source)} = question] = questions(ctx)

        # A model that forgets gets the same answer, and nobody is asked again.
        reworded = Map.update!(@message, "params", &Map.new(&1, fn {k, v} -> {to_atom(k), v} end))
        assert [%{outcome: :partial}] = heartbeat(ctx, [reworded])
        assert questions(ctx) == [question]
        refute_received {:sent, _to, _message}

        assert :ok = answer(ctx, question, :approve)
        assert_receive {:sent, "somebody@example.com", "report 1"}, 5_000
        finished(ctx)
        refute_received {:sent, _to, _message}

        assert %{outcome: :success, data: data} = last_percept(ctx)
        assert %{"action_type" => "comms_send_message", "approval_id" => id} = stringify(data)
        assert id == question.id and id == waiting.data.approval_id

        # The approval was for that one message.
        assert [%{outcome: :partial}] = heartbeat(ctx, [@message])
        assert [%{id: other_id}] = questions(ctx)
        assert other_id != question.id
      end

      test "a refused one does not run", ctx do
        heartbeat(ctx, [@message])
        [question] = questions(ctx)
        assert :ok = answer(ctx, question, :deny, "wrong person")

        finished(ctx)
        refute_received {:sent, _to, _message}

        assert %{outcome: :blocked, error: "A person refused it: wrong person"} =
                 last_percept(ctx)
      end

      test "an answer after the time is up changes nothing", ctx do
        assert [{@message, {:ok, :pending_approval, id}}] =
                 Arbor.Actions.execute_batch([@message],
                   agent_id: ctx.agent_id,
                   context: ctx.context
                 )

        assert [%{id: ^id} = question] = questions(ctx)

        assert :ok =
                 SessionExecution.finish_when_answered(
                   @message,
                   id,
                   ctx.agent_id,
                   ctx.context,
                   20
                 )

        assert %{outcome: :blocked, error: error} = last_percept(ctx)
        assert error =~ "nobody answered in time"
        assert questions(ctx) == []
        assert {:error, _reason} = answer(ctx, question, :approve)
        refute_received {:sent, _to, _message}
      end

      test "lets nothing wait longer than the agent runs", ctx do
        heartbeat(ctx, [@message])
        [question] = questions(ctx)

        :ok = Executor.stop(ctx.agent_id)
        answer(ctx, question, :approve)
        refute_receive {:sent, _to, _message}, 300
      end

      test "holds five calls, and nobody is asked about the sixth", ctx do
        messages = for n <- 1..6, do: put_in(@message, ["params", "message"], "report #{n}")
        percepts = heartbeat(ctx, messages)

        assert Enum.map(percepts, & &1.outcome) == List.duplicate(:partial, 5) ++ [:blocked]
        assert List.last(percepts).error =~ "too many other calls"
        assert length(questions(ctx)) == 5
      end
    end
  end

  test "what an answer led to is newer than the waiting for it", ctx do
    put_env(:arbor_capabilities, :use_interaction_router_for_approval, true)

    # The person approves the first action while the heartbeat is still at the second.
    Process.put(:before_question, fn ->
      with [question] <- questions(ctx) do
        assert :ok = answer(ctx, question, :approve)
        finished(ctx)
      end
    end)

    second = put_in(@message, ["params", "message"], "report 2")
    assert [%{outcome: :partial}, %{outcome: :partial}] = heartbeat(ctx, [@message, second])
    assert_received {:sent, "somebody@example.com", "report 1"}

    percepts = Arbor.Memory.Intents.recent_percepts(ctx.agent_id, limit: 3)
    assert [:partial, :success, :partial] = Enum.map(percepts, & &1.outcome)

    assert [other, first, first] = Enum.map(percepts, &stringify(&1.data)["approval_id"])
    assert other != first
  end

  test "the Executor survives a call that crashes", ctx do
    crash = fn -> Process.exit(self(), :kill) end
    :ok = Executor.run_in_background(ctx.agent_id, :crash, crash)
    finished(ctx)
    assert {:ok, %{status: :running}} = Executor.status(ctx.agent_id)
  end

  # What the heartbeat's action node hands to the step: the node has signed for it, and
  # the kernel has checked that.
  defp verified_context(identity) do
    {:ok, request} =
      SignedRequest.sign("arbor://orchestrator/execute", identity.agent_id, identity.private_key)

    auth = AuthContext.new(identity.agent_id, signed_request: request)

    %{
      agent_id: identity.agent_id,
      signed_request: request,
      auth_context: AuthContext.mark_verified(auth)
    }
  end

  defp heartbeat(ctx, actions) do
    params = %{agent_id: ctx.agent_id, actions: actions}
    assert {:ok, %{percepts: percepts}} = ExecuteActions.run(params, ctx.context)
    percepts
  end

  defp questions(ctx) do
    opts = [authorize?: false, agent_id: ctx.agent_id]
    assert {:ok, approvals} = Orchestration.list_pending_approvals(opts)
    approvals
  end

  defp answer(ctx, question, decision, note \\ "") do
    opts = [authorize?: false, caller_id: ctx.operator_id, note: note]
    Orchestration.answer_approval(question.id, decision, opts)
  end

  defp last_percept(ctx) do
    [percept | _older] = Arbor.Memory.Intents.recent_percepts(ctx.agent_id, limit: 1)
    percept
  end

  defp finished(ctx, tries \\ 250) do
    cond do
      Executor.background_calls(ctx.agent_id) == [] -> :ok
      tries == 0 -> flunk("the call is still waiting")
      true -> Process.sleep(20) && finished(ctx, tries - 1)
    end
  end

  defp stringify(map), do: Map.new(map, fn {key, value} -> {to_string(key), value} end)
  defp to_atom(key), do: String.to_existing_atom(key)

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
