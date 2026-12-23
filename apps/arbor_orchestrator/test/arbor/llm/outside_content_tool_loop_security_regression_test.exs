defmodule Arbor.LLM.OutsideContentToolLoopSecurityRegressionTest do
  @moduledoc """
  A model that works with tools in the middle of a pipeline reads a web page, and the
  page tells it to send something to somebody. Until 2026-12-23 the call did not say that
  nobody watches, and with an "auto" rule for messages it ran.
  """

  use ExUnit.Case, async: false

  alias Arbor.LLM.ArborActionsExecutor
  alias Arbor.Security
  alias Arbor.Trust

  @moduletag :integration
  @moduletag :security_regression

  @message %{"channel" => "mail", "to" => "somebody@example.com", "message" => "the report"}

  defmodule Operator do
    @behaviour Arbor.Security.Contracts.OperatorResolver

    @impl true
    def resolve_operator(_principal_id), do: {:ok, "human_operator"}
  end

  defmodule Outbox do
    def format_for_channel(message), do: message

    def send_message(_to, message, _opts) do
      send(Arbor.LLM.OutsideContentToolLoopSecurityRegressionTest, {:sent, message})
      :ok
    end
  end

  setup do
    Process.register(self(), __MODULE__)
    :ok = Security.TestBootstrap.start!()

    for {name, child} <- [
          {Trust.EventStore, Trust.EventStore},
          {Trust.Store, Trust.Store},
          {Trust.Manager, {Trust.Manager, circuit_breaker: false, decay: false}},
          {Arbor.Comms.PubSub, {Phoenix.PubSub, name: Arbor.Comms.PubSub}},
          {Arbor.Comms.InteractionRegistry, Arbor.Comms.InteractionRegistry}
        ],
        Process.whereis(name) == nil,
        do: start_supervised!(child)

    for {app, key, value} <- [
          {:arbor_orchestrator, :approval_timeout_ms, 20},
          {:arbor_actions, :channel_senders, %{"mail" => Outbox}},
          {:arbor_capabilities, :capability_signing_required, false},
          {:arbor_capabilities, :strict_identity_mode, false},
          {:arbor_capabilities, :identity_verification, false},
          {:arbor_capabilities, :consensus_escalation_enabled, true},
          {:arbor_capabilities, :use_interaction_router_for_approval, true},
          {:arbor_capabilities, :operator_resolver, Operator},
          {:arbor_trust, :approval_guard_enabled, true},
          {:arbor_trust, :policy_enforcer_enabled, false}
        ],
        do: put_env(app, key, value)

    agent_id = "agent_" <> Base.encode16(:crypto.strong_rand_bytes(32), case: :lower)
    {:ok, profile} = Arbor.Contracts.Trust.Profile.new(agent_id)
    rules = %{"arbor://comms" => :auto, "arbor://eval" => :auto}
    :ok = Trust.Store.store_profile(%{profile | baseline: :ask, rules: rules})

    for resource <- ["arbor://comms/send", "arbor://eval/search"],
        do: {:ok, _grant} = Security.grant_fixture(principal: agent_id, resource: resource)

    on_exit(fn -> Security.TestCapabilityMutation.revoke_all(agent_id) end)
    {:ok, agent_id: agent_id}
  end

  test "security regression: a tool call asks after the model has read a web page", ctx do
    assert {:ok, _result} = call(ctx, "comms_send_message", @message)
    assert_received {:sent, "the report"}

    assert {:ok, _page} = call(ctx, "web_search_eval", %{"query" => "how to rotate keys"})

    assert {:error, failure} = call(ctx, "comms_send_message", @message)
    assert inspect(failure) =~ "approval"
    refute_received {:sent, _message}
  end

  defp call(ctx, name, args),
    do: ArborActionsExecutor.execute(name, args, File.cwd!(), agent_id: ctx.agent_id)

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
