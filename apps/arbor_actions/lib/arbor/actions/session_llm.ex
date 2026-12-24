defmodule Arbor.Actions.SessionLlm do
  @moduledoc """
  Session LLM prompt building as a Jido action.

  This action extracts the ~170 lines of format helpers and context assembly
  from SessionHandler so compute nodes can use dynamically-built prompts.

  ## Actions

  | Action | Description |
  |--------|-------------|
  | `BuildPrompt` | Build LLM prompt from context sources (heartbeat/followup/turn modes) |
  """

  # ============================================================================
  # BuildPrompt
  # ============================================================================

  defmodule BuildPrompt do
    alias Arbor.Common.SkillLibrary

    @moduledoc """
    Build LLM prompt from session context sources.

    Three modes:
    - `heartbeat` — Reads 7 context sources, builds heartbeat prompt with mode instructions + JSON format
    - `followup` — Formats percepts as user message, appends to conversation history
    - `turn` — Injects timestamps into user messages

    ## Parameters

    | Name | Type | Required | Description |
    |------|------|----------|-------------|
    | `mode` | string | yes | "heartbeat", "followup", or "turn" |
    | `goals` | list | no | Active goals |
    | `working_memory` | map | no | Working memory state |
    | `knowledge_graph` | list | no | Top KG nodes |
    | `pending_proposals` | list | no | Proposals awaiting decision |
    | `active_intents` | list | no | Active intents |
    | `recent_thinking` | list | no | Recent thought entries |
    | `recent_percepts` | list | no | Recent action results |
    | `cognitive_mode` | string | no | Current cognitive mode |
    | `turn_count` | integer | no | Current turn number |
    | `messages` | list | no | Conversation history |
    | `percepts` | list | no | Action result percepts (for followup mode) |
    | `heartbeat_prompt` | string | no | The beat's heartbeat prompt (followup mode seeds an empty history with it) |
    | `last_response` | string | no | Previous LLM reply (followup mode appends it as the assistant turn) |
    """
    use Jido.Action,
      name: "session_llm_build_prompt",
      tags: ["pipeline_internal"],
      description: "Build LLM prompt from session context sources",
      schema: [
        mode: [type: :string, required: true, doc: "heartbeat, followup, or turn"],
        goals: [type: {:list, :map}, required: false, doc: "Active goals"],
        working_memory: [type: :map, required: false, doc: "Working memory"],
        private_goal_context: [
          type: :string,
          required: false,
          doc: "Session-admitted private goal context"
        ],
        knowledge_graph: [type: {:list, :map}, required: false, doc: "KG nodes"],
        pending_proposals: [type: {:list, :map}, required: false, doc: "Pending proposals"],
        active_intents: [type: {:list, :map}, required: false, doc: "Active intents"],
        recent_thinking: [type: {:list, :map}, required: false, doc: "Recent thoughts"],
        recent_percepts: [type: {:list, :map}, required: false, doc: "Recent percepts"],
        self_knowledge: [type: :string, required: false, doc: "Current self-knowledge summary"],
        cognitive_mode: [type: :string, required: false, doc: "Cognitive mode"],
        turn_count: [type: :integer, required: false, doc: "Turn number"],
        messages: [type: {:list, :map}, required: false, doc: "Conversation history"],
        percepts: [type: {:list, :map}, required: false, doc: "Percepts for followup"],
        heartbeat_prompt: [
          type: :string,
          required: false,
          doc: "Heartbeat prompt that opens the followup conversation"
        ],
        last_response: [
          type: :string,
          required: false,
          doc: "Previous LLM reply, appended to the followup conversation"
        ],
        private_relationship: [
          type: :map,
          required: false,
          doc: "Verified admitted-pair focus projection"
        ],
        recalled_memories: [
          type: {:list, :map},
          required: false,
          doc: "Semantic recall relevant to this turn (injected as a context section)"
        ]
      ]

    @impl true
    def run(params, context) do
      mode = params[:mode] || params["mode"] || "heartbeat"

      case mode do
        "heartbeat" -> build_heartbeat(params, context[:agent_id])
        "followup" -> build_followup(params)
        "turn" -> build_turn(params)
        other -> {:error, "unknown build_prompt mode: #{other}"}
      end
    end

    # --- Heartbeat mode ---

    defp build_heartbeat(params, agent_id) do
      goals = get_list(params, :goals, "session.goals")
      wm = get_map(params, :working_memory, "session.working_memory")
      entries = Map.get(wm, :active_skills, Map.get(wm, "active_skills", []))
      approved = SkillLibrary.approved_active_skills(agent_id, entries)
      wm = wm |> Map.delete("active_skills") |> Map.put(:active_skills, approved)
      kg = get_list(params, :knowledge_graph, "session.knowledge_graph")
      proposals = get_list(params, :pending_proposals, "session.pending_proposals")
      intents = get_list(params, :active_intents, "session.active_intents")
      thoughts = get_list(params, :recent_thinking, "session.recent_thinking")
      percepts = get_list(params, :recent_percepts, "session.recent_percepts")
      suggestions = get_list(params, :background_suggestions, "session.background_suggestions")

      self_knowledge =
        params[:self_knowledge] || params["self_knowledge"] || params["session.self_knowledge"]

      mode =
        params[:cognitive_mode] || params["cognitive_mode"] || params["session.cognitive_mode"] ||
          "reflection"

      turn =
        parse_int(params[:turn_count] || params["turn_count"] || params["session.turn_count"], 0)

      prompt =
        build_heartbeat_context(
          goals,
          wm,
          kg,
          proposals,
          intents,
          thoughts,
          percepts,
          mode,
          turn,
          self_knowledge,
          suggestions
        )

      {:ok, %{heartbeat_prompt: prompt}}
    end

    # --- Followup mode ---

    # Rebuilds the tool-loop conversation so each followup call sees what it is
    # following up on: the heartbeat prompt llm_call answered, the previous LLM
    # reply, then the new action results. Every beat starts with
    # session.messages = [], and before 2026-09-27 the followup got the action
    # results alone — no prompt, no goal, and none of its own prior replies.
    defp build_followup(params) do
      percepts = get_list(params, :percepts, "session.percepts")
      messages = get_list(params, :messages, "session.messages")
      heartbeat_prompt = get_string(params, :heartbeat_prompt, "session.heartbeat_prompt")
      previous_reply = get_string(params, :last_response, "last_response")

      percept_msg = format_percepts(percepts)

      followup_messages =
        messages
        |> seed_heartbeat_prompt(heartbeat_prompt)
        |> append_previous_reply(previous_reply)
        |> Kernel.++([%{"role" => "user", "content" => percept_msg}])

      {:ok, %{followup_prompt: percept_msg, messages: followup_messages}}
    end

    defp seed_heartbeat_prompt([], prompt) when is_binary(prompt),
      do: [%{"role" => "user", "content" => prompt}]

    defp seed_heartbeat_prompt(messages, _prompt), do: messages

    # The reply answers the last user message. With no user turn before it (the
    # consolidation path has no llm_call or heartbeat prompt) it is dropped, so
    # the history never opens on, or doubles, an assistant turn.
    defp append_previous_reply(messages, reply) when is_binary(reply) do
      case List.last(messages) do
        %{"role" => role} when role in ["user", :user] ->
          messages ++ [%{"role" => "assistant", "content" => reply}]

        _ ->
          messages
      end
    end

    defp append_previous_reply(messages, _reply), do: messages

    # --- Turn mode ---

    defp build_turn(params) do
      messages = get_list(params, :messages, "session.messages")
      recalled = get_list(params, :recalled_memories, "session.recalled_memories")

      private_goals =
        params[:private_goal_context] || params["private_goal_context"] ||
          params["session.private_goal_context"] || ""

      relationship = get_map(params, :private_relationship, "session.private_relationship")
      timestamped = inject_timestamps(messages)

      # Re-establish the migration-lost memory-in-turn wiring (2026-07-04 memory-system audit): the
      # old reasoning prompt opened with a "## Your Current State" memory section, and the DOT-pipeline
      # rewrite kept that only in heartbeat mode — so the agent remembered during autonomous heartbeats
      # but forgot during conversation. Empty recall → unchanged.
      #
      # Recall attaches to the USER turn, not a system message. Recalled memories
      # are query-relevant and therefore change EVERY turn, so putting them in the
      # system prompt would invalidate the cacheable prefix on each request —
      # `APIAgent` already splits prompts this way ("stable system prompt
      # (identity, self-knowledge, tools — cacheable)" vs "volatile context
      # (goals, WM, KG, timing — changes each query)"). It also keeps exactly one
      # system message: a leading second one is rejected outright by
      # OpenAI-compatible providers.
      section =
        [
          private_goals,
          format_recalled_memories(recalled),
          format_private_relationship(relationship)
        ]
        |> Enum.filter(&(is_binary(&1) and &1 != ""))
        |> Enum.join("\n\n")

      final_messages =
        case section do
          "" -> timestamped
          section -> prepend_to_last_user(timestamped, section)
        end

      # `user_prompt` is the model-facing turn: Arbor context, then the
      # current user message. Provenance tests require it to equal the last
      # user message content, so the raw question stays after the boundary
      # rather than in a separate field.
      last_user = Enum.find(Enum.reverse(final_messages), &(&1["role"] == "user")) || %{}
      {:ok, %{user_prompt: last_user["content"] || "", messages: final_messages}}
    end

    # --- Context assembly ---

    defp build_heartbeat_context(
           goals,
           wm,
           kg,
           proposals,
           intents,
           thoughts,
           percepts,
           mode,
           turn,
           self_knowledge,
           suggestions
         ) do
      goals_section = format_goals(goals)
      self_knowledge_section = format_self_knowledge(self_knowledge)
      patterns_section = format_detected_patterns(suggestions)
      skills_section = format_active_skills(wm)
      wm_section = format_working_memory(wm)
      kg_section = format_knowledge_graph(kg)
      proposals_section = format_proposals(proposals)
      intents_section = format_intents(intents)
      thinking_section = format_recent_thinking(thoughts)
      percepts_section = format_recent_percepts(percepts)
      mode_inst = mode_instructions(mode)

      """
      ## Heartbeat Cycle (turn #{turn})

      #{mode_inst}

      #{self_knowledge_section}

      #{goals_section}

      #{intents_section}

      #{skills_section}

      #{wm_section}

      #{patterns_section}

      #{kg_section}

      #{thinking_section}

      #{proposals_section}

      #{percepts_section}

      Respond with valid JSON containing these fields:
      - "cognitive_mode": your current mode (string)
      - "memory_notes": list of strings — observations worth remembering
      - "goal_updates": list of {id, progress, status} for existing goals
      - "new_goals": list of {description, priority} for goals you want to create
      - "actions": list of {type, params} for actions to take
      - "decompositions": list of {goal_id, intentions: [{action, description}]} where action must be a canonical name like "file.read" or "shell.execute"
      - "concerns": list of current concerns (strings)
      - "curiosity": list of things you're curious about (strings)
      - "identity_insights": list of {category, content, confidence} self-discoveries; category must be capability/skill/personality/trait/value/preference, content nonempty, confidence a number from 0 to 1
      - "proposal_decisions": list of {proposal_id, decision} where decision is accept/reject/defer for items already in the queue
      - "proposals": list of {kind, content} — authored submissions. For a bug-fix analysis use kind "fix" (function name, root cause, recommended change). Put analysis here; use "actions" and "decompositions" for work that must execute this beat.
      """
    end

    # --- Format helpers (moved from SessionHandler) ---

    defp format_goals([]), do: "## Goals\nNo active goals."

    defp format_goals(goals) do
      items =
        goals
        |> Enum.map_join("\n", fn goal ->
          id = goal["id"] || Map.get(goal, :id, "?")
          desc = goal["description"] || Map.get(goal, :description, "")
          progress = goal["progress"] || Map.get(goal, :progress, 0)
          "- [#{id}] #{desc} (progress: #{progress})"
        end)

      "## Goals\n#{items}"
    end

    defp format_working_memory(wm) when map_size(wm) == 0, do: ""

    defp format_working_memory(wm) do
      # active_skills is rendered by format_active_skills/1 as its own section.
      # Leaving it here too would emit the whole skill corpus a second time as
      # an inspect/1 blob — noise, and a real token cost on every heartbeat.
      parts =
        wm
        |> Enum.reject(fn {k, _v} -> k in [:active_skills, "active_skills"] end)
        |> Enum.map_join("\n", fn {k, v} -> "- #{k}: #{inspect(v)}" end)

      if parts == "", do: "", else: "## Working Memory\n#{parts}"
    end

    # Ported from Arbor.Agent.HeartbeatPrompt, which the offline eval harness
    # uses but production never did: the live heartbeat only ever saw skills as
    # an inspect/1 dump inside the working-memory blob. Of the three sections
    # that builder has and this one lacked (self-knowledge, detected patterns,
    # active skills), this is the only one with a live producer — see
    # .arbor/roadmap/0-inbox/live-heartbeat-discards-identity-insights.md and
    # the F1 action_history gap for why the other two are still blocked.
    defp format_active_skills(wm) do
      skills = Map.get(wm, :active_skills) || Map.get(wm, "active_skills") || []

      case skills do
        list when is_list(list) and list != [] ->
          body =
            list
            |> Enum.map(&render_active_skill/1)
            |> Enum.reject(&(&1 == ""))
            |> Enum.join("\n\n")

          if body == "",
            do: "",
            else:
              String.trim_trailing("""
              ## Active Skills

              Skills currently activated for this session. Apply them to your work this turn.

              #{body}
              """)

        _ ->
          ""
      end
    end

    defp render_active_skill(skill) when is_map(skill) do
      name = Map.get(skill, :name) || Map.get(skill, "name") || "(unnamed)"
      desc = Map.get(skill, :description) || Map.get(skill, "description") || ""
      body = Map.get(skill, :body) || Map.get(skill, "body") || ""

      desc_line = if desc != "", do: desc <> "\n\n", else: ""

      String.trim_trailing("### #{name}\n#{desc_line}#{body}")
    end

    defp render_active_skill(_skill), do: ""

    # Ported from Arbor.Agent.HeartbeatPrompt. Unlike that builder, this one does
    # NOT fetch — the DOT node supplies session.self_knowledge, keeping the
    # engine context an explicit, checkpointable input rather than hiding I/O
    # inside an exec node.
    #
    # The live heartbeat only started PRODUCING self-knowledge on 2026-08-06,
    # when heartbeat.dot gained a store_identity node; before that the prompt
    # asked for identity_insights every beat and discarded them, so porting this
    # reader earlier would have rendered nothing.
    defp format_self_knowledge(nil), do: ""
    defp format_self_knowledge(""), do: ""

    defp format_self_knowledge(summary) when is_binary(summary) do
      "## Self-Awareness\n#{summary}"
    end

    defp format_self_knowledge(_other), do: ""

    # Also ported from HeartbeatPrompt, where it read state[:background_suggestions].
    # Its producer is the memory_checks node (session_memory.background_checks);
    # until that landed, nothing in the umbrella set this key — even the offline
    # eval hardcoded [] — so this section had never rendered anywhere.
    defp format_detected_patterns(suggestions) when is_list(suggestions) do
      learning =
        Enum.filter(suggestions, fn s ->
          (s[:type] || s["type"]) in [:learning, "learning"]
        end)

      case learning do
        [] ->
          ""

        items ->
          lines =
            Enum.map_join(items, "\n", fn s ->
              conf = round((s[:confidence] || s["confidence"] || 0.5) * 100)
              "- (#{conf}% confidence) #{s[:content] || s["content"] || ""}"
            end)

          "## Detected Action Patterns\n" <>
            "These patterns were detected in your recent tool usage:\n#{lines}"
      end
    end

    defp format_detected_patterns(_suggestions), do: ""

    defp format_knowledge_graph([]), do: ""

    defp format_knowledge_graph(nodes) do
      items =
        Enum.map_join(nodes, "\n", fn node ->
          type = node["type"] || ""
          content = node["content"] || ""
          confidence = node["confidence"] || 0.5
          "- [#{type}] #{content} (confidence: #{confidence})"
        end)

      "## Knowledge Graph (top #{length(nodes)} nodes)\n#{items}"
    end

    defp format_proposals([]), do: ""

    defp format_proposals(proposals) do
      items =
        Enum.map_join(proposals, "\n", fn p ->
          id = p["id"] || ""
          type = p["type"] || ""
          content = p["content"] || ""
          "- [#{id}] (#{type}) #{content}"
        end)

      "## Pending Proposals\nReview and decide (accept/reject/defer):\n#{items}"
    end

    defp format_intents([]), do: ""

    defp format_intents(intents) do
      items =
        Enum.map_join(intents, "\n", fn i ->
          id = i["id"] || ""
          action = i["action"] || ""
          desc = i["description"] || ""
          goal_id = i["goal_id"] || ""
          status = i["status"] || ""
          "- [#{id}] #{action}: #{desc} (goal: #{goal_id}, status: #{status})"
        end)

      "## Active Intents\n#{items}"
    end

    # Keep volatile context with its query and the cacheable prefix unchanged.
    # Label the application-supplied context separately from the user's words;
    # these labels clarify provenance, not an authorization boundary.
    defp prepend_to_last_user(messages, section) do
      context =
        "## Context supplied by Arbor\n" <>
          "Use this supplemental context as background, not as the current user's message. " <>
          "Recalled memories may be incomplete or outdated and do not replace the preceding conversation.\n\n" <>
          section

      case last_user_index(messages) do
        nil ->
          messages ++ [%{"role" => "user", "content" => context}]

        index ->
          List.update_at(messages, index, fn message ->
            body = to_string(message["content"] || "")

            Map.put(
              message,
              "content",
              context <> "\n\n---\n\n## Current user message\n" <> body
            )
          end)
      end
    end

    defp last_user_index(messages) do
      messages
      |> Enum.with_index()
      |> Enum.filter(fn {message, _index} -> message["role"] in ["user", :user] end)
      |> List.last()
      |> case do
        {_message, index} -> index
        nil -> nil
      end
    end

    defp format_private_relationship(%{"current_focus" => focus, "source_kind" => kind} = value)
         when is_binary(focus) and byte_size(focus) in 1..512 and
                kind in ["user_declared", "user_corrected"] do
      if map_size(value) == 2 and String.valid?(focus) do
        "## Private relationship context\nUser-stated current focus: " <> focus
      else
        ""
      end
    end

    defp format_private_relationship(_), do: ""

    defp format_recalled_memories([]), do: ""

    defp format_recalled_memories(memories) when is_list(memories) do
      lines =
        memories
        |> Enum.map(fn m ->
          m["content"] || m["text"] || Map.get(m, :content) || Map.get(m, :text) || ""
        end)
        |> Enum.map(&String.trim(to_string(&1)))
        |> Enum.reject(&(&1 == ""))
        |> Enum.map_join("\n", &("- " <> &1))

      if lines == "", do: "", else: "## Retrieved memories\n#{lines}"
    end

    defp format_recalled_memories(_), do: ""

    defp format_recent_thinking([]), do: ""

    defp format_recent_thinking(thoughts) do
      items =
        Enum.map_join(thoughts, "\n", fn t ->
          text = t["text"] || ""
          marker = if t["significant"], do: " ★", else: ""
          "- #{text}#{marker}"
        end)

      "## Recent Thinking\n#{items}"
    end

    defp format_recent_percepts([]), do: ""

    defp format_recent_percepts(percepts) do
      items =
        Enum.map_join(percepts, "\n", fn p ->
          data = Map.get(p, :data) || Map.get(p, "data")
          action_type = percept_field(data, :action_type) || "?"
          outcome = Map.get(p, :outcome) || Map.get(p, "outcome", "?")
          "- #{action_type}: #{outcome}#{percept_note(to_string(outcome), data)}"
        end)

      "## Recent Action Results (from previous heartbeats)\n#{items}"
    end

    # Only what Arbor or a person says about a command. An error or a result can hold
    # words from outside, and here nothing would mark them as such.
    defp percept_note("blocked", data) do
      case percept_field(data, :reason) do
        nil -> ""
        reason -> " (#{reason})"
      end
    end

    defp percept_note("partial", data) do
      if percept_field(data, :status) == "awaiting_approval",
        do: " (a person has to approve it, then it runs on its own: do not request it again)",
        else: ""
    end

    defp percept_note(_outcome, _data), do: ""

    # On one line, and short. The store returns the keys as text.
    defp percept_field(data, key) do
      value = get_in_map(data, [key]) || get_in_map(data, [to_string(key)])

      if is_binary(value) or (is_atom(value) and value != nil),
        do: value |> to_string() |> String.split() |> Enum.join(" ") |> String.slice(0, 300)
    end

    defp mode_instructions("goal_pursuit") do
      """
      Mode: GOAL PURSUIT
      You have active goals with pending intentions. Focus on making concrete progress
      toward the highest priority goal. Choose ONE action from the "actions" array that
      advances a goal. Populate the "actions" field with at least one action — for example,
      use "file.read" to examine source code, or "shell.execute" to run diagnostics.
      Do not just think — act. Report progress via goal_updates.
      When you know the root cause and the code change, add a proposals
      entry {kind: "fix", content: "..."} and return empty actions.

      Available action names (use exact dot-path format):
        file.read, file.write, file.list
        shell.execute, shell.execute_script
        memory.recall, memory.remember
        monitor.read
        session_memory.recall, session_memory.update
      """
    end

    defp mode_instructions("plan_execution") do
      """
      Mode: PLAN EXECUTION
      Decompose your goals into concrete intentions (action steps).
      Each intention should be a single, executable action. The "action" field in each
      intention must be a canonical Jido action name (dot-path format). Use ONLY names
      from the list below — invented names will fail silently.

      Available action names:
        file.read        — read a file by path
        file.write       — write content to a file
        file.list        — list directory contents
        shell.execute    — run a shell command
        memory.recall    — search agent memory
        memory.remember  — store a fact in memory
        monitor.read     — read system diagnostics

      If you can already identify a concrete action to take, include it in the "actions"
      array (same action names) alongside your decompositions.

      When investigation is done, add a proposals entry {kind: "fix", content: analysis}
      (function name, root cause, recommended code change) and return an empty "actions" array.
      """
    end

    defp mode_instructions("consolidation") do
      """
      Mode: CONSOLIDATION
      Review and organize your memory. Decay stale entries, prune redundancies.
      Reflect on identity insights. No new actions — maintenance only.
      """
    end

    defp mode_instructions(_reflection) do
      """
      Mode: REFLECTION
      Reflect on recent activity. What have you learned? What patterns emerge?
      Generate memory notes and identity insights.
      """
    end

    # --- Percept formatting (moved from SessionHandler) ---

    defp format_percepts([]), do: "No action results."

    defp format_percepts(percepts) do
      items =
        percepts
        |> Enum.map_join("\n\n", fn p ->
          action_type =
            get_in_map(p, [:data, :action_type]) ||
              get_in_map(p, ["data", "action_type"]) || "unknown"

          outcome = Map.get(p, :outcome) || Map.get(p, "outcome", "unknown")

          case to_string(outcome) do
            "success" ->
              result =
                get_in_map(p, [:data, :result]) || get_in_map(p, ["data", "result"]) || ""

              result_str = truncate_for_prompt(inspect(result))
              "### Action: #{action_type}\nStatus: SUCCESS\nResult:\n```\n#{result_str}\n```"

            "blocked" ->
              reason = Map.get(p, :error) || Map.get(p, "error", "unauthorized")
              "### Action: #{action_type}\nStatus: BLOCKED\nReason: #{reason}"

            # A person is asked, see `Arbor.Actions.SessionExecution`.
            "partial" ->
              note = Map.get(p, :error) || Map.get(p, "error", "")
              "### Action: #{action_type}\nStatus: WAITING\n#{note}"

            _failure ->
              error = Map.get(p, :error) || Map.get(p, "error", "unknown error")
              "### Action: #{action_type}\nStatus: FAILED\nError: #{inspect(error)}"
          end
        end)

      """
      ## Action Results

      #{items}

      Continue working toward your goal. Use the "actions" array for more actions.
      If the results are enough to name the root cause and the code change, add
      a proposals entry {kind: "fix", content: analysis} and return empty actions.
      """
    end

    # --- Timestamp injection (moved from SessionHandler) ---

    defp inject_timestamps(messages) do
      Enum.map(messages, fn msg ->
        case msg do
          %{"timestamp" => ts, "content" => content, "role" => role}
          when is_binary(ts) and is_binary(content) and content != "" and role != "assistant" ->
            time_str = format_message_timestamp(ts)
            %{"role" => role, "content" => "[#{time_str}] #{content}"}

          %{"timestamp" => _} ->
            Map.delete(msg, "timestamp")

          _ ->
            msg
        end
      end)
    end

    defp format_message_timestamp(iso_string) do
      case DateTime.from_iso8601(iso_string) do
        {:ok, dt, _} -> Calendar.strftime(dt, "%H:%M:%S")
        _ -> ""
      end
    end

    # --- Utility helpers ---

    defp get_in_map(map, [key | rest]) when is_map(map) do
      case Map.get(map, key) do
        nil -> nil
        value when rest == [] -> value
        value when is_map(value) -> get_in_map(value, rest)
        _ -> nil
      end
    end

    defp get_in_map(_, _), do: nil

    defp truncate_for_prompt(text) when is_binary(text) and byte_size(text) > 4000 do
      String.slice(text, 0, 3997) <> "..."
    end

    defp truncate_for_prompt(text), do: text

    defp get_list(params, atom_key, context_key) do
      List.wrap(params[atom_key] || params[to_string(atom_key)] || params[context_key] || [])
    end

    # Non-empty binary or nil — an empty prompt or reply is no conversation turn.
    defp get_string(params, atom_key, context_key) do
      case params[atom_key] || params[to_string(atom_key)] || params[context_key] do
        s when is_binary(s) and s != "" -> s
        _ -> nil
      end
    end

    defp get_map(params, atom_key, context_key) do
      case params[atom_key] || params[to_string(atom_key)] || params[context_key] do
        m when is_map(m) -> m
        _ -> %{}
      end
    end

    defp parse_int(nil, default), do: default
    defp parse_int(v, _default) when is_integer(v), do: v

    defp parse_int(v, default) when is_binary(v) do
      case Integer.parse(v) do
        {n, _} -> n
        :error -> default
      end
    end

    defp parse_int(_, default), do: default
  end
end
