defmodule Arbor.Orchestrator.EgressRefusalRecordSecurityRegressionTest do
  @moduledoc """
  Security regression: a model call whose data may not leave is stored as refused, once.

  Before, the log of security events only had the destination and the taint of the call,
  and a call that was made looks the same.
  """
  use ExUnit.Case, async: false

  alias Arbor.Contracts.Security.Taint
  alias Arbor.Orchestrator.Engine.Context
  alias Arbor.Orchestrator.Handlers.LlmHandler
  alias Arbor.Orchestrator.Session.TurnEgress
  alias Arbor.Orchestrator.TestSupport.RecordedRefusals

  @moduletag :fast
  @moduletag :security_regression

  @external "arbor://egress/external_provider"
  @route %{
    destination: "anthropic",
    provider: "anthropic",
    runtime: "arbor",
    model: "claude-opus-4-6"
  }

  defmodule NoModel do
    @behaviour Arbor.LLM.Dispatcher

    @impl true
    def dispatch(_request, _opts), do: raise("a refused call got to the model")
  end

  setup do
    put_env(:arbor_llm, :llm_dispatcher, NoModel)
    put_env(:arbor_capabilities, :egress_gate_enforcing, true)
    RecordedRefusals.install!()
    {:ok, agent: "agent_egress_record_#{System.unique_integer([:positive])}"}
  end

  test "security regression: a refused model call of a pipeline is stored", %{agent: agent} do
    for {level, reason} <- [
          # The agent has no standing for an external provider, and nobody can be asked.
          {:trusted, {:requires_approval, :egress}},
          {:hostile, {:egress_blocked, :external_provider, :hostile}}
        ] do
      assert run_node(agent, "anthropic", level).context_updates["egress_blocked"]
      assert RecordedRefusals.take() == [{agent, @external, inspect(reason)}]
    end
  end

  test "a model call that nobody could decide about is stored as well", %{agent: agent} do
    assert run_node(agent, %{"not" => "a provider"}, :trusted).notes =~ "unavailable"

    assert RecordedRefusals.take() == [
             {agent, "arbor://egress", inspect({:egress_blocked, :unknown, :policy_unavailable})}
           ]
  end

  test "security regression: a refused model call of a private turn is stored once", ctx do
    ended = TurnEgress.new_fence()
    :ok = TurnEgress.deactivate_fence(ended)
    other_route = %{@route | model: "claude-haiku-4-5"}
    unknown_consent = "cap_" <> String.duplicate("0", 32)

    for {turn, gate?, reason} <- [
          # The person did not agree to the route.
          {%{}, true, :disclosure_required},
          # The kernel refuses this one, and has recorded it.
          {%{disclosure_capability_id: unknown_consent}, true, :untrusted},
          {%{disclosure_capability_id: unknown_consent}, false, :disclosure_rejected},
          {%{frozen_route: other_route}, true, :route_mismatch},
          {%{frozen_tier: :on_premises}, true, :invalid_frozen_tier},
          {%{fence: ended}, true, :fence_inactive}
        ] do
      Application.put_env(:arbor_capabilities, :egress_gate_enforcing, gate?)

      assert {:error, refusal} = ask(ctx.agent, turn)
      assert refusal == {:egress_blocked, :external_provider, reason}
      assert RecordedRefusals.take() == [{ctx.agent, @external, inspect(refusal)}]
    end
  end

  defp run_node(agent, provider, level) do
    context =
      Context.new(%{
        "session.agent_id" => agent,
        "session.llm_provider" => provider,
        "session.llm_model" => "claude-opus-4-6",
        "session.llm_runtime" => :arbor
      })

    node = %{id: "compute", attrs: %{"simulate" => "false", "prompt" => "hi"}}
    context = %{context | taint: %{"input" => %Taint{level: level}}}
    LlmHandler.execute(node, context, %{attrs: %{"goal" => "g"}}, [])
  end

  defp ask(agent, turn) do
    bindings = %{
      fence: TurnEgress.new_fence(),
      frozen_route: @route,
      frozen_tier: :external_provider,
      agent_id: agent,
      session_id: "session_egress_record",
      turn_id: nil,
      human_id: nil,
      disclosure_capability_id: nil
    }

    TurnEgress.build_taint_authorizer(Map.merge(bindings, turn)).(@route, %Taint{
      level: :untrusted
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
