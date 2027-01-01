defmodule Arbor.Actions.Memory do
  @moduledoc """
  Core memory actions for storing, recalling, connecting, and reflecting on memories.

  ## Actions

  | Action | Description |
  |--------|-------------|
  | `Remember` | Store information in the knowledge graph |
  | `Recall` | Retrieve relevant memories via semantic search |
  | `Connect` | Create relationships between knowledge nodes |
  | `Reflect` | Trigger a reflection cycle and view memory stats |

  ## Examples

      {:ok, result} = Arbor.Actions.Memory.Remember.run(
        %{content: "Elixir uses pattern matching", type: "fact"},
        %{agent_id: "agent_001"}
      )

      {:ok, result} = Arbor.Actions.Memory.Recall.run(
        %{query: "pattern matching"},
        %{agent_id: "agent_001"}
      )
  """

  alias Arbor.Common.SafeAtom
  alias Arbor.Memory.IndexOps

  # ============================================================================
  # Shared Helpers
  # ============================================================================

  # "Self" is the authenticated principal from the executor context — never a
  # parameter. The `|| params[:agent_id]` fallback let the model choose whose
  # memory was "self" on any path without a context principal (closed
  # 2026-08-25 alongside self-scoped authorization, which made it load-bearing).
  @doc false
  def extract_agent_id(context, _params) do
    case context[:agent_id] do
      id when is_binary(id) and id != "" -> {:ok, id}
      _ -> {:error, :missing_agent_id}
    end
  end

  @doc false
  def self_scoped_resource(op, context) do
    case context[:agent_id] do
      id when is_binary(id) and id != "" -> "arbor://memory/#{op}/#{id}"
      _ -> nil
    end
  end

  @doc false
  def ensure_memory(agent_id) do
    # Graph survival across restart makes `initialized?/1` true while the ETS
    # index is still absent. Start (and therefore rehydrate) the index whenever
    # it is not actually running.
    unless IndexOps.index_running?(agent_id) do
      Arbor.Memory.init_for_agent(agent_id)
    end

    :ok
  end

  @doc false
  def safe_to_atom(type) when is_atom(type), do: type

  def safe_to_atom(type) when is_binary(type) do
    case SafeAtom.to_existing(type) do
      {:ok, atom} -> atom
      {:error, _} -> type
    end
  end

  # ============================================================================
  # Remember
  # ============================================================================

  defmodule Remember do
    alias Arbor.Actions.Observations, as: ActionObservations

    @moduledoc """
    Store information in the knowledge graph.

    Adds a knowledge node with the given type and content. Optionally links
    to existing nodes by exact content, explicit metadata name, or alias.
    `linked_count` counts acknowledged links; `entity_links` reports unresolved,
    failed, and duplicate targets without claiming those writes succeeded.

    ## Parameters

    | Name | Type | Required | Description |
    |------|------|----------|-------------|
    | `content` | string | yes | The information to remember |
    | `type` | string | yes | Memory type: fact, observation, insight, decision, preference, learning |
    | `importance` | float | no | Importance score 0.0-1.0 (default: 0.5) |
    | `entities` | list(string) | no | Entity names to link to |
    """

    use Jido.Action,
      name: "memory_remember",
      description:
        "Store information in the knowledge graph. Types: fact, observation, insight, decision, preference, learning. Optional: importance (0.0-1.0), entities list.",
      category: "memory",
      tags: ["memory", "knowledge", "store"],
      schema: [
        content: [type: :string, required: true, doc: "The information to remember"],
        type: [
          type: :string,
          required: true,
          doc: "Memory type: fact, observation, insight, decision, preference, learning"
        ],
        importance: [type: :float, default: 0.5, doc: "Importance score 0.0-1.0"],
        entities: [type: {:list, :string}, default: [], doc: "Related entity names to link"]
      ]

    require Logger

    @doc false
    def self_scoped_resource(_params, context),
      do: Arbor.Actions.Memory.self_scoped_resource("write", context)

    alias Arbor.Actions
    alias Arbor.Actions.Memory, as: MemoryHelpers

    @spec taint_roles() :: %{atom() => :control | :data}
    def taint_roles do
      %{content: :data, type: :control, importance: :data, entities: :data}
    end

    @impl true
    def run(params, context) do
      ActionObservations.emit_started(__MODULE__, params)

      with {:ok, agent_id} <- MemoryHelpers.extract_agent_id(context, params),
           :ok <- MemoryHelpers.ensure_memory(agent_id),
           type_atom <- MemoryHelpers.safe_to_atom(params.type) do
        node_data = %{
          type: type_atom,
          content: params.content,
          relevance: params[:importance] || 0.5,
          metadata: %{source: :agent_tool}
        }

        result =
          Arbor.Memory.authorize_add_knowledge_with_outcome(
            context[:agent_id],
            agent_id,
            node_data,
            Actions.auth_scope(context)
          )

        case result do
          {:ok, node_id, outcome} ->
            {linked, entity_links} =
              maybe_link_entities(agent_id, node_id, params[:entities] || [])

            already_existed =
              case outcome do
                :created -> false
                :deduplicated -> true
                :unknown -> nil
              end

            # The knowledge graph and the semantic index are separate stores:
            # `add_knowledge` writes the graph, while `memory_recall` searches
            # the index. Storing without indexing is why an agent could be told
            # a fact, confirm it stored, and then fail to recall it moments
            # later — reporting its own memory as broken (2026-08-25). An agent
            # asked to REMEMBER something means it wants to retrieve it with the
            # tool it actually has, so index the content too. Best-effort: a
            # failed index must not turn a successful store into an error.
            indexed = index_for_recall(agent_id, params.content, type_atom)

            ActionObservations.emit_completed(__MODULE__, %{
              node_id: node_id,
              outcome: outcome
            })

            {:ok,
             %{
               node_id: node_id,
               type: type_atom,
               stored: true,
               indexed: indexed,
               linked_count: linked,
               entity_links: entity_links,
               already_existed: already_existed,
               outcome: outcome
             }}

          {:error, {:unauthorized, _} = reason} ->
            {:error, "Unauthorized: #{inspect(reason)}"}

          {:error, reason} ->
            ActionObservations.emit_failed(__MODULE__, reason)
            {:error, "Failed to store knowledge: #{inspect(reason)}"}
        end
      else
        {:error, :missing_agent_id} = err ->
          err

        {:error, reason} ->
          ActionObservations.emit_failed(__MODULE__, reason)
          {:error, "Failed to store knowledge: #{inspect(reason)}"}
      end
    end

    defp index_for_recall(agent_id, content, type_atom) do
      case Arbor.Memory.IndexOps.index(agent_id, content, %{source: :agent_tool, type: type_atom}) do
        {:ok, _entry_id} ->
          true

        other ->
          Logger.warning(
            "[Memory.Remember] stored but not indexed for #{agent_id}: #{inspect(other)}"
          )

          false
      end
    rescue
      e ->
        Logger.warning(
          "[Memory.Remember] indexing raised for #{agent_id}: #{Exception.message(e)}"
        )

        false
    catch
      :exit, _ -> false
    end

    defp maybe_link_entities(agent_id, node_id, entities) do
      {count, reports, _seen} =
        Enum.reduce(entities, {0, [], MapSet.new()}, fn name, {count, reports, seen} ->
          case Arbor.Memory.KnowledgeOps.find_knowledge_by_name(agent_id, name) do
            {:ok, target_id} ->
              link_resolved_entity(agent_id, node_id, name, target_id, count, reports, seen)

            {:error, reason} ->
              status =
                if reason in [:not_found, :ambiguous, :invalid_name],
                  do: :unresolved,
                  else: :failed

              report = %{entity: name, status: status, reason: link_reason(reason)}
              {count, [report | reports], seen}
          end
        end)

      {count, Enum.reverse(reports)}
    end

    defp link_resolved_entity(agent_id, node_id, name, target_id, count, reports, seen) do
      report = %{entity: name, target_id: target_id, relationship: :related_to}

      if MapSet.member?(seen, target_id) do
        {count, [Map.put(report, :status, :duplicate) | reports], seen}
      else
        seen = MapSet.put(seen, target_id)

        case Arbor.Memory.KnowledgeOps.link_knowledge(agent_id, node_id, target_id, :related_to) do
          :ok ->
            {count + 1, [Map.put(report, :status, :linked) | reports], seen}

          {:error, reason} ->
            failed = Map.merge(report, %{status: :failed, reason: link_reason(reason)})
            {count, [failed | reports], seen}
        end
      end
    end

    defp link_reason(reason), do: inspect(reason, limit: 10, printable_limit: 256)
  end

  # ============================================================================
  # Recall
  # ============================================================================

  defmodule Recall do
    alias Arbor.Actions.Observations, as: ActionObservations

    @moduledoc """
    Retrieve relevant memories via semantic search.

    Searches the agent's memory index for content similar to the query.

    ## Parameters

    | Name | Type | Required | Description |
    |------|------|----------|-------------|
    | `query` | string | yes | The search query |
    | `limit` | integer | no | Maximum results (default: 10) |
    | `types` | list(string) | no | Filter by memory types |
    """

    use Jido.Action,
      name: "memory_recall",
      description:
        "Search memory using semantic search. Required: query. Optional: limit (default 10), types filter list, cascade (spreading activation).",
      category: "memory",
      tags: ["memory", "knowledge", "search", "recall"],
      schema: [
        query: [type: :string, required: true, doc: "The search query"],
        limit: [type: :non_neg_integer, default: 10, doc: "Maximum results to return"],
        types: [type: {:list, :string}, doc: "Filter by memory types"],
        cascade: [
          type: :boolean,
          default: false,
          doc: "Enable spreading activation to boost related nodes"
        ]
      ]

    @doc false
    def self_scoped_resource(_params, context),
      do: Arbor.Actions.Memory.self_scoped_resource("read", context)

    alias Arbor.Actions
    alias Arbor.Actions.Memory, as: MemoryHelpers

    @spec taint_roles() :: %{atom() => :control | :data}
    def taint_roles do
      %{query: :data, limit: :data, types: :data, cascade: :data}
    end

    @impl true
    def run(params, context) do
      ActionObservations.emit_started(__MODULE__, params)

      with {:ok, agent_id} <- MemoryHelpers.extract_agent_id(context, params),
           :ok <- MemoryHelpers.ensure_memory(agent_id) do
        opts =
          [limit: params[:limit] || 10]
          |> maybe_add_types(params[:types])

        # Use facade auth when called through authorize_and_execute
        recall_result =
          if context[:agent_id] do
            Arbor.Memory.authorize_recall(
              context[:agent_id],
              agent_id,
              params.query,
              opts ++ Actions.auth_scope(context)
            )
          else
            Arbor.Memory.IndexOps.recall(agent_id, params.query, opts)
          end

        case recall_result do
          {:ok, results} ->
            # Trigger spreading activation on top results if cascade enabled
            cascade_applied =
              if params[:cascade] == true and results != [] do
                apply_cascade(agent_id, results)
              else
                false
              end

            formatted =
              Enum.map(results, fn r ->
                %{
                  id: r[:id],
                  content: r[:content] || r[:text],
                  similarity: r[:similarity],
                  type: r[:type],
                  metadata: r[:metadata]
                }
              end)

            ActionObservations.emit_completed(__MODULE__, %{count: length(formatted)})

            {:ok,
             %{
               results: formatted,
               count: length(formatted),
               query: params.query,
               cascade_applied: cascade_applied
             }}

          {:error, {:unauthorized, _} = reason} ->
            {:error, "Unauthorized: #{inspect(reason)}"}

          {:error, reason} ->
            ActionObservations.emit_failed(__MODULE__, reason)
            {:error, "Failed to recall knowledge: #{inspect(reason)}"}
        end
      else
        {:error, :missing_agent_id} = err ->
          err

        {:error, reason} ->
          ActionObservations.emit_failed(__MODULE__, reason)
          {:error, "Failed to recall knowledge: #{inspect(reason)}"}
      end
    end

    # Trigger spreading activation from the top recall result
    defp apply_cascade(agent_id, results) do
      top_result = hd(results)
      node_id = top_result[:id] || top_result[:entry_id]

      if node_id do
        case Arbor.Memory.KnowledgeOps.cascade_recall(agent_id, node_id, 0.2) do
          {:ok, _stats} -> true
          _ -> false
        end
      else
        false
      end
    end

    defp maybe_add_types(opts, nil), do: opts
    defp maybe_add_types(opts, []), do: opts

    defp maybe_add_types(opts, types) when is_list(types) do
      type_atoms = Enum.map(types, &MemoryHelpers.safe_to_atom/1)
      Keyword.put(opts, :types, type_atoms)
    end
  end

  # ============================================================================
  # Connect
  # ============================================================================

  defmodule Connect do
    alias Arbor.Actions.Observations, as: ActionObservations

    @moduledoc """
    Create a relationship between two knowledge nodes.

    ## Parameters

    | Name | Type | Required | Description |
    |------|------|----------|-------------|
    | `from_id` | string | yes | Source node ID |
    | `to_id` | string | yes | Target node ID |
    | `relationship` | string | yes | Relationship type (e.g., causes, related_to, part_of, contradicts) |
    """

    use Jido.Action,
      name: "memory_connect",
      description:
        "Link two memory nodes. Required: from_id, to_id, relationship (e.g., causes, related_to, part_of, contradicts).",
      category: "memory",
      tags: ["memory", "knowledge", "link", "connect"],
      schema: [
        from_id: [type: :string, required: true, doc: "Source node ID"],
        to_id: [type: :string, required: true, doc: "Target node ID"],
        relationship: [
          type: :string,
          required: true,
          doc: "Relationship type: causes, related_to, part_of, contradicts, supports"
        ]
      ]

    alias Arbor.Actions
    alias Arbor.Actions.Memory, as: MemoryHelpers

    @spec taint_roles() :: %{atom() => :control | :data}
    def taint_roles do
      %{from_id: :data, to_id: :data, relationship: :control}
    end

    @impl true
    def run(params, context) do
      ActionObservations.emit_started(__MODULE__, params)

      with {:ok, agent_id} <- MemoryHelpers.extract_agent_id(context, params),
           :ok <- MemoryHelpers.ensure_memory(agent_id),
           rel_atom <- MemoryHelpers.safe_to_atom(params.relationship),
           :ok <-
             Arbor.Memory.KnowledgeOps.link_knowledge(
               agent_id,
               params.from_id,
               params.to_id,
               rel_atom
             ) do
        ActionObservations.emit_completed(__MODULE__, %{
          from_id: params.from_id,
          to_id: params.to_id,
          relationship: rel_atom
        })

        {:ok,
         %{
           from_id: params.from_id,
           to_id: params.to_id,
           relationship: rel_atom,
           linked: true
         }}
      else
        {:error, reason} ->
          ActionObservations.emit_failed(__MODULE__, reason)
          {:error, reason}
      end
    end
  end

  # ============================================================================
  # Consolidate
  # ============================================================================

  defmodule Consolidate do
    alias Arbor.Actions.Observations, as: ActionObservations

    @moduledoc """
    Run memory consolidation (decay/prune/archive).

    ## Parameters

    | Name | Type | Required | Description |
    |------|------|----------|-------------|
    | `strategy` | string | no | Consolidation strategy: "full" (default), "decay_only", "prune_only" |
    """

    use Jido.Action,
      name: "memory_consolidate",
      description: "Run memory consolidation. Optional: strategy (full, decay_only, prune_only).",
      category: "memory",
      tags: ["memory", "consolidate", "maintenance"],
      schema: [
        strategy: [
          type: :string,
          default: "full",
          doc: "Consolidation strategy: full, decay_only, prune_only"
        ]
      ]

    alias Arbor.Actions
    alias Arbor.Actions.Memory, as: MemoryHelpers

    def taint_roles, do: %{strategy: :control}

    @impl true
    def run(params, context) do
      ActionObservations.emit_started(__MODULE__, %{strategy: params[:strategy] || "full"})

      with {:ok, agent_id} <- MemoryHelpers.extract_agent_id(context, params),
           :ok <- MemoryHelpers.ensure_memory(agent_id) do
        strategy = params[:strategy] || "full"

        opts =
          case MemoryHelpers.safe_to_atom(strategy) do
            atom when is_atom(atom) -> [strategy: atom]
            _ -> []
          end

        case Arbor.Memory.KnowledgeOps.consolidate(agent_id, opts) do
          {:ok, result} ->
            ActionObservations.emit_completed(__MODULE__, %{strategy: strategy})
            {:ok, %{status: "consolidated", strategy: strategy, detail: inspect(result)}}

          :ok ->
            ActionObservations.emit_completed(__MODULE__, %{strategy: strategy})
            {:ok, %{status: "consolidated", strategy: strategy}}

          {:error, reason} ->
            ActionObservations.emit_failed(__MODULE__, reason)
            {:error, "Consolidation failed: #{inspect(reason)}"}
        end
      end
    end
  end

  # ============================================================================
  # Index
  # ============================================================================

  defmodule Index do
    alias Arbor.Actions.Observations, as: ActionObservations

    @moduledoc """
    Index new content into memory.

    ## Parameters

    | Name | Type | Required | Description |
    |------|------|----------|-------------|
    | `content` | string | yes | Content to index |
    | `metadata` | map | no | Additional metadata for the indexed content |
    """

    use Jido.Action,
      name: "memory_index",
      description: "Index new content into memory. Required: content. Optional: metadata map.",
      category: "memory",
      tags: ["memory", "index", "store"],
      schema: [
        content: [type: :string, required: true, doc: "Content to index"],
        metadata: [type: :map, default: %{}, doc: "Additional metadata"]
      ]

    alias Arbor.Actions
    alias Arbor.Actions.Memory, as: MemoryHelpers

    def taint_roles, do: %{content: :data, metadata: :data}

    @impl true
    def run(params, context) do
      ActionObservations.emit_started(__MODULE__, %{})

      with {:ok, agent_id} <- MemoryHelpers.extract_agent_id(context, params),
           :ok <- MemoryHelpers.ensure_memory(agent_id) do
        metadata = params[:metadata] || %{}

        case Arbor.Memory.IndexOps.index(agent_id, params.content, metadata) do
          {:ok, _} ->
            ActionObservations.emit_completed(__MODULE__, %{})
            {:ok, %{status: "indexed"}}

          :ok ->
            ActionObservations.emit_completed(__MODULE__, %{})
            {:ok, %{status: "indexed"}}

          {:error, reason} ->
            ActionObservations.emit_failed(__MODULE__, reason)
            {:error, "Indexing failed: #{inspect(reason)}"}
        end
      end
    end
  end

  # ============================================================================
  # LoadWorking
  # ============================================================================

  defmodule LoadWorking do
    alias Arbor.Actions.Observations, as: ActionObservations

    @moduledoc """
    Load the agent's working memory.

    No parameters required — uses agent_id from context.
    """

    use Jido.Action,
      name: "memory_load_working",
      description: "Load the agent's working memory into context.",
      category: "memory",
      tags: ["memory", "working", "load"],
      schema: []

    alias Arbor.Actions
    alias Arbor.Actions.Memory, as: MemoryHelpers

    def taint_roles, do: %{}

    @impl true
    def run(params, context) do
      ActionObservations.emit_started(__MODULE__, %{})

      with {:ok, agent_id} <- MemoryHelpers.extract_agent_id(context, params),
           :ok <- MemoryHelpers.ensure_memory(agent_id) do
        case Arbor.Memory.WorkingMemoryOps.load_working_memory(agent_id) do
          {:ok, wm} ->
            ActionObservations.emit_completed(__MODULE__, %{})
            {:ok, %{working_memory: wm}}

          wm when is_map(wm) ->
            ActionObservations.emit_completed(__MODULE__, %{})
            {:ok, %{working_memory: wm}}

          {:error, reason} ->
            ActionObservations.emit_failed(__MODULE__, reason)
            {:error, "Load working memory failed: #{inspect(reason)}"}
        end
      end
    end
  end

  # ============================================================================
  # SaveWorking
  # ============================================================================

  defmodule SaveWorking do
    alias Arbor.Actions.Observations, as: ActionObservations

    @moduledoc """
    Save data to the agent's working memory.

    ## Parameters

    | Name | Type | Required | Description |
    |------|------|----------|-------------|
    | `data` | map | yes | Working memory content to save |
    """

    use Jido.Action,
      name: "memory_save_working",
      description: "Save data to the agent's working memory. Required: data map.",
      category: "memory",
      tags: ["memory", "working", "save"],
      schema: [
        data: [type: :map, required: true, doc: "Working memory content to save"]
      ]

    alias Arbor.Actions
    alias Arbor.Actions.Memory, as: MemoryHelpers

    def taint_roles, do: %{data: :data}

    @impl true
    def run(params, context) do
      ActionObservations.emit_started(__MODULE__, %{})

      with {:ok, agent_id} <- MemoryHelpers.extract_agent_id(context, params),
           :ok <- MemoryHelpers.ensure_memory(agent_id) do
        case Arbor.Memory.WorkingMemoryOps.save_working_memory(agent_id, params.data) do
          :ok ->
            ActionObservations.emit_completed(__MODULE__, %{})
            {:ok, %{status: "saved"}}

          {:ok, _} ->
            ActionObservations.emit_completed(__MODULE__, %{})
            {:ok, %{status: "saved"}}

          {:error, reason} ->
            ActionObservations.emit_failed(__MODULE__, reason)
            {:error, "Save working memory failed: #{inspect(reason)}"}
        end
      end
    end
  end

  # ============================================================================
  # Reflect
  # ============================================================================

  defmodule Reflect do
    alias Arbor.Actions.Observations, as: ActionObservations

    @moduledoc """
    Review recent memories and knowledge graph statistics.

    Triggers a reflection on the agent's memory state and returns stats
    about the knowledge graph.

    ## Parameters

    | Name | Type | Required | Description |
    |------|------|----------|-------------|
    | `prompt` | string | no | Custom reflection prompt |
    | `include_stats` | boolean | no | Include graph stats (default: true) |
    """

    use Jido.Action,
      name: "memory_reflect",
      description:
        "Review recent memories and graph statistics. Optional: prompt (custom reflection), include_stats (default true).",
      category: "memory",
      tags: ["memory", "knowledge", "reflect", "stats"],
      schema: [
        prompt: [type: :string, doc: "Custom reflection prompt"],
        include_stats: [type: :boolean, default: true, doc: "Include graph statistics"]
      ]

    alias Arbor.Actions
    alias Arbor.Actions.Memory, as: MemoryHelpers

    @spec taint_roles() :: %{atom() => :control | :data}
    def taint_roles do
      %{prompt: :data, include_stats: :data}
    end

    @impl true
    def run(params, context) do
      ActionObservations.emit_started(__MODULE__, params)

      with {:ok, agent_id} <- MemoryHelpers.extract_agent_id(context, params),
           :ok <- MemoryHelpers.ensure_memory(agent_id) do
        result = %{}

        # Get graph stats if requested
        result =
          if params[:include_stats] != false do
            case Arbor.Memory.KnowledgeOps.knowledge_stats(agent_id) do
              {:ok, stats} -> Map.put(result, :stats, stats)
              reason -> Map.put(result, :stats_error, inspect(reason))
            end
          else
            result
          end

        # Run reflection if prompt provided
        result =
          if params[:prompt] do
            case Arbor.Memory.IdentityOps.reflect(agent_id, params.prompt) do
              {:ok, reflection} -> Map.put(result, :reflection, reflection)
              {:error, reason} -> Map.put(result, :reflection_error, inspect(reason))
            end
          else
            result
          end

        ActionObservations.emit_completed(__MODULE__, %{
          has_stats: Map.has_key?(result, :stats)
        })

        {:ok, result}
      else
        {:error, reason} ->
          ActionObservations.emit_failed(__MODULE__, reason)
          {:error, reason}
      end
    end
  end
end
