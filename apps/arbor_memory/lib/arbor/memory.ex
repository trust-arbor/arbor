defmodule Arbor.Memory do
  @moduledoc """
  Public API facade for the Arbor memory system.

  Provides a unified interface for all memory operations, including:
  - Vector-based semantic search (Index)
  - Semantic knowledge graph (KnowledgeGraph)
  - Token budget management (TokenBudget)
  - Signal emissions and event logging

  ## Agent-Agnostic Design

  All functions take `agent_id` as the first parameter. The facade is completely
  agent-type agnostic — whether the caller is a native Jido agent (direct Elixir
  call) or a bridged agent (via gateway HTTP), the same functions are used.

  ## Quick Start

      # Initialize memory for an agent
      {:ok, _pid} = Arbor.Memory.init_for_agent("agent_001")

      # Index content
      {:ok, entry_id} = Arbor.Memory.index("agent_001", "Important fact", %{type: :fact})

      # Recall similar content
      {:ok, results} = Arbor.Memory.recall("agent_001", "fact query")

      # Add to knowledge graph
      {:ok, node_id} = Arbor.Memory.add_knowledge("agent_001", %{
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
  4. **Events** - Permanent history records
  5. **TokenBudget** - Model-agnostic budget allocation

  ## Sub-facades

  Operations are organized into domain sub-facades for maintainability:

  - `Arbor.Memory.IndexOps` - Vector index and embedding operations
  - `Arbor.Memory.KnowledgeOps` - Knowledge graph and consolidation
  - `Arbor.Memory.IdentityOps` - Self-knowledge, preferences, reflection, insights
  - `Arbor.Memory.GoalIntentOps` - Goals, intents, percepts, bridge
  - `Arbor.Memory.SessionOps` - Working memory, context, chat, thinking, code, proposals

  All functions remain accessible via `Arbor.Memory` for backward compatibility.
  """

  # Capability scope keys forwarded from the executor context (see
  # `Arbor.Actions.auth_scope/1`): minted capabilities are session/task-bound.
  @auth_scope_keys [:session_id, :task_id, :principal_scope]

  alias Arbor.Common.SkillLibrary

  alias Arbor.Memory.{
    Events,
    GoalIntentOps,
    GoalStore,
    GraphOps,
    HybridSearch,
    HybridSearchCore,
    IdentityOps,
    IndexOps,
    IndexSupervisor,
    IntentStore,
    KnowledgeGraph,
    KnowledgeOps,
    PrivateConversations,
    Provenance,
    SessionOps,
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
  index is running; use `index_running?/1` for that.
  """
  @spec initialized?(String.t()) :: boolean()
  def initialized?(agent_id) do
    IndexSupervisor.has_index?(agent_id) or GraphOps.has_graph?(agent_id)
  end

  @doc """
  True when this agent's semantic index process is alive.

  Distinct from `initialized?/1`: a persisted knowledge graph makes
  `initialized?/1` true after restart even though the ETS index is gone.
  """
  @spec index_running?(String.t()) :: boolean()
  def index_running?(agent_id), do: IndexSupervisor.has_index?(agent_id)

  # ============================================================================
  # Index Operations (delegated to IndexOps)
  # ============================================================================

  defdelegate index(agent_id, content, metadata \\ %{}, opts \\ []), to: IndexOps
  defdelegate recall(agent_id, query, opts \\ []), to: IndexOps
  defdelegate batch_index(agent_id, items, opts \\ []), to: IndexOps
  defdelegate index_stats(agent_id), to: IndexOps

  defdelegate store_embedding(agent_id, content, embedding, metadata \\ %{}, opts \\ []),
    to: IndexOps

  defdelegate search_embeddings(agent_id, query_embedding, opts \\ []), to: IndexOps
  defdelegate embedding_stats(agent_id), to: IndexOps
  defdelegate warm_index_cache(agent_id, opts \\ []), to: IndexOps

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
    case authorize_self_scoped_memory(
           scope.agent_id,
           Atom.to_string(operation),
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

  defdelegate add_knowledge(agent_id, node_data), to: KnowledgeOps
  defdelegate add_knowledge_with_outcome(agent_id, node_data), to: KnowledgeOps

  defdelegate link_knowledge(agent_id, source_id, target_id, relationship, opts \\ []),
    to: KnowledgeOps

  defdelegate reinforce_knowledge(agent_id, node_id), to: KnowledgeOps
  defdelegate search_knowledge(agent_id, query, opts \\ []), to: KnowledgeOps
  defdelegate find_knowledge_by_name(agent_id, name), to: KnowledgeOps
  defdelegate get_pending_proposals(agent_id), to: KnowledgeOps
  defdelegate approve_pending(agent_id, pending_id), to: KnowledgeOps
  defdelegate reject_pending(agent_id, pending_id), to: KnowledgeOps
  defdelegate knowledge_stats(agent_id), to: KnowledgeOps
  defdelegate cascade_recall(agent_id, node_id, boost_amount, opts \\ []), to: KnowledgeOps
  defdelegate near_threshold_nodes(agent_id, count \\ 10), to: KnowledgeOps
  defdelegate consolidate(agent_id, opts \\ []), to: KnowledgeOps
  defdelegate run_consolidation(agent_id, opts \\ []), to: KnowledgeOps
  defdelegate should_consolidate?(agent_id, opts \\ []), to: KnowledgeOps
  defdelegate preview_consolidation(agent_id, opts \\ []), to: KnowledgeOps
  defdelegate export_knowledge_graph(agent_id), to: KnowledgeOps
  defdelegate import_knowledge_graph(agent_id, graph_map), to: KnowledgeOps

  # ============================================================================
  # Identity Operations (delegated to IdentityOps)
  # ============================================================================

  defdelegate get_self_knowledge(agent_id), to: IdentityOps

  @doc """
  Remove duplicate self-knowledge entries for an agent.

  Returns the number of candidate entries removed, or zero when no
  self-knowledge exists. A positive count means a best-effort save was
  attempted; it does not guarantee durable persistence. The `:threshold`
  option is passed through to Memory's deduplicator.
  """
  @spec deduplicate_self_knowledge(String.t(), keyword()) :: non_neg_integer()
  defdelegate deduplicate_self_knowledge(agent_id, opts), to: IdentityOps

  @doc """
  Make a best-effort synchronous snapshot of the current self-knowledge.

  Returns `nil` if no self-knowledge exists. An `:ok` result can also mean the
  durable store was unavailable; earlier asynchronous writes may still finish
  after this call.
  """
  @spec persist_self_knowledge_snapshot(String.t()) :: :ok | {:error, term()} | nil
  defdelegate persist_self_knowledge_snapshot(agent_id), to: IdentityOps

  defdelegate serialize_self_knowledge(sk), to: IdentityOps
  defdelegate summarize_self_knowledge(sk), to: IdentityOps
  defdelegate add_insight(agent_id, content, category, opts \\ []), to: IdentityOps
  defdelegate query_self(agent_id, aspect), to: IdentityOps
  defdelegate apply_accepted_change(agent_id, metadata), to: IdentityOps
  defdelegate consolidate_identity(agent_id, opts \\ []), to: IdentityOps
  defdelegate rollback_identity(agent_id, version \\ :previous), to: IdentityOps
  defdelegate identity_history(agent_id, opts \\ []), to: IdentityOps
  defdelegate get_preferences(agent_id), to: IdentityOps
  defdelegate adjust_preference(agent_id, param, value, opts \\ []), to: IdentityOps
  defdelegate pin_memory(agent_id, memory_id, opts \\ []), to: IdentityOps
  defdelegate unpin_memory(agent_id, memory_id), to: IdentityOps
  defdelegate serialize_preferences(prefs), to: IdentityOps
  defdelegate deserialize_preferences(data), to: IdentityOps
  defdelegate inspect_preferences(agent_id), to: IdentityOps
  defdelegate introspect_preferences(agent_id), to: IdentityOps
  defdelegate set_context_preference(agent_id, key, value), to: IdentityOps
  defdelegate get_context_preference(agent_id, key, default \\ nil), to: IdentityOps
  defdelegate save_preferences_for_agent(agent_id, prefs), to: IdentityOps
  defdelegate periodic_reflection(agent_id), to: IdentityOps
  defdelegate reflect(agent_id, prompt, opts \\ []), to: IdentityOps
  defdelegate deep_reflect(agent_id, opts \\ []), to: IdentityOps
  defdelegate reflection_history(agent_id, opts \\ []), to: IdentityOps
  defdelegate detect_insights(agent_id, opts \\ []), to: IdentityOps
  defdelegate detect_and_queue_insights(agent_id, opts \\ []), to: IdentityOps
  defdelegate detect_working_memory_insights(agent_id, opts \\ []), to: IdentityOps

  # ============================================================================
  # Goal & Intent Operations (delegated to GoalIntentOps)
  # ============================================================================

  defdelegate add_goal(agent_id, goal), to: GoalIntentOps
  defdelegate get_active_goals(agent_id), to: GoalIntentOps
  defdelegate put_private_goal(admission, goal_id, attrs), to: GoalStore
  defdelegate get_private_active_goals(admission), to: GoalStore
  defdelegate private_goal_context(admission, model), to: GoalStore
  defdelegate get_all_goals(agent_id), to: GoalIntentOps
  defdelegate get_goal(agent_id, goal_id), to: GoalIntentOps
  defdelegate update_goal_progress(agent_id, goal_id, progress), to: GoalIntentOps
  defdelegate achieve_goal(agent_id, goal_id), to: GoalIntentOps
  defdelegate abandon_goal(agent_id, goal_id, reason \\ nil), to: GoalIntentOps
  defdelegate fail_goal(agent_id, goal_id, reason \\ nil), to: GoalIntentOps
  defdelegate update_goal_metadata(agent_id, goal_id, metadata), to: GoalIntentOps
  defdelegate add_goal_note(agent_id, goal_id, note), to: GoalIntentOps
  defdelegate export_all_goals(agent_id), to: GoalIntentOps
  defdelegate export_all_goals_exact(agent_id), to: GoalStore
  defdelegate export_goal_provenance_snapshot(agent_id), to: GoalStore
  defdelegate validate_goal_provenance_snapshot(agent_id, snapshot), to: GoalStore
  defdelegate import_goal_provenance_snapshot(agent_id, snapshot), to: GoalStore
  defdelegate goal_provenance_snapshot?(snapshot), to: GoalStore
  defdelegate validate_goal_import(agent_id, goal_maps), to: GoalStore
  defdelegate import_goals(agent_id, goal_maps), to: GoalIntentOps
  defdelegate get_goal_tree(agent_id, goal_id), to: GoalIntentOps
  defdelegate record_intent(agent_id, intent), to: GoalIntentOps
  defdelegate recent_intents(agent_id, opts \\ []), to: GoalIntentOps
  defdelegate record_percept(agent_id, percept), to: GoalIntentOps
  defdelegate recent_percepts(agent_id, opts \\ []), to: GoalIntentOps
  defdelegate get_percept_for_intent(agent_id, intent_id), to: GoalIntentOps
  defdelegate pending_intents_for_goal(agent_id, goal_id), to: GoalIntentOps
  defdelegate get_intent(agent_id, intent_id), to: GoalIntentOps
  defdelegate pending_intentions(agent_id, opts \\ []), to: GoalIntentOps
  defdelegate lock_intent(agent_id, intent_id), to: GoalIntentOps
  defdelegate complete_intent(agent_id, intent_id), to: GoalIntentOps
  defdelegate fail_intent(agent_id, intent_id, reason \\ "unknown"), to: GoalIntentOps
  defdelegate block_intent(agent_id, intent_id, reason), to: GoalIntentOps
  defdelegate unlock_stale_intents(agent_id, timeout_ms \\ 60_000), to: GoalIntentOps

  @doc """
  Prune stale pending and blocked intents, returning the count or store error.

  Blocked intent age starts at the block timestamp when present, otherwise at
  creation. A nonpositive age is rejected by the store.
  """
  @spec prune_stale_intents(String.t(), pos_integer()) ::
          non_neg_integer()
          | {:error, :invalid_request | :store_unavailable | :commit_outcome_unknown}
  defdelegate prune_stale_intents(agent_id, max_age_ms), to: GoalIntentOps
  defdelegate export_pending_intents(agent_id), to: GoalIntentOps
  defdelegate import_intents(agent_id, intent_maps), to: GoalIntentOps
  defdelegate emit_intent(agent_id, intent), to: GoalIntentOps
  defdelegate emit_percept(agent_id, percept), to: GoalIntentOps
  defdelegate execute_and_wait(agent_id, intent, opts \\ []), to: GoalIntentOps
  defdelegate subscribe_to_intents(agent_id, handler), to: GoalIntentOps
  defdelegate subscribe_to_percepts(agent_id, handler), to: GoalIntentOps

  # ============================================================================
  # Session Operations (delegated to SessionOps)
  # ============================================================================

  defdelegate get_working_memory(agent_id), to: SessionOps
  @doc "Current approved active skill versions and builtin pins for execution qualification."
  def skill_version_manifest(agent_id) when is_binary(agent_id) do
    entries =
      case get_working_memory(agent_id) do
        %{active_skills: skills} -> skills
        nil -> []
        _ -> []
      end

    SkillLibrary.version_manifest(agent_id, entries)
  rescue
    _ -> {:error, :skill_manifest_unavailable}
  catch
    _, _ -> {:error, :skill_manifest_unavailable}
  end

  defdelegate new_working_memory(agent_id), to: Arbor.Memory.WorkingMemory, as: :new

  defdelegate activate_working_memory_skill(wm, skill),
    to: Arbor.Memory.WorkingMemory,
    as: :activate_skill

  defdelegate save_working_memory(agent_id, working_memory), to: SessionOps
  defdelegate load_working_memory(agent_id, opts \\ []), to: SessionOps

  @doc """
  Apply model-authored notes to working memory as thoughts, not semantic facts.

  Accepts a turn map containing `memory_notes` (including the `session.` prefix),
  a list of note strings/maps, or nil. Reports actual applied transformations,
  skipped invalid/empty inputs, and storage errors. Normal working-memory
  retention still applies; `applied_count` is not a retained-row count.
  """
  @spec index_memory_notes(String.t(), term()) ::
          {:ok, Arbor.Memory.WorkingMemoryUpdates.report()}
          | {:error, Arbor.Memory.WorkingMemoryUpdates.report()}
  defdelegate index_memory_notes(agent_id, turn_data_or_notes),
    to: Arbor.Memory.WorkingMemoryUpdates,
    as: :index_notes

  @doc """
  Apply validated model notes, concerns and curiosity in one working-memory save.

  Empty or wholly invalid inputs perform no read or write. A failed authoritative
  read is never replaced with a fresh value, and save failures are returned.
  """
  @spec apply_working_memory_updates(String.t(), map()) ::
          {:ok, Arbor.Memory.WorkingMemoryUpdates.report()}
          | {:error, Arbor.Memory.WorkingMemoryUpdates.report()}
  defdelegate apply_working_memory_updates(agent_id, updates),
    to: Arbor.Memory.WorkingMemoryUpdates,
    as: :apply_updates

  defdelegate delete_working_memory(agent_id), to: SessionOps
  defdelegate export_working_memory_provenance_snapshot(agent_id), to: SessionOps

  defdelegate validate_working_memory_provenance_snapshot(agent_id, snapshot),
    to: SessionOps

  defdelegate import_working_memory_provenance_snapshot(agent_id, snapshot),
    to: SessionOps

  defdelegate working_memory_provenance_snapshot?(snapshot), to: SessionOps
  defdelegate serialize_working_memory(wm), to: SessionOps
  defdelegate deserialize_working_memory(data), to: SessionOps
  defdelegate new_context_window(agent_id, opts \\ []), to: SessionOps
  defdelegate add_context_entry(window, type, content), to: SessionOps
  defdelegate serialize_context_window(window), to: SessionOps
  defdelegate deserialize_context_window(data), to: SessionOps
  defdelegate context_should_summarize?(window), to: SessionOps
  defdelegate context_entry_count(window), to: SessionOps
  defdelegate context_to_prompt_text(window), to: SessionOps
  defdelegate let_me_recall(agent_id, query, opts \\ []), to: SessionOps
  defdelegate build_context(working_memory, opts \\ []), to: SessionOps
  defdelegate summarize(agent_id, text, opts \\ []), to: SessionOps
  defdelegate assess_complexity(text), to: SessionOps
  defdelegate resolve_budget(budget, context_size), to: SessionOps
  defdelegate resolve_budget_for_model(budget, model_id), to: SessionOps
  defdelegate estimate_tokens(text), to: SessionOps
  defdelegate model_context_size(model_id), to: SessionOps
  defdelegate get_relationship(agent_id, relationship_id), to: SessionOps
  defdelegate get_relationship_by_name(agent_id, name), to: SessionOps
  @doc "Read the admitted pair's verified private relationship projection and exact update fence."
  defdelegate get_private_relationship(admission), to: Arbor.Memory.PrivateRelationships, as: :get

  @doc "Apply an explicit focus directive from this admitted turn's committed transcript source."
  defdelegate apply_private_relationship_source(admission, source, expected_fence),
    to: Arbor.Memory.PrivateRelationships,
    as: :apply_source

  defdelegate get_primary_relationship(agent_id), to: SessionOps
  defdelegate save_relationship(agent_id, relationship), to: SessionOps
  defdelegate add_moment(agent_id, relationship_id, summary, opts \\ []), to: SessionOps
  defdelegate list_relationships(agent_id, opts \\ []), to: SessionOps
  defdelegate delete_relationship(agent_id, relationship_id), to: SessionOps
  defdelegate delete_all_relationships(agent_id), to: SessionOps
  defdelegate relationships_absent?(agent_id), to: SessionOps
  defdelegate run_background_checks(agent_id, opts \\ []), to: SessionOps
  defdelegate analyze_memory_patterns(agent_id), to: SessionOps
  defdelegate get_proposal(agent_id, proposal_id), to: SessionOps
  defdelegate create_proposal(agent_id, type, data), to: SessionOps
  defdelegate get_proposals(agent_id, opts \\ []), to: SessionOps
  defdelegate accept_proposal(agent_id, proposal_id), to: SessionOps
  defdelegate reject_proposal(agent_id, proposal_id, opts \\ []), to: SessionOps
  defdelegate defer_proposal(agent_id, proposal_id), to: SessionOps
  defdelegate accept_all_proposals(agent_id, type \\ nil), to: SessionOps
  defdelegate proposal_stats(agent_id), to: SessionOps
  defdelegate analyze_action_patterns(action_history, opts \\ []), to: SessionOps
  defdelegate analyze_and_queue_learnings(agent_id, history, opts \\ []), to: SessionOps
  defdelegate run_preconscious_check(agent_id, opts \\ []), to: SessionOps
  defdelegate configure_preconscious(agent_id, opts), to: SessionOps
  defdelegate read_self(agent_id, aspect \\ :all, opts \\ []), to: SessionOps

  @doc """
  True when Memory's registered Thinking owner process is running.

  This does not guarantee that a later thinking write will be admitted or
  persisted.
  """
  @spec thinking_running?() :: boolean()
  defdelegate thinking_running?(), to: SessionOps

  defdelegate record_thinking(agent_id, text, opts \\ []), to: SessionOps
  defdelegate recent_thinking(agent_id, opts \\ []), to: SessionOps
  defdelegate extract_thinking(response, provider, opts \\ []), to: SessionOps

  defdelegate extract_and_record_thinking(agent_id, response, provider, opts \\ []),
    to: SessionOps

  defdelegate store_code(agent_id, params), to: SessionOps
  defdelegate find_code_by_purpose(agent_id, query), to: SessionOps
  defdelegate get_code(agent_id, entry_id), to: SessionOps
  defdelegate delete_code(agent_id, entry_id), to: SessionOps
  defdelegate list_code(agent_id, opts \\ []), to: SessionOps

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

  Verifies the caller has the `arbor://memory/init/{agent_id}` capability.

  ## Parameters

  - `caller_id` - The ID of the entity requesting the operation
  - `agent_id` - The agent whose memory is being initialized
  - `opts` - Options passed to `init_for_agent/2`
  """
  @spec authorize_init(String.t(), String.t(), keyword()) ::
          {:ok, pid()} | {:error, {:unauthorized, term()} | term()}
  def authorize_init(caller_id, agent_id, opts \\ []) do
    case authorize(caller_id, "arbor://memory/init/#{agent_id}") do
      :ok -> init_for_agent(agent_id, opts)
      {:error, reason} -> {:error, {:unauthorized, reason}}
    end
  end

  @doc """
  Cleanup memory for an agent with authorization check.

  Verifies the caller has the `arbor://memory/cleanup/{agent_id}` capability.
  """
  @spec authorize_cleanup(String.t(), String.t()) ::
          :ok | {:error, {:unauthorized, term()}}
  def authorize_cleanup(caller_id, agent_id) do
    case authorize(caller_id, "arbor://memory/cleanup/#{agent_id}") do
      :ok -> cleanup_for_agent(agent_id)
      {:error, reason} -> {:error, {:unauthorized, reason}}
    end
  end

  @doc """
  Index content into memory with authorization check.

  Verifies the caller has the `arbor://memory/write/{agent_id}` capability.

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
    case authorize_self_scoped_memory(caller_id, "write", agent_id) do
      :ok -> index(agent_id, content, metadata, opts)
      {:error, reason} -> {:error, {:unauthorized, reason}}
    end
  end

  @doc """
  Recall from memory with authorization check.

  Verifies the caller has the `arbor://memory/read/{agent_id}` capability.
  """
  @spec authorize_recall(String.t(), String.t(), String.t(), keyword()) ::
          {:ok, term()} | {:error, {:unauthorized, term()} | term()}
  def authorize_recall(caller_id, agent_id, query, opts \\ []) do
    {scope, opts} = Keyword.split(opts, @auth_scope_keys)

    case authorize_self_scoped_memory(caller_id, "read", agent_id, scope) do
      :ok -> recall(agent_id, query, opts)
      {:error, reason} -> {:error, {:unauthorized, reason}}
    end
  end

  @doc """
  Search knowledge graph with authorization check.

  Verifies the caller has the `arbor://memory/search/{agent_id}` capability.
  """
  @spec authorize_search(String.t(), String.t(), String.t(), keyword()) ::
          {:ok, term()} | {:error, {:unauthorized, term()} | term()}
  def authorize_search(caller_id, agent_id, query, opts \\ []) do
    case authorize_self_scoped_memory(caller_id, "search", agent_id) do
      :ok -> search_knowledge(agent_id, query, opts)
      {:error, reason} -> {:error, {:unauthorized, reason}}
    end
  end

  @doc """
  Explicit experimental hybrid search of an agent's authoritative knowledge graph.

  Requires current `arbor://memory/search` authority and separate egress approval.
  Disabled unless source-owned `:hybrid_knowledge_search` configuration is enabled.
  No tool or private Session wiring is implied. Returns measured results with
  unchanged source nodes and provenance; no quality or human-ownership guarantee.
  """
  @spec authorize_hybrid_search(String.t(), String.t(), String.t(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def authorize_hybrid_search(caller_id, agent_id, query, opts \\ []) do
    with :ok <- HybridSearchCore.validate_request(caller_id, agent_id, query, opts) do
      authorize = fn ->
        case authorize_self_scoped_memory(caller_id, "search", agent_id) do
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

  Verifies the caller has the `arbor://memory/read/{agent_id}` capability.
  """
  @spec authorize_read(String.t(), String.t(), keyword()) ::
          {:ok, term()} | {:error, {:unauthorized, term()} | term()}
  def authorize_read(caller_id, agent_id, opts \\ []) do
    case authorize_self_scoped_memory(caller_id, "read", agent_id) do
      :ok -> load_working_memory(agent_id, opts)
      {:error, reason} -> {:error, {:unauthorized, reason}}
    end
  end

  @doc """
  Save working memory with authorization check.

  Verifies the caller has the `arbor://memory/write/{agent_id}` capability.
  """
  @spec authorize_write(String.t(), String.t(), term()) ::
          {:ok, term()} | {:error, {:unauthorized, term()} | term()}
  def authorize_write(caller_id, agent_id, working_memory) do
    case authorize_self_scoped_memory(caller_id, "write", agent_id) do
      :ok -> save_working_memory(agent_id, working_memory)
      {:error, reason} -> {:error, {:unauthorized, reason}}
    end
  end

  @doc """
  Add knowledge to the graph with authorization check.

  Verifies the caller has the `arbor://memory/write/{agent_id}` capability.
  """
  @spec authorize_add_knowledge(String.t(), String.t(), map()) ::
          {:ok, term()} | {:error, {:unauthorized, term()} | term()}
  def authorize_add_knowledge(caller_id, agent_id, node_data) do
    case authorize_self_scoped_memory(caller_id, "write", agent_id) do
      :ok -> add_knowledge(agent_id, node_data)
      {:error, reason} -> {:error, {:unauthorized, reason}}
    end
  end

  @doc """
  Add knowledge to the graph with authorization check, additionally
  reporting whether the node was newly created or matched an existing
  exact-content duplicate.

  Verifies the caller has the `arbor://memory/write/{agent_id}` capability.
  """
  @spec authorize_add_knowledge_with_outcome(String.t(), String.t(), map(), keyword()) ::
          {:ok, String.t(), :created | :deduplicated | :unknown}
          | {:error, {:unauthorized, term()} | term()}
  def authorize_add_knowledge_with_outcome(caller_id, agent_id, node_data, opts \\ []) do
    case authorize_self_scoped_memory(
           caller_id,
           "write",
           agent_id,
           Keyword.take(opts, @auth_scope_keys)
         ) do
      :ok -> add_knowledge_with_outcome(agent_id, node_data)
      {:error, reason} -> {:error, {:unauthorized, reason}}
    end
  end

  # ============================================================================
  # Private Helpers
  # ============================================================================

  # Self-scoped memory ops: the agent's own memory is covered by a capability on
  # the canonical parent (`arbor://memory/<op>`), which is what trust policy
  # mints. Another agent's memory still needs the scoped grant. Falls back to
  # the plain scoped check when Security predates the helper.
  defp authorize_self_scoped_memory(caller_id, op, agent_id, opts \\ []) do
    scoped = "arbor://memory/#{op}/#{agent_id}"
    parent = "arbor://memory/#{op}"

    if Code.ensure_loaded?(Arbor.Security) and
         function_exported?(Arbor.Security, :authorize_self_scoped, 6) and
         security_available?() do
      auth_opts = Keyword.put_new(opts, :verify_identity, false)

      case Arbor.Security.authorize_self_scoped(
             caller_id,
             scoped,
             agent_id,
             parent,
             :execute,
             auth_opts
           ) do
        {:ok, :authorized} -> :ok
        {:ok, :authorized, _} -> :ok
        {:ok, :pending_approval, _proposal_id} = pending -> pending
        {:error, reason} -> {:error, reason}
      end
    else
      authorize(caller_id, scoped, opts)
    end
  end

  # Runtime bridge for authorization — arbor_memory does not have a compile-time
  # dependency on arbor_security, so we use Code.ensure_loaded? + function_exported?
  # to avoid hard coupling.
  defp authorize(caller_id, resource_uri, opts \\ []) do
    if Code.ensure_loaded?(Arbor.Security) and
         function_exported?(Arbor.Security, :authorize, 4) and
         security_available?() do
      # Facade-level auth: identity was already verified by authorize_and_execute
      # at the action layer. Skip identity re-verification here — just check capability.
      auth_opts = Keyword.put_new(opts, :verify_identity, false)

      case Arbor.Security.authorize(caller_id, resource_uri, :execute, auth_opts) do
        {:ok, :authorized} -> :ok
        {:ok, :authorized, _} -> :ok
        {:ok, :pending_approval, _proposal_id} = pending -> pending
        {:error, reason} -> {:error, reason}
      end
    else
      # H6: pre-fix, this branch returned :ok unconditionally — any time
      # Arbor.Security was loaded-but-not-running or healthy? returned false,
      # the Memory facade silently authorized every call.
      when_security_unavailable()
    end
  end

  # Public (@doc false) for the H6 regression test. Encapsulates the
  # "Security is unreachable, what now" decision so the test can exercise
  # it without having to actually stop the Security GenServer mid-process.
  #
  # Fails closed in ALL environments — there is no dev/test permissive mode.
  # Whenever Arbor.Security is unavailable (not loaded, not exporting
  # authorize/4, or loaded-but-unhealthy), the Memory facade denies the
  # operation rather than silently authorizing it. (H6: pre-fix this branch
  # returned :ok in dev/test, so any partial security outage turned every
  # Memory operation into an unauthenticated success.)
  @doc false
  @spec when_security_unavailable() :: {:error, :security_unavailable}
  def when_security_unavailable do
    {:error, :security_unavailable}
  end

  defp security_available? do
    # Check that the Security GenServer is actually running, not just module loaded
    if function_exported?(Arbor.Security, :healthy?, 0) do
      try do
        Arbor.Security.healthy?()
      rescue
        _ -> false
      catch
        :exit, _ -> false
      end
    else
      true
    end
  end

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
