defmodule Arbor.Memory do
  @moduledoc """
  Lifecycle, admitted operations and private-memory coordination.

  This root initializes and cleans up per-agent memory, authorizes reads and
  mutations, and coordinates private conversations, relationships and event
  content cleanup. Raw indexing, knowledge, goals, working-memory and budget
  operations live in the named modules below.

  ## Identifiers and Admissions

  Lifecycle calls receive opaque agent identifiers. Authorization wrappers
  receive caller and target identifiers. Private-memory calls receive bound
  admissions and retain their existing authorization and provenance checks.

  Resource authorization comes from the configured host provider. Without a valid
  provider, calls reaching that gate fail with `:security_unavailable`; private
  conversations also retain their separate live-admission checks.

  ## Quick Start

      # Initialize memory for an agent
      {:ok, _pid} = Arbor.Memory.init_for_agent("agent_001")

      # Index content
      {:ok, entry_id} = Arbor.Memory.IndexOps.index("agent_001", "Important fact", %{type: :fact})

      # Recall similar content
      {:ok, results} = Arbor.Memory.IndexOps.recall("agent_001", "fact query")

      # Add to knowledge graph
      {:ok, node_id} = Arbor.Memory.KnowledgeOps.add_knowledge("agent_001", %{
        type: :fact,
        content: "The sky is blue"
      })

      # Cleanup when done
      :ok = Arbor.Memory.cleanup_for_agent("agent_001")

  ## Architecture

  The memory system consists of:

  1. **Index** - ETS-backed vector storage for fast semantic search
  2. **KnowledgeGraph** - Semantic network with decay and reinforcement
  3. **Signals** - Transient operational notifications
  4. **Events** - Configured event-log records
  5. **TokenBudget** - Model-agnostic budget allocation

  ## Sub-facades

  Operations are organized into domain sub-facades for maintainability:

  - `Arbor.Memory.IndexOps` - Vector index and embedding operations
  - `Arbor.Memory.KnowledgeOps` - Knowledge graph and consolidation
  - `Arbor.Memory.IdentityOps` - Self-knowledge, preferences, reflection, insights
  - `Arbor.Memory.Intents` - Intent and percept lifecycle, subscriptions and locking
  - `Arbor.Memory.Goals` - Goals and admitted private-goal operations
  - `Arbor.Memory.WorkingMemoryOps` - Working-memory storage, updates and provenance
  - `Arbor.Memory.TokenBudget` - Token estimates, allocation and model context sizes
  - `Arbor.Memory.BackgroundChecks` - Background checks
  - `Arbor.Memory.Proposals` - Proposal review operations
  - `Arbor.Memory.ThinkingOps` - Thinking entry reads and writes
  - `Arbor.Memory.Code` - Learned code patterns

  Code pattern operations are available through `Arbor.Memory.Code`.
  """

  use Boundary,
    top_level?: true,
    deps:
      if(Mix.env() == :test,
        do: [ExUnit, Arbor.Persistence.QueryableStore, Arbor.Signals],
        else: []
      ) ++
        [
          Arbor,
          Arbor.Common.LazyLoader,
          Arbor.Common.PromptSanitizer,
          Arbor.Common.SafeAtom,
          Arbor.Common.Time,
          Arbor.Contracts,
          Arbor.Contracts.Memory,
          Arbor.Historian,
          Arbor.Persistence.BufferedStore,
          Arbor.Persistence.Contracts,
          Arbor.Persistence.Core,
          Arbor.Persistence.Event,
          Arbor.Persistence.EventLog,
          Jason,
          Logger,
          {Mix, :compile},
          {TypedStruct, :compile}
        ],
    exports: [
      BackgroundChecks,
      Code,
      ContextWindow,
      EvalState,
      Goals,
      IdentityOps,
      IndexOps,
      Intents,
      KnowledgeOps,
      Proposals,
      Relationships,
      SelfKnowledge,
      Summarizer,
      ThinkingOps,
      TokenBudget,
      Views,
      WorkingMemory,
      WorkingMemoryOps,
      Ports.AI,
      Ports.DurableProvenance,
      Ports.EgressAuthority,
      Ports.LegacyEmbeddingCleanup,
      Ports.LegacyEmbeddings,
      Ports.ModelCatalogue,
      Ports.PrivateAuthority,
      Ports.RelationshipPersistence,
      Ports.ResourceAuthority,
      Ports.SignalBus,
      Ports.VectorPersistence
    ]

  # Capability scope keys forwarded from the executor context (see
  # `Arbor.Actions.auth_scope/1`): minted capabilities are session/task-bound.
  @auth_scope_keys [:session_id, :task_id, :principal_scope]

  alias Arbor.Memory.{
    Config,
    Events,
    GoalStore,
    GraphOps,
    HybridSearch,
    HybridSearchCore,
    IndexOps,
    IndexSupervisor,
    IntentStore,
    KnowledgeGraph,
    KnowledgeOps,
    PrivateConversations,
    Provenance,
    Signals,
    WorkingMemoryStore
  }

  require Logger

  if Mix.env() == :test do
    @doc false
    @spec restore_runtime_fixture(keyword()) :: :ok | :skipped
    def restore_runtime_fixture(opts \\ []), do: Arbor.Memory.TestBootstrap.start!(opts)
  end

  # ============================================================================
  # Agent Lifecycle
  # ============================================================================

  @doc """
  Initialize memory for an agent.

  Creates an isolated memory index and knowledge graph for the agent.
  Should be called when an agent starts.

  ## Options

  - `:max_entries` - Max entries in the index before LRU eviction
  - `:threshold` - Default similarity threshold for recall
  - `:decay_rate` - How fast knowledge graph nodes decay
  - `:index_enabled` - Whether to enable vector index (default: true)
  - `:graph_enabled` - Whether to enable knowledge graph (default: true)
  - `:reload_persisted` - Reload goals/intents from Postgres (default: false).
    Use `true` when restarting an existing agent to restore persisted state.

  ## Examples

      {:ok, pid} = Arbor.Memory.init_for_agent("agent_001")
      {:ok, pid} = Arbor.Memory.init_for_agent("agent_001", reload_persisted: true)
  """
  @spec init_for_agent(String.t(), keyword()) :: {:ok, pid() | nil} | {:error, term()}
  def init_for_agent(agent_id, opts \\ []) do
    opts = merge_config_defaults(opts)

    index_enabled = Keyword.get(opts, :index_enabled, true)
    graph_enabled = Keyword.get(opts, :graph_enabled, true)

    # Admit durable authority before starting a process owned by this attempt.
    # An unavailable or malformed graph can therefore fail without leaking an index.
    with :ok <- initialize_knowledge_graph(agent_id, opts, graph_enabled),
         {:ok, _pid} = index_result <- initialize_index(agent_id, opts, index_enabled) do
      reload_persisted_memory(agent_id, opts)

      Signals.emit_memory_initialized(agent_id, %{
        index_enabled: index_enabled,
        graph_enabled: graph_enabled
      })

      Logger.debug("Initialized memory for agent #{agent_id}")
      index_result
    end
  end

  @doc """
  Cleanup memory for an agent.

  Stops the index and removes the knowledge graph.
  Should be called when an agent stops.

  ## Examples

      :ok = Arbor.Memory.cleanup_for_agent("agent_001")
  """
  @spec cleanup_for_agent(String.t()) :: :ok
  def cleanup_for_agent(agent_id) do
    IndexSupervisor.stop_index(agent_id)
    :ets.delete(:arbor_memory_graphs, agent_id)
    WorkingMemoryStore.delete_working_memory(agent_id)
    _ = Provenance.delete_agent(agent_id)
    Signals.emit_memory_cleaned_up(agent_id)
    Logger.debug("Cleaned up memory for agent #{agent_id}")
    :ok
  end

  @doc """
  Check if memory is initialized for an agent.

  True when either the ETS index process is running **or** a durable knowledge
  graph exists. Graph survival across restart is not proof that the semantic
  index is running; use `Arbor.Memory.IndexOps.index_running?/1` for that.
  """
  @spec initialized?(String.t()) :: boolean()
  def initialized?(agent_id) do
    IndexSupervisor.has_index?(agent_id) or GraphOps.has_graph?(agent_id)
  end

  # ============================================================================
  # Index Operations (delegated to IndexOps)
  # ============================================================================

  @doc """
  Store a private conversation for the owner of an active, caller-bound admission.

  `embedding_result` must contain a precomputed vector and its provider/model
  descriptor. This operation never calls an embedding provider. The only option
  is the source-owned `:source_id`, required for idempotent committed-pair writes.
  Ownership is derived from Security; caller metadata cannot select it.
  """
  @spec index_private_conversation(term(), String.t(), map(), keyword()) ::
          {:ok, String.t()} | {:error, term()}
  def index_private_conversation(admission, content, embedding_result, opts) do
    PrivateConversations.index(
      admission,
      content,
      embedding_result,
      opts,
      &authorize_private_memory_scope/2
    )
  end

  @doc "Prepare a signed original transcript pair before append. This does not attest commit."
  def prepare_private_conversation_source(admission, pair),
    do: PrivateConversations.prepare_source(admission, pair, &authorize_private_memory_scope/2)

  @doc "Verify an original source and return its verified existing row or pending embedding text."
  def prepare_private_conversation_index(admission, source),
    do:
      PrivateConversations.prepare_source_index(
        admission,
        source,
        &authorize_private_memory_scope/2
      )

  @doc "Index an observed committed source using a strict precomputed vector and original provenance."
  def index_private_conversation_source(admission, source, embedding_result),
    do:
      PrivateConversations.index_source(
        admission,
        source,
        embedding_result,
        &authorize_private_memory_scope/2
      )

  @doc """
  Recall private conversations using an active, caller-bound admission.

  Accepts only a precomputed query embedding result and `:limit` / `:threshold`
  options. The owner is the authenticated agent/human pair, across engagements.
  Persisted records must verify against the current persisted system root.
  SQLite's local cosine fallback examines at most 1,000 records in that owner's
  namespace; it never sends text or vectors to an embedding provider.
  """
  @spec recall_private_conversations(term(), map(), keyword()) ::
          {:ok, [map()]} | {:error, term()}
  def recall_private_conversations(admission, embedding_result, opts \\ []) do
    PrivateConversations.recall(
      admission,
      embedding_result,
      opts,
      &authorize_private_memory_scope/2
    )
  end

  defp authorize_private_memory_scope(scope, operation) do
    case authorize(
           scope.agent_id,
           operation,
           scope.agent_id,
           session_id: scope.session_id,
           task_id: scope.turn_id
         ) do
      :ok -> :ok
      {:error, reason} -> {:error, {:unauthorized, reason}}
      _ -> {:error, :private_memory_unauthorized}
    end
  end

  # ============================================================================
  # Knowledge Graph Operations (delegated to KnowledgeOps)
  # ============================================================================

  # ============================================================================
  # Admitted private relationship operations
  # ============================================================================

  @doc "Read the admitted pair's verified private relationship projection and exact update fence."
  defdelegate get_private_relationship(admission), to: Arbor.Memory.PrivateRelationships, as: :get

  @doc "Apply an explicit focus directive from this admitted turn's committed transcript source."
  defdelegate apply_private_relationship_source(admission, source, expected_fence),
    to: Arbor.Memory.PrivateRelationships,
    as: :apply_source

  # ============================================================================
  # Exact-agent event content (Voice C4D)
  # ============================================================================

  @doc """
  Delete retained dual-emitted event content for exactly one agent.

  Thin facade for `Arbor.Memory.Events.delete_agent_content/2`. Composes
  Signals retained Memory content, the local `:memory_events` EventLog,
  Historian complete-history for stream `memory:<agent_id>`, and the configured
  maintenance archive under one outer deadline. Callers never supply a raw
  stream id, backend, name, Repo, or process. Does not fence concurrent writers
  (later C3I1B ownership).
  """
  @spec delete_agent_event_content(String.t()) :: Events.delete_agent_content_result()
  @spec delete_agent_event_content(String.t(), keyword()) :: Events.delete_agent_content_result()
  def delete_agent_event_content(agent_id, opts \\ []),
    do: Events.delete_agent_content(agent_id, opts)

  @doc """
  Read-only check that retained event content for one agent is absent on all
  four authorities.

  Thin facade for `Arbor.Memory.Events.agent_content_absent?/2`. Any
  authoritative present result is sufficient for `{:ok, false}`; `{:ok, true}`
  requires all four authorities to prove absence.
  """
  @spec agent_event_content_absent?(String.t()) :: Events.agent_content_absent_result()
  @spec agent_event_content_absent?(String.t(), keyword()) :: Events.agent_content_absent_result()
  def agent_event_content_absent?(agent_id, opts \\ []),
    do: Events.agent_content_absent?(agent_id, opts)

  # ============================================================================
  # Authorized API (for agent callers — facade-level authorization)
  # ============================================================================

  @doc """
  Initialize memory for an agent with authorization check.

  The configured host authorizes the `:init` operation for the target agent.

  ## Parameters

  - `caller_id` - The ID of the entity requesting the operation
  - `agent_id` - The agent whose memory is being initialized
  - `opts` - Options passed to `init_for_agent/2`
  """
  @spec authorize_init(String.t(), String.t(), keyword()) ::
          {:ok, pid()} | {:error, {:unauthorized, term()} | term()}
  def authorize_init(caller_id, agent_id, opts \\ []) do
    case authorize(caller_id, :init, agent_id) do
      :ok -> init_for_agent(agent_id, opts)
      {:error, reason} -> {:error, {:unauthorized, reason}}
    end
  end

  @doc """
  Cleanup memory for an agent with authorization check.

  The configured host authorizes the `:cleanup` operation for the target agent.
  """
  @spec authorize_cleanup(String.t(), String.t()) ::
          :ok | {:error, {:unauthorized, term()}}
  def authorize_cleanup(caller_id, agent_id) do
    case authorize(caller_id, :cleanup, agent_id) do
      :ok -> cleanup_for_agent(agent_id)
      {:error, reason} -> {:error, {:unauthorized, reason}}
    end
  end

  @doc """
  Index content into memory with authorization check.

  The configured host authorizes the `:write` operation for the target agent.

  ## Parameters

  - `caller_id` - The ID of the entity requesting the operation
  - `agent_id` - The agent whose memory is being written
  - `content` - The content to index
  - `metadata` - Metadata map
  - `opts` - Options passed to `index/4`
  """
  @spec authorize_index(String.t(), String.t(), String.t(), map(), keyword()) ::
          {:ok, term()} | {:error, {:unauthorized, term()} | term()}
  def authorize_index(caller_id, agent_id, content, metadata \\ %{}, opts \\ []) do
    case authorize(caller_id, :write, agent_id) do
      :ok -> IndexOps.index(agent_id, content, metadata, opts)
      {:error, reason} -> {:error, {:unauthorized, reason}}
    end
  end

  @doc """
  Recall from memory with authorization check.

  The configured host authorizes the `:read` operation for the target agent.
  """
  @spec authorize_recall(String.t(), String.t(), String.t(), keyword()) ::
          {:ok, term()} | {:error, {:unauthorized, term()} | term()}
  def authorize_recall(caller_id, agent_id, query, opts \\ []) do
    {scope, opts} = Keyword.split(opts, @auth_scope_keys)

    case authorize(caller_id, :read, agent_id, scope) do
      :ok -> IndexOps.recall(agent_id, query, opts)
      {:error, reason} -> {:error, {:unauthorized, reason}}
    end
  end

  @doc """
  Search knowledge graph with authorization check.

  The configured host authorizes the `:search` operation for the target agent.
  """
  @spec authorize_search(String.t(), String.t(), String.t(), keyword()) ::
          {:ok, term()} | {:error, {:unauthorized, term()} | term()}
  def authorize_search(caller_id, agent_id, query, opts \\ []) do
    case authorize(caller_id, :search, agent_id) do
      :ok -> GraphOps.search_knowledge(agent_id, query, opts)
      {:error, reason} -> {:error, {:unauthorized, reason}}
    end
  end

  @doc """
  Explicit experimental hybrid search of an agent's authoritative knowledge graph.

  Requires current host-supplied `:search` authority and separate egress approval.
  Disabled unless source-owned `:hybrid_knowledge_search` configuration is enabled.
  No tool or private Session wiring is implied. Returns measured results with
  unchanged source nodes and provenance; no quality or human-ownership guarantee.
  """
  @spec authorize_hybrid_search(String.t(), String.t(), String.t(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def authorize_hybrid_search(caller_id, agent_id, query, opts \\ []) do
    with :ok <- HybridSearchCore.validate_request(caller_id, agent_id, query, opts) do
      authorize = fn ->
        case authorize(caller_id, :search, agent_id) do
          :ok -> :ok
          {:error, reason} -> {:error, {:unauthorized, reason}}
          _ -> {:error, :hybrid_search_authorization_refused}
        end
      end

      with :ok <- authorize.() do
        HybridSearch.search(caller_id, agent_id, query, opts, authorize)
      end
    end
  end

  @doc """
  Read working memory with authorization check.

  The configured host authorizes the `:read` operation for the target agent.
  """
  @spec authorize_read(String.t(), String.t(), keyword()) ::
          {:ok, term()} | {:error, {:unauthorized, term()} | term()}
  def authorize_read(caller_id, agent_id, opts \\ []) do
    case authorize(caller_id, :read, agent_id) do
      :ok -> WorkingMemoryStore.load_working_memory(agent_id, opts)
      {:error, reason} -> {:error, {:unauthorized, reason}}
    end
  end

  @doc """
  Save working memory with authorization check.

  The configured host authorizes the `:write` operation for the target agent.
  """
  @spec authorize_write(String.t(), String.t(), term()) ::
          {:ok, term()} | {:error, {:unauthorized, term()} | term()}
  def authorize_write(caller_id, agent_id, working_memory) do
    case authorize(caller_id, :write, agent_id) do
      :ok -> WorkingMemoryStore.save_working_memory(agent_id, working_memory)
      {:error, reason} -> {:error, {:unauthorized, reason}}
    end
  end

  @doc """
  Add knowledge to the graph with authorization check.

  The configured host authorizes the `:write` operation for the target agent.
  """
  @spec authorize_add_knowledge(String.t(), String.t(), map()) ::
          {:ok, term()} | {:error, {:unauthorized, term()} | term()}
  def authorize_add_knowledge(caller_id, agent_id, node_data) do
    case authorize(caller_id, :write, agent_id) do
      :ok -> KnowledgeOps.add_knowledge(agent_id, node_data)
      {:error, reason} -> {:error, {:unauthorized, reason}}
    end
  end

  @doc """
  Add knowledge to the graph with authorization check, additionally
  reporting whether the node was newly created or matched an existing
  exact-content duplicate.

  The configured host authorizes the `:write` operation for the target agent.
  """
  @spec authorize_add_knowledge_with_outcome(String.t(), String.t(), map(), keyword()) ::
          {:ok, String.t(), :created | :deduplicated | :unknown}
          | {:error, {:unauthorized, term()} | term()}
  def authorize_add_knowledge_with_outcome(caller_id, agent_id, node_data, opts \\ []) do
    case authorize(
           caller_id,
           :write,
           agent_id,
           Keyword.take(opts, @auth_scope_keys)
         ) do
      :ok -> KnowledgeOps.add_knowledge_with_outcome(agent_id, node_data)
      {:error, reason} -> {:error, {:unauthorized, reason}}
    end
  end

  # ============================================================================
  # Private Helpers
  # ============================================================================

  # Resolve the trusted host binding for each authorization invocation, including
  # repeated hybrid/private checks. Keep provider exceptions and result handling
  # at their existing caller boundaries.
  defp authorize(caller_id, operation, agent_id, opts \\ [])

  defp authorize(caller_id, operation, agent_id, opts)
       when operation in [:init, :cleanup, :read, :write, :search] do
    provider = Config.resource_authority_provider()

    if is_atom(provider) and provider not in [nil, true, false] and
         Code.ensure_loaded?(provider) and
         function_exported?(provider, :authorize_operation, 4) do
      apply(provider, :authorize_operation, [caller_id, operation, agent_id, opts])
    else
      {:error, :security_unavailable}
    end
  end

  defp authorize(_caller_id, _operation, _agent_id, _opts),
    do: {:error, :unsupported_memory_operation}

  defp merge_config_defaults(opts) do
    defaults = [
      max_entries: Application.get_env(:arbor_memory, :index_max_entries, 10_000),
      threshold: Application.get_env(:arbor_memory, :index_default_threshold, 0.3),
      decay_rate: Application.get_env(:arbor_memory, :kg_default_decay_rate, 0.10),
      max_nodes_per_type: Application.get_env(:arbor_memory, :kg_max_nodes_per_type, 500)
    ]

    Keyword.merge(defaults, opts)
  end

  defp initialize_knowledge_graph(_agent_id, _opts, false), do: :ok

  defp initialize_knowledge_graph(agent_id, opts, true) do
    case GraphOps.load_persisted_graph(agent_id) do
      {:ok, %KnowledgeGraph{}} ->
        :ok

      {:ok, _invalid_graph} ->
        {:error, :invalid_graph}

      {:error, :not_found} ->
        graph = KnowledgeGraph.new(agent_id, opts)
        GraphOps.save_graph(agent_id, graph)

      {:error, _reason} = error ->
        error
    end
  end

  defp initialize_index(_agent_id, _opts, false), do: {:ok, nil}
  defp initialize_index(agent_id, opts, true), do: IndexSupervisor.start_index(agent_id, opts)

  defp reload_persisted_memory(agent_id, opts) do
    if Keyword.get(opts, :reload_persisted, false) do
      GoalStore.reload_for_agent(agent_id)
      IntentStore.reload_for_agent(agent_id)
    end

    :ok
  end
end
