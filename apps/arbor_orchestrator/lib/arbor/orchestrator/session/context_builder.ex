defmodule Arbor.Orchestrator.Session.ContextBuilder do
  @moduledoc """
  Memory loading and context assembly for turn/heartbeat pipeline values.

  Provides session state accessors (messages, turn count, working memory, goals)
  and loads fresh data from the memory store for heartbeat context enrichment.
  """

  alias Arbor.Memory.SelfKnowledge

  require Logger

  # ── Session state accessors (contract-aware) ──────────────────────

  def get_messages(%{session_state: %{messages: msgs}} = _state) when is_list(msgs), do: msgs
  def get_messages(state), do: Map.get(state, :messages, [])

  def get_turn_count(%{session_state: %{turn_count: tc}} = _state)
      when is_integer(tc),
      do: tc

  def get_turn_count(state), do: Map.get(state, :turn_count, 0)

  def get_working_memory(%{session_state: %{working_memory: wm}} = _state) when is_map(wm),
    do: wm

  def get_working_memory(state), do: Map.get(state, :working_memory, %{})

  def get_goals(%{session_state: %{goals: goals}} = _state) when is_list(goals), do: goals
  def get_goals(state), do: Map.get(state, :goals, [])

  def get_cognitive_mode(%{session_state: %{cognitive_mode: cm}} = _state) when is_atom(cm),
    do: cm

  def get_cognitive_mode(state), do: Map.get(state, :cognitive_mode, :reflection)

  def get_phase(%{session_state: %{phase: phase}} = _state) when is_atom(phase), do: phase
  def get_phase(state), do: Map.get(state, :phase, :idle)

  # ── Compactor construction ───────────────────────────────────────

  # Rebuild path (restart, engagement switch, transcript bootstrap): seed the
  # compactor, then bound the rebuilt view WITHOUT model work. LLM calls stay
  # on the admitted turn-commit path (see Session.Transcript). Compactors that
  # don't implement the optional maybe_compact/2 are left as seeded.
  @doc false
  def init_compactor(spec, messages \\ [])

  def init_compactor(nil, _messages), do: nil

  def init_compactor({module, compactor_opts}, messages)
      when is_atom(module) and is_list(compactor_opts) and is_list(messages) do
    if Code.ensure_loaded?(module) and function_exported?(module, :new, 1) do
      compactor =
        Enum.reduce(messages, apply(module, :new, [compactor_opts]), fn message, compactor ->
          apply(module, :append, [compactor, message])
        end)

      if function_exported?(module, :maybe_compact, 2) do
        apply(module, :maybe_compact, [compactor, [llm: false]])
      else
        compactor
      end
    else
      Logger.warning("[Session] Compactor module #{inspect(module)} not available, disabling")
      nil
    end
  end

  def init_compactor(_spec, _messages), do: nil

  # ── Context assembly ──────────────────────────────────────────────

  @doc false
  def session_base_values(state) do
    base = %{
      "session.id" => state.session_id,
      # Same value, leaf-matched. ExecHandler names an action parameter after
      # the LAST segment of a context key, so `session.id` reaches an action as
      # `id`. Actions declaring `session_id` must bind `session.session_id`.
      "session.session_id" => state.session_id,
      "session.agent_id" => state.agent_id,
      "session.trust_baseline" => to_string(Map.get(state, :trust_baseline, :ask)),
      "session.turn_count" => get_turn_count(state),
      "session.working_memory" => get_working_memory(state),
      "session.goals" => get_goals(state),
      "session.cognitive_mode" => to_string(get_cognitive_mode(state)),
      "session.phase" => to_string(get_phase(state)),
      "session.session_type" => to_string(Map.get(state, :session_type, :primary)),
      "session.trace_id" => Map.get(state, :trace_id),
      "session.config" => Map.get(state, :config, %{}),
      "session.signal_topic" => Map.get(state, :signal_topic)
    }

    # Inject LLM config from session config so compute nodes can read them
    config = Map.get(state, :config) || %{}

    base
    |> maybe_put("session.llm_provider", config["llm_provider"] || config[:llm_provider])
    |> maybe_put("session.llm_model", config["llm_model"] || config[:llm_model])
    # Session-level max_tokens fallback. The LlmHandler prefers a node's
    # `max_tokens` attr (explicit per-node cap); when unset, it falls back to this
    # so an agent can be given an adequate budget for reasoning models (whose
    # answer lands in `content` only after the hidden reasoning finishes — too low
    # a budget yields empty content). nil ⇒ the provider's full budget.
    |> maybe_put("session.max_tokens", config["max_tokens"] || config[:max_tokens])
    # Runtime axis propagation (Phase 2d). Defaults to :arbor if the config
    # doesn't pin one — matches the Request struct default and the pre-2c
    # behavior. The LlmHandler reads this and sets request.runtime so the
    # registered Arbor.AI.Runtime adapter takes over execution.
    |> Map.put(
      "session.llm_runtime",
      config["llm_runtime"] || config[:llm_runtime] || :arbor
    )
    # Per-agent fallback chain (Phase 4+ B3). Lifecycle.resolve_fallback_chain
    # plumbs the persisted/configured chain through SessionConfig → state.config
    # → here → LlmHandler → policy.fallback_chain on Dispatcher.dispatch. The
    # entries here are already atomized (Lifecycle normalizes string-keyed
    # entries from Postgres-restored profiles).
    |> Map.put(
      "session.llm_fallback_chain",
      config["llm_fallback_chain"] || config[:llm_fallback_chain] || []
    )
    |> maybe_put("session.system_prompt", config["system_prompt"] || config[:system_prompt])
    |> Map.put("session.tools", resolve_session_tools(state))
    # Multimodal: image/media ContentPart maps attached to the turn's user message
    # (set by the eval harness). LlmHandler builds a content-part list when present.
    |> maybe_put("session.user_media", config["user_media"] || config[:user_media])
    # Sampling params (per-model temp/top_p, e.g. from the eval harness) — LlmHandler
    # applies them with precedence node attr > session > provider default.
    |> maybe_put("session.temperature", config["temperature"] || config[:temperature])
    |> maybe_put("session.top_p", config["top_p"] || config[:top_p])
    |> maybe_put(
      "session.provider_options",
      config["provider_options"] || config[:provider_options]
    )
    |> maybe_put("session.tenant_context", Map.get(state, :tenant_context))
  end

  @doc false
  def resolve_session_tools(state) do
    alias Arbor.Orchestrator.Session.ToolDisclosure

    config = state.config || %{}
    discovered = Map.get(state, :discovered_tools, MapSet.new())

    ToolDisclosure.resolve_tools(config, discovered, agent_id: state.agent_id)
  end

  # Use compactor's projected view if available, otherwise all messages
  def compactor_llm_messages(%{compactor: nil} = state), do: get_messages(state)

  def compactor_llm_messages(%{compactor: compactor}) when not is_nil(compactor) do
    apply_compactor(compactor, :llm_messages, [])
  end

  # Catch-all for sessions started before compactor field existed
  def compactor_llm_messages(state), do: get_messages(state)

  # ── Memory store access ───────────────────────────────────────────
  #
  # arbor_memory is a hard dep — Arbor.Memory.* is called directly. The
  # rescue/catch on each loader guards only against the memory store process
  # being down (degrade to nil/[] context, never crash the turn).

  def load_goals_from_memory(agent_id) do
    case Arbor.Memory.Goals.get_active_goals(agent_id) do
      goals when is_list(goals) and goals != [] ->
        Enum.map(goals, fn goal ->
          %{
            "id" => to_string(Map.get(goal, :id, "")),
            "description" => to_string(Map.get(goal, :description, "")),
            "progress" => Map.get(goal, :progress, 0.0),
            "status" => to_string(Map.get(goal, :status, :active)),
            "priority" => Map.get(goal, :priority, 50),
            "type" => to_string(Map.get(goal, :type, :achieve))
          }
        end)

      _ ->
        nil
    end
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end

  def load_working_memory_from_memory(agent_id) do
    case Arbor.Memory.WorkingMemoryOps.get_working_memory(agent_id) do
      wm when is_map(wm) and map_size(wm) > 0 -> sanitize_working_memory(wm)
      _ -> nil
    end
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end

  # Convert WorkingMemory struct (or any map) to a plain JSON-serializable map.
  # The engine checkpoint serializes context values via Jason — structs without
  # Jason.Encoder will crash.
  @wm_internal_keys ~w(agent_id max_tokens model __struct__)a
  def sanitize_working_memory(%{__struct__: _} = wm) do
    wm
    |> Map.from_struct()
    |> Map.drop(@wm_internal_keys)
    |> stringify_datetimes()
  end

  def sanitize_working_memory(wm) when is_map(wm), do: wm

  def stringify_datetimes(map) when is_map(map) do
    Map.new(map, fn
      {k, %DateTime{} = dt} -> {k, DateTime.to_iso8601(dt)}
      {k, items} when is_list(items) -> {k, Enum.map(items, &stringify_value/1)}
      {k, v} -> {k, v}
    end)
  end

  def stringify_value(%DateTime{} = dt), do: DateTime.to_iso8601(dt)

  def stringify_value(%{} = map) do
    Map.new(map, fn
      {k, %DateTime{} = dt} -> {k, DateTime.to_iso8601(dt)}
      {k, v} -> {k, v}
    end)
  end

  def stringify_value(v), do: v

  @kg_context_limit 20

  def load_knowledge_graph(agent_id) do
    case Arbor.Memory.KnowledgeOps.export_knowledge_graph(agent_id) do
      {:ok, %{nodes: nodes}} when is_map(nodes) and map_size(nodes) > 0 ->
        rank_knowledge_nodes(nodes, @kg_context_limit)

      _ ->
        []
    end
  rescue
    _ -> []
  catch
    :exit, _ -> []
  end

  @doc """
  Select the highest-value knowledge-graph nodes for prompt inclusion.

  `export_knowledge_graph/1` returns nodes in arbitrary map order, so taking a
  prefix without ranking made "top KG nodes" a lie: a pinned, high-relevance
  learning could be invisible while noise was shown. Rank pinned nodes first,
  then by `relevance` descending (the same ordering `KnowledgeGraph.active_nodes/1`
  uses), then by `confidence` descending so ties resolve deterministically.

  Accepts atom-keyed nodes (the live `to_map/1` shape) and string-keyed nodes
  (a JSON round-trip), matching the caller's existing defensive reads.
  """
  @spec rank_knowledge_nodes(map(), pos_integer()) :: [map()]
  def rank_knowledge_nodes(nodes, limit) when is_map(nodes) and is_integer(limit) do
    nodes
    |> Enum.map(fn {_id, node} -> node end)
    |> Enum.sort_by(
      fn node ->
        {if(node_field(node, "pinned", :pinned, false), do: 0, else: 1),
         -node_number(node, "relevance", :relevance, 0.0),
         -node_number(node, "confidence", :confidence, 0.5)}
      end,
      :asc
    )
    |> Enum.take(limit)
    |> Enum.map(fn node ->
      %{
        "content" => node_field(node, "content", :content, ""),
        "type" => to_string(node_field(node, "type", :type, "")),
        "confidence" => node_number(node, "confidence", :confidence, 0.5)
      }
    end)
  end

  # Nodes arrive atom-keyed from KnowledgeGraph.to_map/1 and string-keyed from a
  # JSON round-trip. A present-but-nil value is treated as absent, matching the
  # `node["k"] || Map.get(node, :k, default)` reads this replaced.
  defp node_field(node, string_key, atom_key, default) do
    case Map.get(node, string_key) do
      nil -> Map.get(node, atom_key) || default
      value -> value
    end
  end

  defp node_number(node, string_key, atom_key, default) do
    case node_field(node, string_key, atom_key, default) do
      value when is_number(value) -> value
      _ -> default
    end
  end

  @doc """
  Load a rendered self-knowledge summary for the heartbeat prompt.

  Returns a string (what `format_self_knowledge/1` renders) or `nil`.

  The live heartbeat only began PERSISTING identity on 2026-08-06, when
  heartbeat.dot gained a store_identity node — before that the prompt asked the
  model for identity_insights every beat and dropped them, so this would have
  had nothing to load. Producer and reader landed together deliberately.
  """
  def load_self_knowledge(agent_id) do
    case Arbor.Memory.IdentityOps.get_self_knowledge(agent_id) do
      nil ->
        nil

      sk ->
        case SelfKnowledge.summarize(sk) do
          summary when is_binary(summary) and summary != "" -> summary
          _ -> nil
        end
    end
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end

  def load_pending_proposals(agent_id) do
    case Arbor.Memory.Proposals.get_proposals(agent_id) do
      {:ok, proposals} when is_list(proposals) ->
        Enum.map(proposals, fn p ->
          %{
            "id" => to_string(Map.get(p, :id, "")),
            "type" => to_string(Map.get(p, :type, "")),
            "content" => to_string(Map.get(p, :content, Map.get(p, :description, ""))),
            "source" => to_string(Map.get(p, :source, ""))
          }
        end)

      _ ->
        []
    end
  rescue
    _ -> []
  catch
    :exit, _ -> []
  end

  def load_active_intents(agent_id) do
    case Arbor.Memory.Intents.pending_intentions(agent_id) do
      intents when is_list(intents) ->
        Enum.map(intents, fn
          {intent, status} when is_map(intent) ->
            %{
              "id" => to_string(Map.get(intent, :id, "")),
              "action" => to_string(Map.get(intent, :action, "")),
              "description" => to_string(Map.get(intent, :description, "")),
              "goal_id" => to_string(Map.get(intent, :goal_id, "")),
              "status" => to_string(Map.get(status, :status, "pending"))
            }

          intent when is_map(intent) ->
            %{
              "id" => to_string(Map.get(intent, :id, "")),
              "action" => to_string(Map.get(intent, :action, "")),
              "description" => to_string(Map.get(intent, :description, "")),
              "goal_id" => to_string(Map.get(intent, :goal_id, "")),
              "status" => to_string(Map.get(intent, :status, ""))
            }
        end)

      _ ->
        []
    end
  rescue
    _ -> []
  catch
    :exit, _ -> []
  end

  def load_recent_thinking(agent_id) do
    case Arbor.Memory.ThinkingOps.recent_thinking(agent_id) do
      thoughts when is_list(thoughts) ->
        thoughts
        |> Enum.take(5)
        |> Enum.map(fn t ->
          %{
            "text" => to_string(Map.get(t, :text, "")),
            "significant" => Map.get(t, :significant, false)
          }
        end)

      _ ->
        []
    end
  rescue
    _ -> []
  catch
    :exit, _ -> []
  end

  def load_recent_percepts(agent_id) do
    case Arbor.Memory.Intents.recent_percepts(agent_id, limit: 5) do
      percepts when is_list(percepts) ->
        percepts
        |> without_ended_waits()
        |> Enum.map(fn p ->
          %{
            "action_type" => get_percept_action_type(p),
            "outcome" => to_string(Map.get(p, :outcome, "")),
            "data" => Map.get(p, :data, %{})
          }
        end)

      _ ->
        []
    end
  rescue
    _ -> []
  catch
    :exit, _ -> []
  end

  # "Waits for a person" is a percept of its own. It stays in the store when the command has
  # ended since, or when the agent was stopped and nobody waits any more.
  defp without_ended_waits(percepts) do
    earliest = DateTime.add(DateTime.utc_now(), -Arbor.Actions.approval_wait_ms(), :millisecond)

    # The newest one comes first.
    {percepts, _ended} =
      Enum.flat_map_reduce(percepts, [], fn percept, ended ->
        cond do
          not waiting?(percept) -> {[percept], [percept | ended]}
          not percept_after?(percept, earliest) -> {[], ended}
          Enum.any?(ended, &same_call?(&1, percept)) -> {[], ended}
          true -> {[percept], ended}
        end
      end)

    percepts
  end

  defp waiting?(%{outcome: outcome} = percept),
    do: outcome == :partial and to_string(percept_data(percept, :status)) == "awaiting_approval"

  # A call that was requested again while it waits has no ID of its own.
  defp same_call?(ended, waiting) do
    approval_id = percept_data(waiting, :approval_id)

    cond do
      waiting.intent_id -> waiting.intent_id == ended.intent_id
      approval_id -> approval_id == percept_data(ended, :approval_id)
      true -> get_percept_action_type(waiting) == get_percept_action_type(ended)
    end
  end

  # The store returns the keys as text.
  defp percept_data(%{data: data}, key), do: Map.get(data, key) || Map.get(data, to_string(key))

  @doc """
  Percepts created after `since` (a `DateTime` or nil = all), in the same
  shape as `load_recent_percepts/1`. Used by the heartbeat graph's idle
  detection: only percepts newer than the last completed beat count as
  "something happened".
  """
  def load_new_percepts(agent_id, since) do
    case Arbor.Memory.Intents.recent_percepts(agent_id, limit: 5) do
      percepts when is_list(percepts) ->
        percepts
        |> Enum.filter(&percept_after?(&1, since))
        |> Enum.map(fn p ->
          %{
            "action_type" => get_percept_action_type(p),
            "outcome" => to_string(Map.get(p, :outcome, "")),
            "data" => Map.get(p, :data, %{})
          }
        end)

      _ ->
        []
    end
  rescue
    _ -> []
  catch
    :exit, _ -> []
  end

  defp percept_after?(_percept, nil), do: true

  defp percept_after?(percept, %DateTime{} = since) do
    case Map.get(percept, :created_at) do
      %DateTime{} = at -> DateTime.compare(at, since) == :gt
      _ -> true
    end
  end

  defp percept_after?(_percept, _since), do: true

  def get_percept_action_type(p) do
    data = Map.get(p, :data, %{})

    Map.get(data, :action_type) ||
      Map.get(data, "action_type", "unknown")
  end

  # ── Private helpers ───────────────────────────────────────────────

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  # Runtime bridge: the compactor struct carries its own module via __struct__
  defp apply_compactor(%{__struct__: module} = compactor, fun, args) do
    apply(module, fun, [compactor | args])
  end
end
