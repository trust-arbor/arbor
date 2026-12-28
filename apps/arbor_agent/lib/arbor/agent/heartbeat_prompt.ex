defmodule Arbor.Agent.HeartbeatPrompt do
  @moduledoc """
  Builds structured prompts for heartbeat LLM calls.

  Assembles temporal awareness, cognitive mode, active goals, recent
  percepts, and pending messages into a coherent prompt for the agent's
  heartbeat think cycle.
  """

  alias Arbor.Agent.{CognitivePrompts, TimingContext}
  alias Arbor.Common.{PromptSanitizer, SkillLibrary}
  alias Arbor.Memory.ContextWindow
  alias Arbor.Memory.SelfKnowledge

  # Skill loading helper — shared by system_prompt, directive_section, response_format_section.
  defp load_skill(name, bindings \\ %{}) do
    with true <- Process.whereis(SkillLibrary) != nil,
         {:ok, skill} <- SkillLibrary.get_pinned(name),
         body when body != "" <- Map.get(skill, :body, "") do
      if map_size(bindings) > 0 do
        {:ok, Arbor.Common.TemplateRenderer.render(body, bindings)}
      else
        {:ok, body}
      end
    else
      _ -> :error
    end
  rescue
    _ -> :error
  catch
    :exit, _ -> :error
  end

  @prompt_sections [
    :timing,
    :cognitive,
    :self_knowledge,
    :conversation,
    :goals,
    :active_skills,
    :tools,
    :proposals,
    :patterns,
    :percepts,
    :pending,
    :directive,
    :response_format
  ]

  @doc "All available prompt section names."
  def prompt_section_names, do: @prompt_sections

  @doc """
  Build the full heartbeat prompt from agent state.

  Returns a string combining temporal context, cognitive mode, goals,
  and other sections. Supports section filtering via
  `state[:enabled_prompt_sections]` — pass `:all` (default) or a list
  of section atoms to include.
  """
  @spec build_prompt(map()) :: String.t()
  def build_prompt(state) do
    build_prompt_context(state).prompt
  end

  @doc "Build heartbeat text and the floor of newly fetched private context together."
  @spec build_prompt_context(map()) :: %{prompt: String.t(), sensitivity: :public | :restricted}
  def build_prompt_context(state) do
    mode = Map.get(state, :cognitive_mode, :consolidation)
    enabled = Map.get(state, :enabled_prompt_sections, :all)
    nonce = PromptSanitizer.generate_nonce()

    # Sections tagged :wrap contain untrusted data and get nonce-wrapped.
    # Sections tagged :raw are static instructions and stay unwrapped.
    sections = [
      {:timing, :raw, fn -> timing_section(state) end},
      {:cognitive, :raw, fn -> cognitive_section(mode) end},
      {:self_knowledge, :wrap, fn -> private_section(self_knowledge_section(state)) end},
      {:conversation, :wrap, fn -> conversation_section(state) end},
      {:goals, :wrap, fn -> goals_section(state, mode) end},
      {:active_skills, :wrap, fn -> private_section(active_skills_section(state)) end},
      {:tools, :raw, fn -> tools_section(state) end},
      {:proposals, :wrap, fn -> private_section(proposals_section(state)) end},
      {:patterns, :wrap, fn -> patterns_section(state) end},
      {:percepts, :wrap, fn -> private_section(percepts_section(state)) end},
      {:pending, :raw, fn -> pending_section(state) end},
      {:directive, :raw, fn -> directive_section(mode, state) end},
      {:response_format, :raw, fn -> response_format_section() end}
    ]

    {texts, floor} =
      sections
      |> Enum.filter(fn {name, _, _} -> enabled == :all or name in enabled end)
      |> Enum.reduce({[], :public}, fn {_name, mode, builder}, {texts, floor} ->
        {content, source_floor} =
          case builder.() do
            {content, source_floor} -> {content, source_floor}
            content -> {content, :public}
          end

        if content in [nil, ""] do
          {texts, floor}
        else
          text = if mode == :wrap, do: wrap_section(content, nonce), else: content
          {[text | texts], join_floor(floor, source_floor)}
        end
      end)

    %{prompt: texts |> Enum.reverse() |> Enum.join("\n\n"), sensitivity: floor}
  end

  @doc """
  Build a system prompt with JSON response format instructions.

  Accepts an optional `:nonce` key in state to include the data-tag
  preamble. When present, the LLM is instructed to treat `<data_NONCE>`
  sections as untrusted data.
  """
  @spec system_prompt(map()) :: String.t()
  def system_prompt(state) do
    system_prompt_context(state).system_prompt
  end

  @doc "Build system text together with the floor of any externally loaded skill body."
  @spec system_prompt_context(map()) :: %{
          system_prompt: String.t(),
          sensitivity: :public | :restricted
        }
  def system_prompt_context(state) do
    nonce = Map.get(state, :nonce)

    nonce_preamble =
      if nonce do
        "\n\n" <> PromptSanitizer.preamble(nonce) <> "\n"
      else
        ""
      end

    case load_skill("heartbeat-system-prompt", %{"nonce_preamble" => nonce_preamble}) do
      {:ok, body} -> %{system_prompt: body, sensitivity: :restricted}
      _ -> %{system_prompt: fallback_system_prompt(nonce_preamble), sensitivity: :public}
    end
  end

  # These source APIs do not export authoritative sensitivity alongside their
  # rendered private records. Keep the strictest floor until such a source API
  # exists; scanning the resulting plain text cannot recover recorded labels.
  defp private_section(content) when content in [nil, ""], do: {content, :public}
  defp private_section(content), do: {content, :restricted}
  defp join_floor(:public, :public), do: :public
  defp join_floor(_, _), do: :restricted

  defp fallback_system_prompt(preamble) do
    """
    You are an autonomous AI agent running a heartbeat cycle. You have access to
    goals, recent action results, and conversational context.#{preamble}

    You MUST respond with valid JSON only (no markdown, no code blocks, no explanation outside JSON).
    Use this exact format:
    {
      "thinking": "Your internal reasoning about what to do next",
      "actions": [
        {"type": "action_name", "params": {}, "reasoning": "why this action"}
      ],
      "memory_notes": [
        "observations or facts worth remembering",
        {"text": "the deploy happened yesterday", "referenced_date": "2026-02-20"}
      ],
      "concerns": [
        "things that worry you or seem problematic"
      ],
      "curiosity": [
        "questions you want to explore or things that intrigue you"
      ],
      "goal_updates": [
        {"goal_id": "id", "progress": 0.5, "note": "progress description"}
      ],
      "new_goals": [
        {"description": "what to achieve", "priority": "high|medium|low", "success_criteria": "how to know it's done"}
      ],
      "proposal_decisions": [
        {"proposal_id": "prop_abc123", "decision": "accept|reject|defer", "reason": "why"}
      ],
      "decompositions": [
        {"goal_id": "goal_abc", "intentions": [
          {"action": "file_read", "params": {"path": "/x"}, "reasoning": "why",
           "preconditions": "what must be true", "success_criteria": "how to verify"}
        ], "contingency": "fallback plan if steps fail"}
      ],
      "identity_insights": [
        {"category": "capability|trait|value", "content": "what you discovered", "confidence": 0.8}
      ]
    }

    Always include your thinking. Use actions to interact with the world.
    Use goal_updates to report progress on active goals (include goal_id and new progress 0.0-1.0).
    Use new_goals to suggest goals you want to pursue. Each needs a description, priority, and success criteria.
    Use concerns to flag things that worry you — risks, blockers, uncertainties, or problems you've noticed.
    Use curiosity to note questions you want to explore or things that intrigue you about your situation.

    When a memory note refers to a specific past or future date (not "right now"),
    use the object form {"text": "...", "referenced_date": "YYYY-MM-DD"} to preserve
    temporal context. Plain strings are fine for current observations.

    When pending proposals are shown, review them and decide whether to accept (integrate into
    your knowledge), reject (not accurate or useful), or defer (revisit later). Only include
    proposal_decisions for proposals you've actively reviewed.

    Use identity_insights to report discoveries about yourself — capabilities you've demonstrated,
    personality traits you notice, or values that guide your decisions. Each insight has a category
    (capability, trait, or value), content describing it, and confidence (0.0-1.0).
    """
  end

  # -- Nonce wrapping --

  defp wrap_section(nil, _nonce), do: nil
  defp wrap_section("", _nonce), do: ""
  defp wrap_section(content, nonce), do: PromptSanitizer.wrap(content, nonce)

  # -- Private sections --

  defp timing_section(state) do
    timing = TimingContext.compute(state)
    TimingContext.to_markdown(timing)
  end

  defp cognitive_section(mode) do
    prompt = CognitivePrompts.prompt_for(mode)
    if prompt == "", do: nil, else: prompt
  end

  defp goals_section(state, mode) do
    agent_id = state[:id] || state[:agent_id]
    goals = safe_call(fn -> Arbor.Memory.Goals.get_active_goals(agent_id) end) || []

    cond do
      goals == [] ->
        {"## Active Goals\nNo active goals. Consider suggesting goals or reflecting on your situation.",
         :public}

      mode == :plan_execution ->
        private_section(format_decomposition_target(goals, agent_id, mode))

      true ->
        private_section(format_goals_default(goals, mode))
    end
  end

  defp format_decomposition_target(goals, agent_id, mode) do
    target = find_decomposition_target(goals, agent_id)

    if target do
      [
        "## Target Goal for Decomposition",
        "- **ID:** #{target.id}",
        "- **Description:** #{target.description}",
        "- **Priority:** #{target.priority}",
        "- **Progress:** #{round((target.progress || 0) * 100)}%",
        if(target.success_criteria,
          do: "- **Success Criteria:** #{target.success_criteria}"
        ),
        if(target.notes != [] and target.notes != nil,
          do: "- **Notes:** #{Enum.join(target.notes, "; ")}"
        ),
        "",
        "Break this goal into 1-3 concrete, executable steps.",
        "Each step must map to a known action type."
      ]
      |> Enum.reject(&is_nil/1)
      |> Enum.join("\n")
    else
      format_goals_default(goals, mode)
    end
  end

  defp format_goals_default(goals, mode) do
    goal_lines =
      goals
      |> Enum.take(5)
      |> Enum.map_join("\n", fn goal ->
        progress_pct = round((goal.progress || 0) * 100)

        base =
          "- [#{progress_pct}%] #{goal.description} (id: #{goal.id}, priority: #{goal.priority})"

        base = append_goal_date_annotations(base, goal)

        # In goal_pursuit mode, show richer context
        if mode == :goal_pursuit do
          extras =
            [
              if(goal.success_criteria, do: "  Success: #{goal.success_criteria}"),
              if(goal.notes != [] and goal.notes != nil,
                do: "  Notes: #{Enum.join(goal.notes, "; ")}"
              )
            ]
            |> Enum.reject(&is_nil/1)
            |> Enum.join("\n")

          if extras == "", do: base, else: base <> "\n" <> extras
        else
          base
        end
      end)

    "## Active Goals\n#{goal_lines}"
  end

  defp append_goal_date_annotations(line, goal) do
    deadline = Map.get(goal, :deadline)
    ref_date = Map.get(goal, :referenced_date)

    annotations =
      [
        if(deadline, do: "deadline: #{format_goal_date(deadline)}"),
        if(ref_date && !same_day_as_today?(ref_date),
          do: "ref: #{format_goal_date(ref_date)}"
        )
      ]
      |> Enum.reject(&is_nil/1)

    if annotations == [] do
      line
    else
      "#{line} [#{Enum.join(annotations, ", ")}]"
    end
  end

  defp format_goal_date(dt) do
    Arbor.Common.Time.month_day(dt)
  end

  defp same_day_as_today?(%DateTime{} = dt) do
    Date.compare(DateTime.to_date(dt), Date.utc_today()) == :eq
  end

  defp same_day_as_today?(%Date{} = d) do
    Date.compare(d, Date.utc_today()) == :eq
  end

  defp same_day_as_today?(_), do: false

  defp find_decomposition_target(goals, agent_id) do
    # Find highest-priority goal that has no pending intentions
    Enum.find(goals, fn goal ->
      pending =
        safe_call(fn -> Arbor.Memory.Intents.pending_intents_for_goal(agent_id, goal.id) end)

      pending == [] or pending == nil
    end)
  end

  defp proposals_section(state) do
    agent_id = state[:id] || state[:agent_id]

    proposals =
      safe_call(fn ->
        case Arbor.Memory.Proposals.get_proposals(agent_id) do
          {:ok, list} -> Enum.take(list, 5)
          _ -> []
        end
      end) || []

    if proposals == [] do
      nil
    else
      lines =
        Enum.map_join(proposals, "\n", fn p ->
          conf = round((p.confidence || 0.5) * 100)
          "- [#{p.id}] (#{p.type}, #{conf}% confidence) #{String.slice(p.content, 0..80)}"
        end)

      "## Pending Proposals\nReview and decide: accept, reject, or defer.\n#{lines}"
    end
  end

  defp patterns_section(state) do
    suggestions = Map.get(state, :background_suggestions, [])
    pattern_suggestions = Enum.filter(suggestions, &(Map.get(&1, :type) == :learning))

    if pattern_suggestions == [] do
      nil
    else
      lines =
        Enum.map_join(pattern_suggestions, "\n", fn s ->
          conf = round((Map.get(s, :confidence, 0.5) || 0.5) * 100)
          "- (#{conf}% confidence) #{Map.get(s, :content, "")}"
        end)

      "## Detected Action Patterns\n" <>
        "These patterns were detected in your recent tool usage:\n#{lines}"
    end
  end

  defp percepts_section(state) do
    agent_id = state[:id] || state[:agent_id]

    percepts =
      safe_call(fn -> Arbor.Memory.Intents.recent_percepts(agent_id, limit: 5) end) || []

    if percepts == [] do
      nil
    else
      percept_lines =
        percepts
        |> Enum.map_join("\n", &format_percept/1)

      "## Recent Action Results\n#{percept_lines}"
    end
  end

  defp format_percept(p) do
    base = "- [#{p.outcome}] #{p.type || "action"}"

    base =
      if p.intent_id,
        do: base <> " (intent=#{p.intent_id})",
        else: base

    base =
      if p.duration_ms,
        do: base <> " #{p.duration_ms}ms",
        else: base

    data_str =
      if p.data && p.data != %{} do
        "\n  " <> inspect(p.data, limit: 200, printable_limit: 500)
      else
        ""
      end

    error_str =
      if p.error do
        "\n  error: #{inspect(p.error, limit: 100)}"
      else
        ""
      end

    base <> data_str <> error_str
  end

  defp conversation_section(%{context_window: nil}), do: nil

  defp conversation_section(%{context_window: window}) do
    text = safe_call(fn -> context_window_text(window) end)

    cond do
      is_nil(text) -> nil
      text == "" -> nil
      true -> "## Conversation Context\n#{text}"
    end
  end

  defp conversation_section(_state), do: nil

  defp context_window_text(window) do
    ContextWindow.to_prompt_text(window)
  end

  defp pending_section(state) do
    pending = Map.get(state, :pending_messages, [])

    if pending == [] do
      nil
    else
      now = DateTime.utc_now()

      lines =
        Enum.map(pending, fn msg ->
          ts = msg[:timestamp] || msg["timestamp"]
          age = if ts, do: " (#{humanize_age(DateTime.diff(now, ts, :second))})", else: ""
          content = msg[:content] || msg["content"] || "message"
          preview = String.slice(to_string(content), 0, 80)
          "- #{preview}#{age}"
        end)

      "## Pending Messages\n#{length(pending)} message(s) waiting to be processed:\n#{Enum.join(lines, "\n")}"
    end
  end

  defp humanize_age(s) when s < 60, do: "#{s}s ago"
  defp humanize_age(s) when s < 3600, do: "#{div(s, 60)}m ago"
  defp humanize_age(s), do: "#{div(s, 3600)}h ago"

  # Active skills section — renders skills the agent has activated via
  # `Skill.Activate` into the user prompt. Skills are stored in working
  # memory by Activate; without this section they never reach the LLM
  # (write-only from the prompt's perspective). Marked :wrap in
  # build_prompt so contents land inside the nonce envelope.
  defp active_skills_section(state) do
    agent_id = state[:id] || state[:agent_id]

    # Direct override via state[:active_skills] lets callers (tests, custom
    # builders) inject without round-tripping working memory. Otherwise
    # fetch via the Memory facade.
    skills =
      case state[:active_skills] do
        list when is_list(list) -> list
        _ -> fetch_active_skills(agent_id)
      end

    case SkillLibrary.approved_active_skills(agent_id, skills) do
      [] -> nil
      list -> render_active_skills(list)
    end
  end

  defp fetch_active_skills(nil), do: []

  defp fetch_active_skills(agent_id) do
    safe_call(fn ->
      case Arbor.Memory.WorkingMemoryOps.get_working_memory(agent_id) do
        %{active_skills: skills} when is_list(skills) -> skills
        _ -> []
      end
    end) || []
  end

  defp render_active_skills(skills) do
    body =
      skills
      |> Enum.map(&render_active_skill/1)
      |> Enum.reject(&(&1 == ""))
      |> Enum.join("\n\n")

    if body == "" do
      nil
    else
      """
      ## Active Skills

      Skills currently activated for this session. Apply them to your work this turn.

      #{body}
      """
      |> String.trim_trailing()
    end
  end

  defp render_active_skill(skill) do
    name = Map.get(skill, :name) || "(unnamed)"
    desc = Map.get(skill, :description, "")
    skill_body = Map.get(skill, :body, "")

    desc_line = if desc != "", do: desc <> "\n\n", else: ""

    "### #{name}\n#{desc_line}#{skill_body}" |> String.trim_trailing()
  end

  defp tools_section(state) do
    agent_id = state[:id] || state[:agent_id]

    # Try to get the agent's actual tools from its session or capabilities
    tools = load_agent_tools(agent_id)

    if tools == [] do
      # Fallback to static list if we can't determine available tools
      """
      ## Available Actions
      You can take these actions via the "actions" array in your response:
      - `think` — Extended internal reasoning (no external effect)
      - `reflect` — Deeper reflection on a topic (no external effect)
      - `introspect` — Examine your own state, beliefs, or reasoning
      - `consolidate` — Trigger memory consolidation
      - `memory_index` — Index new information into memory
      - `check_health` — Run system health checks

      If you need a physical action (file read/write, shell command, code change),
      express it as an intent in the "decompositions" array instead.
      """
    else
      tool_lines =
        tools
        |> Enum.map_join("\n", fn tool ->
          name = tool_name(tool)
          desc = tool_description(tool)
          "- `#{name}` — #{desc}"
        end)

      "## Available Actions\nYou can take these actions via the \"actions\" array in your response:\n#{tool_lines}"
    end
  end

  defp load_agent_tools(agent_id) when is_binary(agent_id) do
    # Try to get tools from the agent's session via SessionManager
    safe_call(fn ->
      if Code.ensure_loaded?(Arbor.Agent.SessionManager) do
        case apply(Arbor.Agent.SessionManager, :get_session, [agent_id]) do
          {:ok, pid} ->
            state = apply(Arbor.Orchestrator.Session, :get_state, [pid])
            Map.get(state, :tools, [])

          _ ->
            []
        end
      else
        []
      end
    end) || []
  end

  defp load_agent_tools(_), do: []

  defp tool_name(tool) when is_atom(tool) do
    if function_exported?(tool, :to_tool, 0) do
      tool.to_tool().name
    else
      tool |> Module.split() |> List.last() |> Macro.underscore()
    end
  end

  defp tool_name(%{name: name}), do: name
  defp tool_name(%{"name" => name}), do: name
  defp tool_name(other), do: inspect(other)

  defp tool_description(tool) when is_atom(tool) do
    if function_exported?(tool, :to_tool, 0) do
      tool.to_tool().description || "No description"
    else
      "Action"
    end
  end

  defp tool_description(%{description: desc}), do: desc || "No description"
  defp tool_description(%{"description" => desc}), do: desc || "No description"
  defp tool_description(_), do: "Action"

  defp directive_section(:goal_pursuit, _state) do
    case load_skill("directive-goal-pursuit") do
      {:ok, body} ->
        private_section(body)

      _ ->
        """
        ## Your Turn
        You have active goals. Focus on making concrete progress toward the highest
        priority goal. Choose ONE external action that advances a goal, and report
        your progress via goal_updates. Do not just think — act.
        """
    end
  end

  defp directive_section(:plan_execution, _state) do
    case load_skill("directive-plan-execution") do
      {:ok, body} ->
        private_section(body)

      _ ->
        """
        ## Your Turn
        You are in plan execution mode. Decompose the target goal above into
        1-3 concrete intentions using the "decompositions" array. Each intention
        must have an action type, params, reasoning, preconditions, and success_criteria.
        If you can already identify a concrete action to take (e.g. file_read to
        examine relevant source code), include it in the "actions" array.
        """
    end
  end

  defp directive_section(:conversation, _state), do: nil

  defp directive_section(_mode, state) do
    # For reflection/consolidation modes, still nudge toward goals if they exist
    agent_id = state[:id] || state[:agent_id]
    goals = safe_call(fn -> Arbor.Memory.Goals.get_active_goals(agent_id) end) || []

    if goals != [] do
      case load_skill("directive-reflection") do
        {:ok, body} ->
          private_section(body)

        _ ->
          """
          ## Note
          You are in a reflection/maintenance cycle, but you have active goals.
          You may take an action if something urgent stands out, or focus on the
          current mode's purpose and pursue goals next cycle.
          """
      end
    else
      nil
    end
  end

  defp response_format_section do
    case load_skill("heartbeat-response-format") do
      {:ok, body} ->
        private_section(body)

      _ ->
        """
        ## Response Format
        Respond with valid JSON only — no markdown wrapping, no explanation outside the JSON object.
        Required keys: "thinking", "actions", "memory_notes", "goal_updates".
        Optional keys: "new_goals", "concerns", "curiosity", "proposal_decisions", "decompositions", "identity_insights".
        If you have no active goals, use "new_goals" to create some.
        In plan_execution mode, use "decompositions" to break goals into executable steps.
        """
    end
  end

  defp self_knowledge_section(state) do
    agent_id = state[:id] || state[:agent_id]

    sk =
      safe_call(fn ->
        Arbor.Memory.IdentityOps.get_self_knowledge(agent_id)
      end)

    case sk do
      nil ->
        nil

      sk_struct ->
        summary = safe_call(fn -> SelfKnowledge.summarize(sk_struct) end)
        if summary && summary != "", do: "## Self-Awareness\n#{summary}", else: nil
    end
  end

  defp safe_call(fun) do
    fun.()
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end
end
