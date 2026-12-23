defmodule Arbor.Orchestrator.Handlers.LlmHandlerBudgetSecurityRegressionTest do
  @moduledoc """
  The paid model call of an agent's node, through the real dispatcher and client:
  it waits for a budget, counts against its agent, and says what a person has to
  set. Req hands every request to a stub, so nothing reaches a provider.
  """
  use ExUnit.Case, async: false

  alias Arbor.LLM.{Client, Plugs}
  alias Arbor.LLM.TestSupport.TransportContract
  alias Arbor.Orchestrator.Engine.{Context, RunAuthorization}
  alias Arbor.Orchestrator.Graph
  alias Arbor.Orchestrator.Graph.Node
  alias Arbor.Orchestrator.Handlers.LlmHandler

  @moduletag :fast
  @moduletag :security_regression

  @variable "ARBOR_LLM_USAGE_BUDGET_USD"
  @model "openai/gpt-4o-mini"

  setup do
    settings = [
      {:arbor_llm, Plugs.Usage},
      {:arbor_llm, :llm_dispatcher},
      {:req_llm, :openrouter_api_key}
    ]

    saved = Enum.map(settings, fn {app, key} -> {app, key, Application.fetch_env(app, key)} end)
    variable = System.get_env(@variable)
    req_options = Req.default_options()

    on_exit(fn ->
      Enum.each(saved, fn
        {app, key, {:ok, value}} -> Application.put_env(app, key, value)
        {app, key, :error} -> Application.delete_env(app, key)
      end)

      if variable, do: System.put_env(@variable, variable), else: System.delete_env(@variable)
      Req.default_options(req_options)
    end)

    System.delete_env(@variable)
    Application.delete_env(:arbor_llm, Plugs.Usage)
    Application.put_env(:arbor_llm, :llm_dispatcher, Arbor.AI.Runtime.Dispatch)
    Application.put_env(:req_llm, :openrouter_api_key, "operator-key")

    TransportContract.setup(
      for origin <- [nil, "https://openrouter.ai"],
          do: TransportContract.route("openrouter", @model, :public, origin)
    )

    observer = self()
    Req.Test.set_req_test_to_shared()
    Req.default_options(plug: {Req.Test, __MODULE__}, retry: false)

    Req.Test.stub(__MODULE__, fn conn ->
      if conn.method == "POST", do: send(observer, :sent)

      Req.Test.json(conn, %{
        "id" => "a",
        "object" => "chat.completion",
        "created" => 1,
        "model" => "fixture",
        "choices" => [
          %{
            "index" => 0,
            "finish_reason" => "stop",
            "message" => %{"role" => "assistant", "content" => "hello"}
          }
        ],
        "usage" => %{
          "prompt_tokens" => 1_000_000,
          "completion_tokens" => 0,
          "total_tokens" => 1_000_000
        }
      })
    end)

    :ok
  end

  test "security regression: a node sends nothing without a budget and says what to set" do
    outcome = run_node("agent_budget_#{System.unique_integer([:positive])}")

    assert outcome.status == :fail
    assert outcome.failure_reason =~ "Set #{@variable} to an amount in US dollars"
    refute outcome.failure_reason =~ "..."
    refute_received :sent
  end

  test "security regression: the call counts against the agent of the node" do
    Application.put_env(:arbor_llm, Plugs.Usage, default_max_cost_usd: 0.01)
    agent = "agent_budget_#{System.unique_integer([:positive])}"

    assert %{status: :success} = run_node(agent)
    assert_received :sent

    assert %{status: :fail, failure_reason: reason} = run_node(agent)
    assert reason =~ "The budget for paid model calls is used up"
    refute_received :sent

    assert %{status: :success} = run_node(agent <> "_other")
  end

  defp run_node(agent_id) do
    node = %Node{
      id: "budget-node",
      attrs: %{"type" => "compute", "simulate" => "false", "prompt" => "hi"}
    }

    graph =
      Arbor.Orchestrator.IR.Compiler.compile!(%Graph{
        id: "budget-graph",
        nodes: %{node.id => node},
        edges: [],
        attrs: %{"goal" => "budget"}
      })

    {:ok, authority} =
      RunAuthorization.new(graph,
        execution_principal: agent_id,
        caller_id: "human_budget",
        author_id: "author_budget",
        task_id: "task_budget",
        session_id: "session_budget",
        workdir: File.cwd!()
      )

    context =
      RunAuthorization.enforce_context(
        Context.new(%{
          "session.llm_provider" => "openrouter",
          "session.llm_model" => @model,
          "session.llm_runtime" => :arbor
        }),
        authority
      )

    client =
      Client.new(
        adapters: %{"openrouter" => Arbor.LLM.Adapter.ReqLLM},
        default_provider: "openrouter"
      )

    LlmHandler.execute(Map.fetch!(graph.nodes, node.id), context, graph,
      run_authorization: authority,
      run_id: "run_budget",
      llm_client: client
    )
  end
end
