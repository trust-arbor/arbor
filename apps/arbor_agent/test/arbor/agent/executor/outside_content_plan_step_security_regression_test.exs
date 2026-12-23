defmodule Arbor.Agent.Executor.OutsideContentPlanStepSecurityRegressionTest do
  @moduledoc """
  A stored plan runs while nobody watches. Until 2026-12-23 its steps did not say so, and
  Trust did not ask about one after the agent had read something from outside.
  """

  use ExUnit.Case, async: false

  alias Arbor.Agent.Executor.ActionDispatch
  alias Arbor.Agent.Test.TrustTopology
  alias Arbor.Security
  alias Arbor.Trust

  @moduletag :integration

  @message %{channel: "mail", to: "somebody@example.com", message: "the report"}

  defmodule Operator do
    @behaviour Arbor.Security.Contracts.OperatorResolver

    @impl true
    def resolve_operator(_principal_id), do: {:ok, "human_operator"}
  end

  defmodule Outbox do
    def format_for_channel(message), do: message

    def send_message(_to, message, _opts) do
      send(self(), {:sent, message})
      :ok
    end
  end

  setup do
    TrustTopology.ensure_owned!()

    for {name, child} <- [
          {Arbor.Comms.PubSub, {Phoenix.PubSub, name: Arbor.Comms.PubSub}},
          {Arbor.Comms.InteractionRegistry, Arbor.Comms.InteractionRegistry}
        ],
        Process.whereis(name) == nil,
        do: start_supervised!(child)

    for {app, key, value} <- [
          {:arbor_actions, :channel_senders, %{"mail" => Outbox}},
          {:arbor_capabilities, :identity_verification, false},
          {:arbor_capabilities, :strict_identity_mode, false},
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

    on_exit(fn ->
      Security.TestCapabilityMutation.revoke_all(agent_id)
      Trust.Store.delete_profile(agent_id)
    end)

    {:ok, agent_id: agent_id}
  end

  for {name, context} <- [{"with", %{sandbox_level: :basic}}, {"without", %{}}] do
    test "security regression: a step #{name} a context asks after outside content", ctx do
      step = &ActionDispatch.dispatch(&1, &2, ctx.agent_id, unquote(Macro.escape(context)))

      assert {:ok, %{status: :sent}} = step.("comms_send_message", @message)
      assert_received {:sent, "the report"}

      assert {:ok, %{count: _pages}} = step.("web_search_eval", %{query: "how to rotate keys"})
      assert {:ok, :pending_approval, "irq_" <> _id} = step.("comms_send_message", @message)
      refute_received {:sent, _message}
    end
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
