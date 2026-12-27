defmodule Arbor.Actions.SessionGoals do
  @moduledoc """
  Session goal management operations as Jido actions.

  These actions extract goal-related business logic from SessionHandler/Adapters
  so DOT pipelines use `exec target="action"` instead of hardcoded session types.

  ## Actions

  | Action | Description |
  |--------|-------------|
  | `UpdateGoals` | Apply progress updates + create new goals with case-insensitive dedup |
  | `StoreDecompositions` | Create Intent structs from decomposition JSON |
  | `ProcessProposalDecisions` | Route accept/reject/defer to Memory facade |
  | `StoreIdentity` | Store identity insights via Memory.IdentityOps.add_insight |
  | `PruneStaleIntents` | Remove pending intents older than max_age_ms (default 30min) |
  """

  require Logger

  # These graph syscalls share SessionMemory's principal-binding boundary:
  # node params may select only the executor's authorized agent. Trusted
  # direct in-VM calls without a bound principal retain the params fallback.

  # ============================================================================
  # UpdateGoals
  # ============================================================================

  defmodule UpdateGoals do
    @moduledoc """
    Apply goal progress updates and create new goals with dedup.

    ## Parameters

    | Name | Type | Required | Description |
    |------|------|----------|-------------|
    | `agent_id` | string | yes | Agent ID |
    | `goal_updates` | list | no | Progress updates [{id, progress, status}] |
    | `new_goals` | list | no | New goals [{description, priority}] |

    ## Returns

    `%{goals_updated: true}`
    """
    use Jido.Action,
      name: "session_goals_update",
      tags: ["pipeline_internal"],
      description: "Apply goal progress updates and create new goals with dedup",
      schema: [
        agent_id: [type: :string, required: true, doc: "Agent ID"],
        goal_updates: [type: {:list, :map}, required: false, doc: "Progress updates"],
        new_goals: [type: {:list, :map}, required: false, doc: "New goals to create"]
      ]

    @impl true
    def run(params, context) do
      agent_id = Arbor.Actions.SessionMemory.bind_agent_id!(params, context)

      unless agent_id do
        raise ArgumentError, "agent_id is required"
      end

      goal_updates =
        List.wrap(
          params[:goal_updates] || params["goal_updates"] || params["session.goal_updates"] || []
        )

      new_goals =
        List.wrap(params[:new_goals] || params["new_goals"] || params["session.new_goals"] || [])

      memory = Arbor.Memory
      apply_goal_progress_updates(memory, goal_updates, agent_id)
      existing = fetch_existing_goal_descriptions(memory, agent_id)
      add_new_goals(memory, new_goals, existing, agent_id)

      {:ok, %{goals_updated: true}}
    end

    defp apply_goal_progress_updates(memory, goal_updates, agent_id) do
      Enum.each(goal_updates, fn update ->
        goal_id = update["id"] || update[:id]
        progress = update["progress"] || update[:progress]

        if goal_id && progress do
          Arbor.Actions.SessionMemory.bridge(
            memory,
            :update_goal_progress,
            [agent_id, goal_id, progress],
            :ok
          )
        end
      end)
    end

    defp fetch_existing_goal_descriptions(memory, agent_id) do
      try do
        case Arbor.Actions.SessionMemory.bridge(
               memory,
               :get_active_goals,
               [agent_id],
               []
             ) do
          goals when is_list(goals) ->
            goals
            |> Enum.map(fn g ->
              desc = if is_map(g), do: Map.get(g, :description, ""), else: ""
              String.downcase(String.trim(desc))
            end)
            |> MapSet.new()

          _ ->
            MapSet.new()
        end
      rescue
        _ -> MapSet.new()
      end
    end

    # Iterates `new_goals` while threading the seen-descriptions MapSet through
    # the loop. Previous version used Enum.each with a snapshot of existing
    # descriptions, which meant duplicates WITHIN a single batch (e.g. when
    # the LLM returns the same goal multiple times in one response) all passed
    # the dedup check. Use Enum.reduce so each successful add is reflected in
    # the running MapSet for subsequent iterations.
    defp add_new_goals(memory, new_goals, existing_descriptions, agent_id) do
      Enum.reduce(new_goals, existing_descriptions, fn goal_desc, seen ->
        description = extract_goal_description(goal_desc)
        normalized = if description != "", do: String.downcase(description), else: ""

        cond do
          description == "" ->
            seen

          MapSet.member?(seen, normalized) ->
            seen

          true ->
            Arbor.Actions.SessionMemory.bridge(
              memory,
              :add_goal,
              [agent_id, description],
              :ok
            )

            MapSet.put(seen, normalized)
        end
      end)
    end

    defp extract_goal_description(desc) when is_binary(desc), do: String.trim(desc)

    defp extract_goal_description(desc) when is_map(desc) do
      (desc["description"] || desc[:description] || "")
      |> to_string()
      |> String.trim()
    end

    defp extract_goal_description(_), do: ""
  end

  # ============================================================================
  # StoreDecompositions
  # ============================================================================

  defmodule StoreDecompositions do
    @moduledoc """
    Create Intent structs from decomposition JSON and store via Memory facade.

    ## Parameters

    | Name | Type | Required | Description |
    |------|------|----------|-------------|
    | `agent_id` | string | yes | Agent ID |
    | `decompositions` | list | no | Decomposition maps with goal_id + intentions |

    ## Returns

    `%{decompositions_stored: true}`
    """
    use Jido.Action,
      name: "session_goals_store_decomps",
      tags: ["pipeline_internal"],
      description: "Create Intent structs from goal decompositions",
      schema: [
        agent_id: [type: :string, required: true, doc: "Agent ID"],
        decompositions: [
          type: {:list, :map},
          required: false,
          doc: "Decomposition maps"
        ]
      ]

    @impl true
    def run(params, context) do
      agent_id = Arbor.Actions.SessionMemory.bind_agent_id!(params, context)

      unless agent_id do
        raise ArgumentError, "agent_id is required"
      end

      decompositions =
        List.wrap(
          params[:decompositions] || params["decompositions"] ||
            params["session.decompositions"] || []
        )

      Enum.each(decompositions, &store_decomposition(&1, agent_id))

      {:ok, %{decompositions_stored: true}}
    end

    defp store_decomposition(decomp, agent_id) do
      goal_id = text(decomp["goal_id"] || decomp[:goal_id])
      intentions = decomp["intentions"] || decomp[:intentions] || []

      existing_pending =
        Arbor.Actions.SessionMemory.bridge(
          Arbor.Memory,
          :pending_intents_for_goal,
          [agent_id, goal_id],
          []
        )

      # Normalize existing action names to strings for comparison
      existing_actions =
        existing_pending
        |> List.wrap()
        |> MapSet.new(fn intent ->
          if is_map(intent), do: to_string(Map.get(intent, :action, "")), else: ""
        end)

      Enum.each(List.wrap(intentions), fn intent_data ->
        store_intent(intent_data, goal_id, agent_id, existing_actions)
      end)
    end

    # The model does not always follow the form that the prompt asks for.
    defp store_intent(intent_data, goal_id, agent_id, existing_actions) do
      action = if is_map(intent_data), do: intent_data["action"] || intent_data[:action]

      if name?(action) do
        store_intent(intent_data, action, goal_id, agent_id, existing_actions)
      else
        # Only what the step consists of: its parameters can hold a message and an address.
        parts = if is_map(intent_data), do: Map.keys(intent_data), else: :no_map
        parts = inspect(parts, limit: 10, printable_limit: 200)
        Logger.warning("[SessionGoals] a planned step of #{agent_id} names no action: #{parts}")
      end
    end

    defp name?(value) when is_binary(value), do: String.trim(value) != ""
    defp name?(value), do: is_atom(value) and not is_nil(value) and not is_boolean(value)

    defp store_intent(intent_data, action, goal_id, agent_id, existing_actions) do
      if MapSet.member?(existing_actions, to_string(action)) do
        :skip
      else
        params = intent_data["params"] || intent_data[:params] || %{}
        params = if is_map(params), do: params, else: %{}
        reasoning = intent_data["reasoning"] || intent_data[:reasoning]
        target = intent_data["target"] || intent_data[:target]
        description = intent_data["description"] || intent_data[:description] || action

        opts = [
          goal_id: goal_id,
          reasoning: text(reasoning || description),
          target: text(target),
          metadata: %{"source" => "heartbeat"}
        ]

        intent =
          Arbor.Actions.SessionMemory.bridge(
            Arbor.Contracts.Memory.Intent,
            :action,
            [action, params, opts],
            nil
          )

        if intent, do: record_intent(agent_id, intent)
      end
    end

    # The model does not always answer with a text, and the store takes nothing else here.
    defp text(value) when is_nil(value) or is_binary(value), do: value
    defp text(value) when is_atom(value), do: Atom.to_string(value)
    defp text(value), do: inspect(value)

    # The heartbeat goes on without the command, so this is the only trace of its loss.
    defp record_intent(agent_id, intent) do
      case Arbor.Actions.SessionMemory.bridge(
             Arbor.Memory,
             :record_intent,
             [agent_id, intent],
             nil
           ) do
        {:error, reason} ->
          Logger.warning(
            "[SessionGoals] cannot store the command #{inspect(intent.action)} " <>
              "for #{agent_id}: #{inspect(reason)}"
          )

        _stored_or_no_memory ->
          :ok
      end
    end
  end

  # ============================================================================
  # ProcessProposalDecisions
  # ============================================================================

  defmodule ProcessProposalDecisions do
    @moduledoc """
    Route accept/reject/defer decisions to the Memory facade.

    ## Parameters

    | Name | Type | Required | Description |
    |------|------|----------|-------------|
    | `agent_id` | string | yes | Agent ID |
    | `decisions` | list | no | Decision maps [{proposal_id, decision, reason?}] |

    ## Returns

    `%{proposals_processed: true}`
    """
    use Jido.Action,
      name: "session_goals_process_proposals",
      tags: ["pipeline_internal"],
      description: "Route accept/reject/defer decisions to the Memory facade",
      schema: [
        agent_id: [type: :string, required: true, doc: "Agent ID"],
        decisions: [
          type: {:list, :map},
          required: false,
          doc: "Decision maps"
        ]
      ]

    @impl true
    def run(params, context) do
      agent_id = Arbor.Actions.SessionMemory.bind_agent_id!(params, context)

      unless agent_id do
        raise ArgumentError, "agent_id is required"
      end

      decisions =
        List.wrap(
          params[:decisions] || params["decisions"] ||
            params["session.proposal_decisions"] || []
        )

      Enum.each(decisions, &apply_proposal_decision(&1, agent_id))

      {:ok, %{proposals_processed: true}}
    end

    defp apply_proposal_decision(decision, agent_id) do
      proposal_id = decision["proposal_id"] || decision[:proposal_id]
      action = decision["decision"] || decision[:decision]

      if proposal_id do
        dispatch_proposal_action(action, agent_id, proposal_id, decision)
      end
    end

    defp dispatch_proposal_action(action, agent_id, proposal_id, _decision)
         when action in ["accept", :accept] do
      Arbor.Actions.SessionMemory.bridge(
        Arbor.Memory.Proposals,
        :accept_proposal,
        [agent_id, proposal_id],
        :ok
      )
    end

    defp dispatch_proposal_action(action, agent_id, proposal_id, decision)
         when action in ["reject", :reject] do
      reason = decision["reason"] || decision[:reason]

      Arbor.Actions.SessionMemory.bridge(
        Arbor.Memory.Proposals,
        :reject_proposal,
        [agent_id, proposal_id, [reason: reason]],
        :ok
      )
    end

    defp dispatch_proposal_action(_action, _agent_id, _proposal_id, _decision), do: :ok
  end

  # ============================================================================
  # StoreIdentity
  # ============================================================================

  defmodule StoreIdentity do
    @moduledoc """
    Store identity insights via Memory.IdentityOps.add_insight.

    ## Parameters

    | Name | Type | Required | Description |
    |------|------|----------|-------------|
    | `agent_id` | string | yes | Agent ID |
    | `insights` | list | no | Identity insight maps [{category, content, confidence}] |

    ## Returns

    Counts of admitted, skipped and failed insights. An admitted identity update
    owns asynchronous persistence; `identity_persistence: "unconfirmed"` does not
    claim backend completion. Any write error is returned after processing the
    remaining insights. Supported categories: capability, skill, personality,
    trait, value and preference; confidence must be a number between 0 and 1.
    """
    use Jido.Action,
      name: "session_goals_store_identity",
      tags: ["pipeline_internal"],
      description: "Store identity insights from LLM self-discovery",
      schema: [
        agent_id: [type: :string, required: true, doc: "Agent ID"],
        identity_insights: [
          type: {:list, :map},
          required: false,
          doc: "Identity insights supplied by the heartbeat graph"
        ],
        insights: [
          type: {:list, :map},
          required: false,
          doc: "Identity insight maps"
        ]
      ]

    alias Arbor.Actions.SessionMemory

    @categories ~w(capability skill personality trait value preference)a

    @impl true
    def run(params, context) do
      agent_id = SessionMemory.bind_agent_id!(params, context)

      unless agent_id do
        raise ArgumentError, "agent_id is required"
      end

      insights =
        List.wrap(
          params[:identity_insights] || params["identity_insights"] ||
            params["session.identity_insights"] || params[:insights] || params["insights"] || []
        )

      result =
        insights
        |> Enum.with_index()
        |> Enum.reduce(empty_result(), fn {insight, index}, result ->
          store_insight(agent_id, insight, index, result)
        end)

      result =
        Map.put(
          result,
          :identity_persistence,
          if(result.identity_admitted_count > 0,
            do: "unconfirmed",
            else: "not_requested"
          )
        )

      if result.identity_error_count == 0,
        do: {:ok, result},
        else: {:error, {:identity_store_failed, result}}
    end

    defp store_insight(agent_id, insight, index, result) do
      case validate_insight(insight) do
        {:ok, content, category, confidence} ->
          case SessionMemory.bridge(
                 Arbor.Memory.IdentityOps,
                 :add_insight,
                 [agent_id, content, category, [confidence: confidence]],
                 {:error, :memory_unavailable}
               ) do
            {:ok, _stored} ->
              %{result | identity_admitted_count: result.identity_admitted_count + 1}

            {:error, reason} ->
              add_error(result, index, reason)

            _ ->
              add_error(result, index, :invalid_result)
          end

        :skip ->
          %{result | identity_skipped_count: result.identity_skipped_count + 1}
      end
    end

    defp validate_insight(insight) when is_map(insight) do
      category = insight["category"] || insight[:category]
      content = insight["content"] || insight[:content]
      confidence = Map.get(insight, "confidence", Map.get(insight, :confidence, 0.5))
      category = Enum.find(@categories, &(category in [&1, Atom.to_string(&1)]))

      if category && is_binary(content) && String.trim(content) != "" &&
           is_number(confidence) && confidence >= 0 && confidence <= 1,
         do: {:ok, content, category, confidence},
         else: :skip
    end

    defp validate_insight(_), do: :skip

    defp empty_result do
      %{
        identity_admitted_count: 0,
        identity_skipped_count: 0,
        identity_error_count: 0,
        identity_errors: []
      }
    end

    defp add_error(result, index, reason) do
      error = %{index: index, reason: inspect(reason, limit: 10, printable_limit: 256)}

      %{
        result
        | identity_error_count: result.identity_error_count + 1,
          identity_errors: result.identity_errors ++ [error]
      }
    end
  end

  # ============================================================================
  # PruneStaleIntents
  # ============================================================================

  defmodule PruneStaleIntents do
    @moduledoc """
    Remove stale pending and blocked intents older than max_age_ms.

    Calls Memory.prune_stale_intents/2 to clear stale pending and blocked
    intents. A blocked intent ages from its block timestamp when present,
    otherwise from creation. Prevents unbounded accumulation when
    store_decompositions is called repeatedly without intent execution.

    ## Parameters

    | Name | Type | Required | Description |
    |------|------|----------|-------------|
    | `agent_id` | string | yes | Agent ID |
    | `max_age_ms` | integer | no | Max age in ms (default: 1_800_000 = 30min) |

    ## Returns

    `%{intents_pruned: integer}`
    """
    use Jido.Action,
      name: "session_goals_prune_stale_intents",
      tags: ["pipeline_internal"],
      description: "Remove stale pending and blocked intents older than max_age_ms",
      schema: [
        agent_id: [type: :string, required: true, doc: "Agent ID"],
        max_age_ms: [
          type: :non_neg_integer,
          required: false,
          doc: "Max age in milliseconds (default: 1_800_000 = 30min)"
        ]
      ]

    @default_max_age_ms :timer.minutes(30)

    @impl true
    def run(params, context) do
      agent_id = Arbor.Actions.SessionMemory.bind_agent_id!(params, context)

      unless agent_id do
        raise ArgumentError, "agent_id is required"
      end

      max_age_ms =
        params[:max_age_ms] || params["max_age_ms"] || params["session.max_age_ms"] ||
          @default_max_age_ms

      count =
        Arbor.Actions.SessionMemory.bridge(
          Arbor.Memory,
          :prune_stale_intents,
          [agent_id, max_age_ms],
          0
        )

      {:ok, %{intents_pruned: count || 0}}
    end
  end
end
