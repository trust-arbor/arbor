defmodule Arbor.Memory.IdentityOps do
  @moduledoc """
  Sub-facade for identity, self-knowledge, preferences, and reflection operations.

  Handles stored self-knowledge, identity consolidation, cognitive preferences,
  and explicit reflection. Insight detection, rollback, and history stay internal.

  `read_self/2` aggregates live Memory state and returns `{:ok, map()}`.
  `query_self/2` reads only stored SelfKnowledge and returns a map.
  """

  alias Arbor.Common.SafeAtom

  alias Arbor.Memory.{
    IdentityConsolidator,
    Introspection,
    KnowledgeOps,
    MemoryStore,
    Preferences,
    PreferencesStore,
    ReflectionProcessor,
    SelfKnowledge
  }

  # ============================================================================
  # Self-Knowledge (Phase 5)
  # ============================================================================

  @doc """
  Get the agent's self-knowledge.

  Returns the SelfKnowledge struct containing capabilities, traits,
  values, and preferences.

  ## Examples

      sk = Arbor.Memory.IdentityOps.get_self_knowledge("agent_001")
  """
  @spec get_self_knowledge(String.t()) :: SelfKnowledge.t() | nil
  defdelegate get_self_knowledge(agent_id), to: IdentityConsolidator

  @doc """
  Deduplicate the current self-knowledge and attempt to save the result.

  Returns the candidate removal count even if save admission fails, matching
  the maintenance result contract. Exceptions are left to the caller.
  """
  @spec deduplicate_self_knowledge(String.t(), keyword()) :: non_neg_integer()
  def deduplicate_self_knowledge(agent_id, opts) do
    case get_self_knowledge(agent_id) do
      sk when is_map(sk) ->
        deduped = SelfKnowledge.Core.deduplicate(sk, opts)
        removed = count_sk_entries(sk) - count_sk_entries(deduped)

        if removed > 0 do
          IdentityConsolidator.save_self_knowledge(agent_id, deduped)
        end

        removed

      _ ->
        0
    end
  end

  defp count_sk_entries(sk) when is_map(sk) do
    traits =
      Map.get(
        sk,
        :personality_traits,
        Map.get(sk, "personality_traits", Map.get(sk, :traits, Map.get(sk, "traits", [])))
      )

    values = Map.get(sk, :values, Map.get(sk, "values", []))
    capabilities = Map.get(sk, :capabilities, Map.get(sk, "capabilities", []))
    length(List.wrap(traits)) + length(List.wrap(values)) + length(List.wrap(capabilities))
  end

  defp count_sk_entries(_), do: 0

  @doc """
  Make a best-effort synchronous snapshot of the current self-knowledge.

  Returns `nil` when there is no self-knowledge row. Otherwise returns the
  result of `MemoryStore.persist/3`, which can return `:ok` even when the
  durable store is unavailable. This call does not order earlier asynchronous
  writes or guarantee that this snapshot remains the final durable value.
  """
  @spec persist_self_knowledge_snapshot(String.t()) :: :ok | {:error, term()} | nil
  def persist_self_knowledge_snapshot(agent_id) do
    case get_self_knowledge(agent_id) do
      nil -> nil
      sk -> MemoryStore.persist("self_knowledge", agent_id, serialize_self_knowledge(sk))
    end
  end

  @doc """
  Serialize a SelfKnowledge struct to a JSON-safe map.
  """
  @spec serialize_self_knowledge(SelfKnowledge.t()) :: map()
  defdelegate serialize_self_knowledge(sk), to: SelfKnowledge.Core, as: :serialize

  @doc """
  Add a self-insight for an agent.

  Self-knowledge categories return save/admission errors, and refuse the change
  if stored self-knowledge cannot be read. Their successful result acknowledges a
  local update and owned asynchronous persistence, not confirmed backend completion.

  Maps category to the appropriate SelfKnowledge function:
  - `:capability` / `:skill` -> `SelfKnowledge.add_capability/4`
  - `:personality` / `:trait` -> `SelfKnowledge.add_trait/4`
  - `:value` -> `SelfKnowledge.add_value/4`
  - Other categories -> stored as a knowledge node with type `:insight`

  ## Options

  - `:confidence` - Confidence score (default: 0.5)
  - `:evidence` - Evidence for the insight

  ## Examples

      {:ok, sk} = Arbor.Memory.IdentityOps.add_insight("agent_001", "Good at pattern matching", :capability)
  """
  @spec add_insight(String.t(), String.t(), atom(), keyword()) ::
          {:ok, SelfKnowledge.t()} | {:ok, String.t()} | {:error, term()}
  def add_insight(agent_id, content, category, opts \\ []) do
    confidence = Keyword.get(opts, :confidence, 0.5)
    evidence = Keyword.get(opts, :evidence)

    case category do
      cat when cat in [:capability, :skill] ->
        update_self_knowledge(
          agent_id,
          &SelfKnowledge.Core.add_capability(&1, content, confidence, evidence)
        )

      cat when cat in [:personality, :trait] ->
        trait = safe_insight_atom(content)

        update_self_knowledge(
          agent_id,
          &SelfKnowledge.Core.add_trait(&1, trait, confidence, evidence)
        )

      :value ->
        value = safe_insight_atom(content)

        update_self_knowledge(
          agent_id,
          &SelfKnowledge.Core.add_value(&1, value, confidence, evidence)
        )

      _other ->
        # Fall back to storing as a knowledge node
        KnowledgeOps.add_knowledge(agent_id, %{
          type: :insight,
          content: content,
          relevance: confidence,
          metadata: %{category: category, evidence: evidence}
        })
    end
  end

  defp update_self_knowledge(agent_id, update) do
    with {:ok, sk} <- IdentityConsolidator.self_knowledge_for_update(agent_id),
         updated = update.(sk),
         :ok <- IdentityConsolidator.save_self_knowledge(agent_id, updated),
         do: {:ok, updated}
  end

  @doc """
  Query a specific aspect of self-knowledge.

  ## Aspects

  - `:memory_system` - Understanding of memory architecture
  - `:identity` - Core identity (traits + values)
  - `:tools` - Tool capabilities
  - `:cognition` - Cognitive patterns and preferences
  - `:capabilities` - Skills and proficiency
  - `:all` - Everything

  ## Examples

      identity = Arbor.Memory.IdentityOps.query_self("agent_001", :identity)
  """
  @spec query_self(String.t(), atom()) :: map()
  def query_self(agent_id, aspect) do
    case get_self_knowledge(agent_id) do
      nil -> %{}
      sk -> SelfKnowledge.Core.query(sk, aspect)
    end
  end

  @doc """
  Read a live aggregate for one aspect of the agent's Memory state.

  Unlike `query_self/2`, this returns `{:ok, map()}` and includes live stores.
  Unknown aspects return `{:ok, %{error: message}}`.
  """
  @spec read_self(String.t(), atom()) :: {:ok, map()}
  defdelegate read_self(agent_id, aspect), to: Introspection

  # ============================================================================
  # Identity Consolidation (Phase 5)
  # ============================================================================

  @doc """
  Run identity consolidation for an agent.

  Promotes high-confidence insights from InsightDetector to
  permanent SelfKnowledge. Rate-limited to prevent identity thrashing.

  ## Options

  - `:force` - Skip rate limit checks (default: false)
  - `:min_confidence` - Minimum confidence for insights (default: 0.7)

  ## Examples

      {:ok, updated_sk, result} = Arbor.Memory.IdentityOps.consolidate_identity("agent_001")
  """
  @spec consolidate_identity(String.t(), keyword()) ::
          {:ok, SelfKnowledge.t(), map()} | {:ok, :no_changes} | {:error, term()}
  defdelegate consolidate_identity(agent_id, opts \\ []),
    to: IdentityConsolidator,
    as: :consolidate

  # ============================================================================
  # Preferences (Phase 5)
  # ============================================================================

  @doc "Get preferences for an agent."
  defdelegate get_preferences(agent_id), to: PreferencesStore

  @doc "Adjust a cognitive preference for an agent."
  defdelegate adjust_preference(agent_id, param, value, opts \\ []), to: PreferencesStore

  @doc "Pin a memory to protect it from decay."
  defdelegate pin_memory(agent_id, memory_id, opts \\ []), to: PreferencesStore

  @doc "Unpin a memory, allowing it to decay normally."
  defdelegate unpin_memory(agent_id, memory_id), to: PreferencesStore

  @doc "Serialize a Preferences struct to a JSON-safe map."
  defdelegate serialize_preferences(prefs), to: Preferences, as: :serialize

  @doc "Deserialize a map back into a Preferences struct."
  defdelegate deserialize_preferences(data), to: Preferences, as: :deserialize

  @doc "Get a summary of current preferences and usage."
  defdelegate inspect_preferences(agent_id), to: PreferencesStore

  @doc "Save preferences for an agent (public wrapper for Seed restore)."
  defdelegate save_preferences_for_agent(agent_id, prefs), to: PreferencesStore

  # ============================================================================
  # Reflection (Phase 5)
  # ============================================================================

  @doc """
  Perform a structured reflection with a specific prompt.

  Uses the configured LLM module (or mock in dev/test) to generate
  insights from the agent's context.

  ## Options

  - `:include_self_knowledge` - Include SelfKnowledge in context (default: true)
  - `:include_recent_activity` - Include recent activity summary (default: true)

  ## Examples

      {:ok, reflection} = Arbor.Memory.IdentityOps.reflect("agent_001", "What patterns do I see?")
  """
  @spec reflect(String.t(), String.t(), keyword()) ::
          {:ok, ReflectionProcessor.reflection()} | {:error, term()}
  defdelegate reflect(agent_id, prompt, opts \\ []), to: ReflectionProcessor

  # ============================================================================
  # Private Helpers
  # ============================================================================

  # Convert a string to an atom safely for insight categories.
  defp safe_insight_atom(name) when is_atom(name), do: name

  defp safe_insight_atom(name) when is_binary(name) do
    normalized =
      name
      |> String.downcase()
      |> String.replace(~r/\s+/, "_")

    case SafeAtom.to_existing(normalized) do
      {:ok, atom} -> atom
      {:error, _} -> normalized
    end
  end
end
