defmodule Arbor.Actions.SessionMemory do
  @moduledoc """
  Session memory operations as Jido actions.

  These actions bridge session memory operations to Arbor facades via runtime
  bridge (`Code.ensure_loaded?` + `apply/3`), keeping arbor_actions independent
  of memory/persistence libraries at compile time.

  ## Actions

  | Action | Description |
  |--------|-------------|
  | `Recall` | Recall memories, goals, intents, or beliefs by recall_type |
  | `Update` | Index memory notes from LLM output |
  | `Checkpoint` | Retired graph syscall; Session owns transcript and checkpoint persistence |
  | `Consolidate` | Run KG decay/prune + identity consolidation |
  | `UpdateWorkingMemory` | Add concerns and curiosity to working memory |
  """

  require Logger

  @doc false
  # Security regression (2026-10-11 cross-library review F-009): these
  # pipeline-internal actions took the target agent from params, so an
  # agent-authored graph (`pipeline.run` with inline DOT) could write another
  # agent's memory notes / working memory. When the facade has bound a
  # principal (`context[:agent_id]`, always true on the authorize_and_execute
  # path), the target MUST be that principal; a differing params id is refused.
  # Direct in-VM calls with no bound principal keep the params fallback
  # (Attacker B, accepted by the architecture).
  def bind_agent_id!(params, context) when is_map(params) and is_map(context) do
    from_params = params[:agent_id] || params["agent_id"] || params["session.agent_id"]

    case Map.get(context, :agent_id) do
      principal when is_binary(principal) and principal != "" ->
        cond do
          from_params in [nil, ""] ->
            principal

          from_params == principal ->
            principal

          true ->
            raise ArgumentError,
                  "session_memory target #{inspect(from_params)} does not match the " <>
                    "authorized principal #{inspect(principal)} (principal_mismatch)"
        end

      _ ->
        from_params
    end
  end

  # Shared runtime bridge — same pattern as Session.Adapters
  @doc false
  def bridge(module, function, args, default) do
    if Code.ensure_loaded?(module) and function_exported?(module, function, length(args)) do
      try do
        apply(module, function, args)
      rescue
        e ->
          Logger.warning(
            "[SessionMemory] #{inspect(module)}.#{function}/#{length(args)} raised: #{Exception.message(e)}"
          )

          default
      catch
        :exit, reason ->
          Logger.warning(
            "[SessionMemory] #{inspect(module)}.#{function}/#{length(args)} exited: #{inspect(reason)}"
          )

          default
      end
    else
      default
    end
  end

  # ============================================================================
  # Recall
  # ============================================================================

  defmodule Recall do
    @moduledoc """
    Recall memories, goals, intents, or beliefs by recall_type.

    ## Parameters

    | Name | Type | Required | Description |
    |------|------|----------|-------------|
    | `agent_id` | string | yes | Agent ID |
    | `recall_type` | string | no | "goals", "intents", "beliefs", or default (query) |
    | `query` | string | no | Query string for default recall |

    ## Returns

    Map with the recalled data under a type-specific key.
    """
    use Jido.Action,
      name: "session_memory_recall",
      description: "Recall memories, goals, intents, or beliefs by type",
      tags: ["pipeline_internal"],
      schema: [
        agent_id: [type: :string, required: true, doc: "Agent ID"],
        recall_type: [type: :string, required: false, doc: "Type: goals/intents/beliefs/query"],
        query: [type: :string, required: false, doc: "Query for default recall"],
        private_recalled_memories: [
          type: {:list, :map},
          required: false,
          doc: "Session-precomputed private recall data; never an authority selector"
        ]
      ]

    @impl true
    def run(params, %{memory_write_policy: :deny}) do
      # Source-only runtime policy chooses this path. Model parameters cannot
      # re-enable generic query embedding or agent-wide belief/goal recall.
      memories = params[:private_recalled_memories] || []
      {:ok, %{recalled_memories: memories}}
    end

    def run(params, context) do
      agent_id = Arbor.Actions.SessionMemory.bind_agent_id!(params, context)

      unless agent_id do
        raise ArgumentError, "agent_id is required"
      end

      recall_type = params[:recall_type] || params["recall_type"] || "query"

      case recall_type do
        "goals" ->
          safe_recall("recall_goals", :goals, fn ->
            Arbor.Actions.SessionMemory.bridge(
              Arbor.Memory.Goals,
              :get_active_goals,
              [agent_id],
              []
            )
          end)

        "intents" ->
          safe_recall("recall_intents", :active_intents, fn ->
            result =
              Arbor.Actions.SessionMemory.bridge(
                Arbor.Memory.Intents,
                :pending_intentions,
                [agent_id],
                []
              )

            unwrap_intents(result)
          end)

        "beliefs" ->
          safe_recall("recall_beliefs", :beliefs, fn ->
            Arbor.Actions.SessionMemory.bridge(
              Arbor.Memory.WorkingMemoryOps,
              :load_working_memory,
              [agent_id],
              %{}
            )
          end)

        _ ->
          query = params[:query] || params["query"] || params["session.input"] || ""

          safe_recall("memory_recall", :recalled_memories, fn ->
            Arbor.Actions.SessionMemory.bridge(
              Arbor.Memory.IndexOps,
              :recall,
              [agent_id, query],
              {:ok, []}
            )
          end)
      end
    end

    defp safe_recall(label, key, recall_fn) do
      try do
        case recall_fn.() do
          {:ok, data} -> {:ok, %{key => data}}
          {:error, reason} -> {:error, "#{label}: #{inspect(reason)}"}
          data when is_list(data) or is_map(data) -> {:ok, %{key => data}}
          other -> {:ok, %{key => other}}
        end
      catch
        kind, reason -> {:error, "#{label}: #{inspect({kind, reason})}"}
      end
    end

    # IntentStore returns [{Intent.t(), status_map}] tuples — unwrap to plain structs
    defp unwrap_intents(intents) when is_list(intents) do
      Enum.map(intents, fn
        {intent, _status} -> intent
        intent -> intent
      end)
    end

    defp unwrap_intents({:ok, intents}) when is_list(intents), do: unwrap_intents(intents)
    defp unwrap_intents(_), do: []
  end

  # ============================================================================
  # Update
  # ============================================================================

  defmodule Update do
    @moduledoc """
    Index memory notes from LLM output.

    ## Parameters

    | Name | Type | Required | Description |
    |------|------|----------|-------------|
    | `agent_id` | string | yes | Agent ID |
    | `turn_data` | map | no | Turn data containing memory notes |
    """
    use Jido.Action,
      name: "session_memory_update",
      description: "Index memory notes from LLM turn output",
      tags: ["pipeline_internal"],
      schema: [
        agent_id: [type: :string, required: true, doc: "Agent ID"],
        turn_data: [type: :map, required: false, doc: "Turn data with memory notes"]
      ]

    alias Arbor.Actions.MemoryWritePolicy
    alias Arbor.Actions.SessionMemory

    @impl true
    def run(params, context) do
      with :ok <- MemoryWritePolicy.check(__MODULE__, params, context) do
        if Map.get(context, :memory_write_policy) == :deny do
          # Admission proved every note alias empty. Do not call the Memory
          # bridge for compatibility calls carrying no writable notes.
          {:ok, %{memory_updated: false}}
        else
          index_notes(params, context)
        end
      end
    end

    defp index_notes(params, context) do
      agent_id = Arbor.Actions.SessionMemory.bind_agent_id!(params, context)

      unless agent_id do
        raise ArgumentError, "agent_id is required"
      end

      turn_data = params[:turn_data] || params["turn_data"] || params["session.turn_data"] || %{}

      case SessionMemory.bridge(
             Arbor.Memory.WorkingMemoryOps,
             :index_notes,
             [agent_id, turn_data],
             {:error, :memory_unavailable}
           ) do
        {:ok, %{updated: updated} = report} ->
          {:ok, %{memory_updated: updated, memory_notes_result: report}}

        {:error, reason} ->
          {:error, {:memory_update_failed, reason}}

        _ ->
          {:error, {:memory_update_failed, :invalid_result}}
      end
    end
  end

  # ============================================================================
  # Checkpoint
  # ============================================================================

  defmodule Checkpoint do
    @moduledoc """
    Retired graph checkpoint syscall.

    Session owns transcript commits and its optional checkpoint adapter. The old
    graph action called an unavailable persistence function and reported a
    successful checkpoint without writing one. Keep the action resolvable so
    older graphs fail explicitly instead of silently claiming durable state.

    ## Parameters

    | Name | Type | Required | Description |
    |------|------|----------|-------------|
    | `session_id` | string | yes | Session ID |
    | `turn_count` | integer | no | Current turn number |
    | `snapshot` | map | no | Context snapshot to persist |
    """
    use Jido.Action,
      name: "session_memory_checkpoint",
      description: "Retired graph checkpoint: Session owns checkpoint persistence",
      tags: ["pipeline_internal"],
      schema: [
        session_id: [type: :string, required: true, doc: "Session ID"],
        turn_count: [type: :integer, required: false, doc: "Current turn number"],
        snapshot: [type: :map, required: false, doc: "Context snapshot"]
      ]

    @impl true
    def run(_params, _context), do: {:error, :session_checkpoint_retired}
  end

  # ============================================================================
  # Consolidate
  # ============================================================================

  defmodule Consolidate do
    @moduledoc """
    Run knowledge graph decay/prune + identity consolidation.

    ## Parameters

    | Name | Type | Required | Description |
    |------|------|----------|-------------|
    | `agent_id` | string | yes | Agent ID |
    """
    use Jido.Action,
      name: "session_memory_consolidate",
      description: "Run KG decay/prune and identity consolidation",
      tags: ["pipeline_internal"],
      schema: [
        agent_id: [type: :string, required: true, doc: "Agent ID"]
      ]

    @impl true
    def run(params, context) do
      agent_id = Arbor.Actions.SessionMemory.bind_agent_id!(params, context)

      unless agent_id do
        raise ArgumentError, "agent_id is required"
      end

      kg_result = safe_consolidate(Arbor.Memory.KnowledgeOps, :consolidate, [agent_id, []])
      identity_result = safe_consolidate_identity(agent_id)

      {:ok,
       %{
         consolidated: true,
         consolidation_kg: format_result(kg_result),
         consolidation_identity: format_result(identity_result)
       }}
    end

    defp safe_consolidate(module, function, args) do
      case Arbor.Actions.SessionMemory.bridge(module, function, args, {:error, :unavailable}) do
        {:ok, metrics} -> {:ok, metrics}
        {:error, reason} -> {:error, reason}
        :ok -> {:ok, %{}}
        other -> {:ok, other}
      end
    rescue
      e -> {:error, Exception.message(e)}
    end

    defp safe_consolidate_identity(agent_id) do
      case Arbor.Actions.SessionMemory.bridge(
             Arbor.Memory.IdentityOps,
             :consolidate_identity,
             [agent_id, []],
             {:error, :unavailable}
           ) do
        {:ok, _sk, result} -> {:ok, result}
        {:error, reason} -> {:error, reason}
        :ok -> {:ok, %{}}
        other -> {:ok, other}
      end
    rescue
      e -> {:error, Exception.message(e)}
    end

    defp format_result({:ok, metrics}) when is_map(metrics), do: metrics
    defp format_result({:ok, other}), do: %{result: inspect(other)}
    defp format_result({:error, reason}), do: %{error: inspect(reason)}
    defp format_result(other), do: %{result: inspect(other)}
  end

  # ============================================================================
  # UpdateWorkingMemory
  # ============================================================================

  defmodule UpdateWorkingMemory do
    @moduledoc """
    Add memory notes, concerns, and curiosity in one validated working-memory save.

    Returns `wm_updated` and a `working_memory_result` report. Empty/invalid items
    are skipped; failed reads or saves return an error without claiming an update.

    ## Parameters

    | Name | Type | Required | Description |
    |------|------|----------|-------------|
    | `agent_id` | string | yes | Agent ID |
    | `memory_notes` | list | no | List of memory note strings (stored as thoughts) |
    | `concerns` | list | no | List of concern strings |
    | `curiosity` | list | no | List of curiosity strings |
    """
    use Jido.Action,
      name: "session_memory_update_wm",
      description: "Add memory notes, concerns, and curiosity to working memory",
      tags: ["pipeline_internal"],
      schema: [
        agent_id: [type: :string, required: true, doc: "Agent ID"],
        memory_notes: [
          type: {:list, :any},
          required: false,
          doc: "Memory note strings (stored as thoughts)"
        ],
        concerns: [type: {:list, :string}, required: false, doc: "Concern strings"],
        curiosity: [type: {:list, :string}, required: false, doc: "Curiosity strings"]
      ]

    alias Arbor.Actions.SessionMemory

    @impl true
    def run(params, context) do
      agent_id = Arbor.Actions.SessionMemory.bind_agent_id!(params, context)

      unless agent_id do
        raise ArgumentError, "agent_id is required"
      end

      case SessionMemory.bridge(
             Arbor.Memory.WorkingMemoryOps,
             :apply_updates,
             [agent_id, params],
             {:error, :memory_unavailable}
           ) do
        {:ok, %{updated: updated} = report} ->
          {:ok, %{wm_updated: updated, working_memory_result: report}}

        {:error, reason} ->
          {:error, {:working_memory_update_failed, reason}}

        _ ->
          {:error, {:working_memory_update_failed, :invalid_result}}
      end
    end
  end

  defmodule BackgroundChecks do
    @moduledoc """
    Run `Arbor.Memory`'s background checks for the heartbeat.

    This is the memory LEARNING producer — action-pattern detection, insight
    detection, preconscious anticipation, consolidation timing, unused-pin and
    decay status. Accepting a proposal from it creates a `:skill` node in the
    knowledge graph, which is how the agent's behaviour actually compounds.

    ## Why this action exists

    `heartbeat.dot` used to call `background_checks_run`, which resolved to a
    Claude Code HARNESS diagnostic of the same name — a different module doing
    filesystem checks over `~/.claude`, gated on `arbor://shell/exec` (a
    system-enforced `:ask` ceiling, so it could never authorize autonomously).
    `Arbor.Memory.BackgroundChecks.run/2`, the thing that was presumably meant,
    had zero non-test callers. So the `:learning`, `:insight` and
    `:preconscious` proposal types were never produced at runtime.

    ## Why it fetches its own history

    `check_action_patterns/2` needs `:action_history` and returns nothing below
    five entries, so wiring the checks without a history source would ship a
    producer that produces nothing. The only ordered source of tool executions
    is `Arbor.Common.AgentTelemetry.Store.query_events/2` — the in-memory
    telemetry struct keeps aggregate counts only, which cannot express the
    sequences and failure→success transitions the detector looks for.

    The fetch lives here rather than in `Arbor.Memory` because the pure
    detection logic should keep taking history as an argument: side effects
    belong in the action (syscall), not the core.

    ## Parameters

    | Name | Type | Required | Description |
    |------|------|----------|-------------|
    | `agent_id` | string | yes | Agent ID |
    | `history_limit` | integer | no | Tool events to consider (default 200) |
    """
    use Jido.Action,
      name: "session_memory_background_checks",
      description: "Run memory background checks (patterns, insights, preconscious)",
      tags: ["pipeline_internal"],
      schema: [
        agent_id: [type: :string, required: true, doc: "Agent ID"],
        history_limit: [
          type: :non_neg_integer,
          required: false,
          doc: "Recent tool events to analyse"
        ]
      ]

    @default_history_limit 200

    @impl true
    def run(params, context) do
      agent_id = Arbor.Actions.SessionMemory.bind_agent_id!(params, context)

      if is_nil(agent_id) or agent_id == "" do
        {:error, :missing_agent_id}
      else
        limit =
          params[:history_limit] || params["history_limit"] || @default_history_limit

        history = load_action_history(agent_id, limit)

        result =
          Arbor.Actions.SessionMemory.bridge(
            Arbor.Memory.BackgroundChecks,
            :run,
            [agent_id, [action_history: history]],
            %{actions: [], warnings: [], suggestions: []}
          )

        {:ok,
         %{
           background_suggestions: Map.get(result, :suggestions, []),
           background_warnings: Map.get(result, :warnings, []),
           background_actions: Map.get(result, :actions, []),
           action_history_count: length(history)
         }}
      end
    end

    @doc false
    # Adapts telemetry events to Arbor.Memory.ActionPatterns' `action()` shape.
    # Public so the mapping can be tested without a populated telemetry store.
    @spec to_action_history([map()]) :: [map()]
    def to_action_history(events) when is_list(events) do
      events
      |> Enum.map(&to_action/1)
      |> Enum.reject(&is_nil/1)
    end

    defp to_action(%{data: data, timestamp: ts}) when is_map(data) do
      tool = data["tool_name"] || data[:tool_name]

      case {tool, to_datetime(ts)} do
        {tool, %DateTime{} = at} when is_binary(tool) ->
          %{tool: tool, status: to_status(data["result"] || data[:result]), timestamp: at}

        _ ->
          nil
      end
    end

    defp to_action(_event), do: nil

    # ActionPatterns compares timestamps with DateTime.diff/3, which raises on a
    # NaiveDateTime — and telemetry_events rows come back naive.
    defp to_datetime(%DateTime{} = dt), do: dt
    defp to_datetime(%NaiveDateTime{} = ndt), do: DateTime.from_naive!(ndt, "Etc/UTC")
    defp to_datetime(_), do: nil

    # `record_tool/4` writes :ok | :error | :gated; ActionPatterns wants
    # :success | :error. A gated call is a failure from the pattern detector's
    # point of view — "denied, then worked another way" is exactly the
    # failure→success transition it looks for.
    defp to_status(status) when status in ["ok", :ok, "success", :success], do: :success
    defp to_status(_status), do: :error

    defp load_action_history(agent_id, limit) do
      case Arbor.Common.AgentTelemetry.Store.query_events(agent_id,
             event_type: :tool_call,
             limit: limit,
             order: :asc
           ) do
        {:ok, events} -> to_action_history(events)
        {:error, _reason} -> []
      end
    rescue
      _ -> []
    catch
      _, _ -> []
    end
  end
end
