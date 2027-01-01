defmodule Arbor.Actions.MemoryIdentity do
  @moduledoc """
  Identity and self-knowledge actions.

  ## Actions

  | Action | Description |
  |--------|-------------|
  | `AddInsight` | Record a self-insight about thinking patterns |
  | `ReadSelf` | Query self-knowledge profile |
  | `IntrospectMemory` | Get memory system statistics |
  """

  # ============================================================================
  # AddInsight
  # ============================================================================

  defmodule AddInsight do
    alias Arbor.Actions.Observations, as: ActionObservations

    @moduledoc """
    Record a self-insight about thinking patterns.

    Categories: capability, personality, trait, value, preference.
    Capabilities are stored with a proficiency score; traits and values
    are added to the SelfKnowledge struct.

    ## Parameters

    | Name | Type | Required | Description |
    |------|------|----------|-------------|
    | `content` | string | yes | The insight content |
    | `category` | string | yes | Category: capability, personality, trait, value, preference |
    | `confidence` | float | no | Confidence score 0.0-1.0 (default: 0.5) |
    | `evidence` | string | no | Evidence supporting the insight |
    """

    use Jido.Action,
      name: "memory_add_insight",
      description:
        "Record a self-insight about your thinking patterns. Categories: capability, personality, trait, value, preference. Required: content, category. Optional: confidence (0.0-1.0), evidence.",
      category: "memory_identity",
      tags: ["memory", "identity", "self-knowledge", "insight"],
      schema: [
        content: [type: :string, required: true, doc: "The insight content"],
        category: [
          type: :string,
          required: true,
          doc: "Category: capability, personality, trait, value, preference"
        ],
        confidence: [type: :float, default: 0.5, doc: "Confidence score 0.0-1.0"],
        evidence: [type: :string, doc: "Evidence supporting the insight"]
      ]

    alias Arbor.Actions.Memory, as: MemoryHelpers

    @spec taint_roles() :: %{atom() => :control | :data}
    def taint_roles do
      %{content: :data, category: :control, confidence: :data, evidence: :data}
    end

    @impl true
    def run(params, context) do
      ActionObservations.emit_started(__MODULE__, params)

      with {:ok, agent_id} <- MemoryHelpers.extract_agent_id(context, params),
           :ok <- MemoryHelpers.ensure_memory(agent_id) do
        category = MemoryHelpers.safe_to_atom(params.category)

        opts =
          [confidence: params[:confidence] || 0.5]
          |> maybe_add_opt(:evidence, params[:evidence])

        case Arbor.Memory.IdentityOps.add_insight(agent_id, params.content, category, opts) do
          {:ok, %Arbor.Memory.SelfKnowledge{} = sk} ->
            ActionObservations.emit_completed(__MODULE__, %{category: category})
            {:ok, %{category: category, stored: true, type: :self_knowledge, version: sk.version}}

          {:ok, node_id} when is_binary(node_id) ->
            ActionObservations.emit_completed(__MODULE__, %{
              category: category,
              node_id: node_id
            })

            {:ok, %{category: category, stored: true, type: :knowledge_node, node_id: node_id}}

          {:error, reason} ->
            ActionObservations.emit_failed(__MODULE__, reason)
            {:error, reason}
        end
      else
        {:error, reason} ->
          ActionObservations.emit_failed(__MODULE__, reason)
          {:error, reason}
      end
    end

    defp maybe_add_opt(opts, _key, nil), do: opts
    defp maybe_add_opt(opts, key, value), do: Keyword.put(opts, key, value)
  end

  # ============================================================================
  # ReadSelf
  # ============================================================================

  defmodule ReadSelf do
    alias Arbor.Actions.Observations, as: ActionObservations

    @moduledoc """
    Query the agent's self-knowledge profile.

    Aspects: memory_system, identity, tools, cognition, capabilities, all.

    ## Parameters

    | Name | Type | Required | Description |
    |------|------|----------|-------------|
    | `aspect` | string | no | Aspect to query (default: all) |
    """

    use Jido.Action,
      name: "memory_read_self",
      description:
        "Query your self-knowledge. Aspects: memory_system, identity, tools, cognition, capabilities, all. Optional: aspect (default all), include_source (include source module paths).",
      category: "memory_identity",
      tags: ["memory", "identity", "self-knowledge", "read"],
      schema: [
        aspect: [
          type: :string,
          default: "all",
          doc: "Aspect to query: memory_system, identity, tools, cognition, capabilities, all"
        ],
        include_source: [
          type: :boolean,
          default: false,
          doc: "Include source module paths in response"
        ]
      ]

    alias Arbor.Actions.Memory, as: MemoryHelpers

    @source_paths %{
      memory_system: "packages/arbor_memory/lib/arbor/memory/knowledge_graph.ex",
      identity: "packages/arbor_memory/lib/arbor/memory/self_knowledge.ex",
      cognition: "packages/arbor_memory/lib/arbor/memory/preferences.ex",
      tools: "apps/arbor_actions/lib/arbor_actions.ex",
      capabilities: "packages/arbor_memory/lib/arbor/memory/self_knowledge.ex"
    }

    @spec taint_roles() :: %{atom() => :control | :data}
    def taint_roles do
      %{aspect: :control, include_source: :data}
    end

    @impl true
    def run(params, context) do
      ActionObservations.emit_started(__MODULE__, params)

      with {:ok, agent_id} <- MemoryHelpers.extract_agent_id(context, params),
           :ok <- MemoryHelpers.ensure_memory(agent_id) do
        aspect = MemoryHelpers.safe_to_atom(params[:aspect] || "all")
        result = Arbor.Memory.IdentityOps.query_self(agent_id, aspect)

        result =
          if params[:include_source] == true do
            source = Map.get(@source_paths, aspect, @source_paths)
            Map.put(%{data: result}, :source_paths, source)
          else
            %{data: result}
          end

        ActionObservations.emit_completed(__MODULE__, %{aspect: aspect})
        {:ok, Map.put(result, :aspect, aspect)}
      else
        {:error, reason} ->
          ActionObservations.emit_failed(__MODULE__, reason)
          {:error, reason}
      end
    end
  end

  # ============================================================================
  # IntrospectMemory
  # ============================================================================

  defmodule IntrospectMemory do
    alias Arbor.Actions.Observations, as: ActionObservations

    @moduledoc """
    Get memory system statistics and configuration.

    Returns knowledge graph stats, index stats, and cognitive preferences.
    """

    use Jido.Action,
      name: "memory_introspect",
      description:
        "View memory system statistics: graph stats, index stats, cognitive preferences, and composition.",
      category: "memory_identity",
      tags: ["memory", "introspect", "stats", "diagnostics"],
      schema: []

    alias Arbor.Actions.Memory, as: MemoryHelpers
    alias Arbor.Memory.IndexOps
    alias Arbor.Memory.KnowledgeOps

    @spec taint_roles() :: %{atom() => :control | :data}
    def taint_roles do
      %{}
    end

    @impl true
    def run(params, context) do
      ActionObservations.emit_started(__MODULE__, params)

      with {:ok, agent_id} <- MemoryHelpers.extract_agent_id(context, params),
           :ok <- MemoryHelpers.ensure_memory(agent_id) do
        result = %{agent_id: agent_id}

        # Knowledge graph stats
        result =
          case Arbor.Memory.KnowledgeOps.knowledge_stats(agent_id) do
            {:ok, stats} -> Map.put(result, :knowledge_graph, stats)
            _ -> result
          end

        # Index stats
        result =
          case IndexOps.index_stats(agent_id) do
            {:ok, stats} -> Map.put(result, :index, stats)
            _ -> result
          end

        # Preferences
        prefs = Arbor.Memory.IdentityOps.inspect_preferences(agent_id)
        result = Map.put(result, :preferences, prefs)

        # Near-threshold nodes (at risk of decay/pruning)
        result =
          case KnowledgeOps.near_threshold_nodes(agent_id, 5) do
            {:ok, at_risk} when at_risk != [] ->
              formatted =
                Enum.map(at_risk, fn node ->
                  %{
                    id: node.id,
                    type: node.type,
                    content: String.slice(node.content || "", 0, 80),
                    relevance: node.relevance
                  }
                end)

              Map.put(result, :near_threshold, formatted)

            _ ->
              result
          end

        ActionObservations.emit_completed(__MODULE__, %{sections: Map.keys(result)})
        {:ok, result}
      else
        {:error, reason} ->
          ActionObservations.emit_failed(__MODULE__, reason)
          {:error, reason}
      end
    end
  end
end
