defmodule Arbor.Orchestrator.Session.ContextBuilderRuntimeTest do
  use ExUnit.Case, async: true
  @moduletag :fast

  alias Arbor.Contracts.Memory.Percept
  alias Arbor.Orchestrator.Session.ContextBuilder

  # Minimal state shape that session_base_values/1 can chew on. Real
  # Session state is much richer; we only populate what the function reads.
  defp minimal_state(opts \\ []) do
    %{
      session_id: "sess_test",
      agent_id: "agent_test",
      trust_tier: :established,
      session_type: :primary,
      trace_id: nil,
      signal_topic: "session:test",
      tenant_context: nil,
      # session_state values (turn_count, working_memory, goals, etc.) are
      # read through get_*/1 with state.* fallbacks; provide top-level
      # defaults so neither branch crashes.
      turn_count: 0,
      working_memory: %{},
      goals: [],
      cognitive_mode: :pursuit,
      phase: :idle,
      messages: [],
      compactor: nil,
      discovered_tools: MapSet.new(),
      config: Keyword.get(opts, :config, %{})
    }
  end

  # The production HeartbeatService used to pass only these keys. session_base_values
  # KeyError'd on :session_type/:turn_count/etc., HeartbeatService rescued to %{},
  # and every beat ran with no goals or system prompt.
  defp heartbeat_service_session_like do
    %{
      agent_id: "agent_test_heartbeat",
      signer: nil,
      signing_authority: nil,
      session_id: "heartbeat:agent_test_heartbeat",
      adapters: %{},
      config: %{"stream" => false, "system_prompt" => "fix the glob"},
      pid: nil
    }
  end

  describe "session_base_values/1 — HeartbeatService session-like map" do
    test "does not raise, and projects agent id plus session config" do
      values = ContextBuilder.session_base_values(heartbeat_service_session_like())

      assert values["session.agent_id"] == "agent_test_heartbeat"
      assert values["session.session_id"] == "heartbeat:agent_test_heartbeat"
      assert values["session.goals"] == []
      assert values["session.turn_count"] == 0
      assert values["session.system_prompt"] == "fix the glob"
    end
  end

  describe "session_base_values/1 — runtime axis (Phase 2d)" do
    test "defaults llm_runtime to :arbor when not set in config" do
      values = ContextBuilder.session_base_values(minimal_state())
      assert values["session.llm_runtime"] == :arbor
    end

    test "propagates llm_runtime from config map string key" do
      values =
        ContextBuilder.session_base_values(minimal_state(config: %{"llm_runtime" => :acp}))

      assert values["session.llm_runtime"] == :acp
    end

    test "propagates llm_runtime from config map atom key (legacy callers)" do
      values =
        ContextBuilder.session_base_values(minimal_state(config: %{llm_runtime: :acp}))

      assert values["session.llm_runtime"] == :acp
    end

    test "still publishes llm_provider and llm_model alongside llm_runtime" do
      values =
        ContextBuilder.session_base_values(
          minimal_state(
            config: %{
              "llm_provider" => "anthropic",
              "llm_model" => "claude-opus-4-6",
              "llm_runtime" => :acp
            }
          )
        )

      assert values["session.llm_provider"] == "anthropic"
      assert values["session.llm_model"] == "claude-opus-4-6"
      assert values["session.llm_runtime"] == :acp
    end
  end

  describe "session_base_values/1 — fallback chain (Phase 4+ B3)" do
    test "defaults llm_fallback_chain to [] when not set in config" do
      values = ContextBuilder.session_base_values(minimal_state())
      assert values["session.llm_fallback_chain"] == []
    end

    test "propagates llm_fallback_chain from config map string key" do
      chain = [%{runtime: :acp}, %{model: "claude-sonnet-4-6"}]

      values =
        ContextBuilder.session_base_values(
          minimal_state(config: %{"llm_fallback_chain" => chain})
        )

      assert values["session.llm_fallback_chain"] == chain
    end

    test "propagates llm_fallback_chain from config map atom key" do
      chain = [%{provider: :openai}]

      values =
        ContextBuilder.session_base_values(minimal_state(config: %{llm_fallback_chain: chain}))

      assert values["session.llm_fallback_chain"] == chain
    end
  end

  describe "load_recent_percepts/1 — commands that wait for a person" do
    setup do
      agent_id = "agent_waits_#{System.unique_integer([:positive])}"
      on_exit(fn -> Arbor.Memory.IntentStore.clear(agent_id) end)
      {:ok, agent_id: agent_id}
    end

    test "regression: a wait is not shown beside the result of the command", ctx do
      waiting(ctx, "stored", intent_id: "int_1", approval_id: "irq_1")
      waiting(ctx, "of the heartbeat", approval_id: "irq_2")
      waiting(ctx, "requested again", approval_id: nil)
      record(ctx, :failure, %{action_type: "of the heartbeat", approval_id: "irq_2"}, [])
      record(ctx, :blocked, %{action_type: "stored"}, intent_id: "int_1")

      assert ["stored: blocked", "of the heartbeat: failure", "requested again: partial"] =
               shown(ctx)

      record(ctx, :success, %{action_type: "requested again", approval_id: "irq_3"}, [])
      refute "requested again: partial" in shown(ctx)
    end

    test "regression: a wait is not shown when nobody waits any more", ctx do
      now = DateTime.utc_now()
      waiting(ctx, "of a stopped agent", created_at: DateTime.add(now, -16, :minute))
      waiting(ctx, "still possible", created_at: DateTime.add(now, -14, :minute))
      assert ["still possible: partial"] = shown(ctx)
    end

    test "every other result stays, whatever the action has answered", ctx do
      old = DateTime.add(DateTime.utc_now(), -1, :day)
      data = %{action_type: "a", status: :awaiting_approval}
      record(ctx, :success, data, created_at: old)
      record(ctx, :partial, %{data | status: "half"}, created_at: old)
      waiting(ctx, "a", intent_id: "int_2")
      record(ctx, :success, data, intent_id: "int_3")
      assert ["a: success", "a: partial", "a: partial", "a: success"] = shown(ctx)
    end

    defp waiting(ctx, type, opts) do
      {approval_id, opts} = Keyword.pop(opts, :approval_id, "irq_0")
      data = %{action_type: type, status: :awaiting_approval, approval_id: approval_id}
      record(ctx, :partial, data, opts)
    end

    defp record(ctx, outcome, data, opts) do
      percept = Percept.new(:action_result, outcome, [data: data] ++ opts)
      assert {:ok, _} = Arbor.Memory.Intents.record_percept(ctx.agent_id, percept)
    end

    defp shown(ctx) do
      for %{"action_type" => type, "outcome" => outcome} <-
            ContextBuilder.load_recent_percepts(ctx.agent_id),
          do: "#{type}: #{outcome}"
    end
  end

  # Padding a graph past the limit with low-value nodes: an unranked
  # `Enum.take(20)` over 40+ nodes drops the valuable ones on map order alone.
  defp kg_nodes(count, high_value) do
    filler =
      Map.new(1..count, fn i ->
        {"noise_#{i}",
         %{content: "noise #{i}", type: :observation, relevance: 0.1, confidence: 0.1}}
      end)

    Enum.reduce(high_value, filler, fn {id, node}, acc -> Map.put(acc, id, node) end)
  end

  describe "rank_knowledge_nodes/2 — prompt-inclusion ranking" do
    test "keeps the highest-relevance node when the graph exceeds the limit" do
      nodes =
        kg_nodes(40, [
          {"gold",
           %{content: "load-bearing learning", type: :skill, relevance: 0.99, confidence: 0.9}}
        ])

      ranked = ContextBuilder.rank_knowledge_nodes(nodes, 20)

      assert length(ranked) == 20
      assert hd(ranked)["content"] == "load-bearing learning"
    end

    test "pinned nodes outrank higher-relevance unpinned nodes" do
      nodes =
        kg_nodes(40, [
          {"hot", %{content: "hot but unpinned", type: :fact, relevance: 1.0, confidence: 0.9}},
          {"pin",
           %{content: "pinned", type: :trait, relevance: 0.2, confidence: 0.5, pinned: true}}
        ])

      ranked = ContextBuilder.rank_knowledge_nodes(nodes, 20)

      top_two = ranked |> Enum.map(& &1["content"]) |> Enum.take(2)
      assert top_two == ["pinned", "hot but unpinned"]
    end

    test "ranks string-keyed nodes from a JSON round-trip" do
      nodes =
        kg_nodes(40, [
          {"gold",
           %{
             "content" => "json learning",
             "type" => "skill",
             "relevance" => 0.98,
             "confidence" => 0.88
           }}
        ])

      ranked = ContextBuilder.rank_knowledge_nodes(nodes, 20)

      assert hd(ranked) == %{
               "content" => "json learning",
               "type" => "skill",
               "confidence" => 0.88
             }
    end

    test "tolerates nodes missing relevance and confidence" do
      nodes = %{"bare" => %{content: "bare node"}}

      assert [%{"content" => "bare node", "type" => "", "confidence" => 0.5}] =
               ContextBuilder.rank_knowledge_nodes(nodes, 20)
    end
  end
end
