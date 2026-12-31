defmodule Arbor.Memory.IdentityConsolidator do
  @moduledoc """
  Promotes high-confidence insights to core identity.

  IdentityConsolidator bridges the gap between detected insights (from InsightDetector)
  and the agent's permanent self-knowledge (SelfKnowledge struct). It:

  1. Gathers high-confidence insights from InsightDetector (ephemeral suggestions)
  2. Finds mature insights in KnowledgeGraph meeting promotion criteria
  3. Checks for contradictions with existing SelfKnowledge
  4. Resolves contradictions (newer evidence wins, with safeguards)
  5. Promotes consistent insights to SelfKnowledge
  6. Marks promoted KG insights to prevent re-promotion
  7. Emits signals for deferred/blocked insights with missing criteria detail
  8. Runs post-consolidation memory pattern analysis
  9. Maintains rate limits to prevent identity thrashing

  ## Promotion Criteria (KG-based insights)

  For a KG insight to be promoted, ALL of the following must be true:

  - Age >= 3 days (configurable via `:min_age_days`)
  - Confidence >= 0.75 (configurable via `:min_confidence`)
  - Access count >= 3 (configurable via `:min_access_count`)
  - Relevance >= 0.5 (configurable via `:min_relevance`)
  - Has evidence in metadata
  - Not blocked by human (`promotion_blocked` is false)
  - Not already promoted (`promoted_at` is nil)

  High-confidence insights (>= 0.9) can skip age and access requirements
  when `:fast_track` is enabled.

  ## Rate Limiting

  Identity changes are significant events that shouldn't happen too frequently.
  Default limits:
  - Maximum 3 changes per 24 hours
  - Minimum 4 hour cooldown between consolidations

  ## Human Override

  Insights can be blocked from promotion:

      :ok = IdentityConsolidator.block_insight("agent_001", "node_123", "Not representative")
      :ok = IdentityConsolidator.unblock_insight("agent_001", "node_123")

  ## Agent Type Filtering

  By default, consolidation is enabled for all agent types. This can be
  configured via application config:

      config :arbor_memory, :identity_consolidation,
        enabled_for: [:native, :hybrid],
        disabled_for: [:bridged]

  ## Usage

      if IdentityConsolidator.should_consolidate?("agent_001") do
        {:ok, sk, result} = IdentityConsolidator.consolidate("agent_001")
      end

      # Dry-run: inspect candidates without applying
      candidates = IdentityConsolidator.find_promotion_candidates("agent_001")

      # Check consolidation state
      state = IdentityConsolidator.get_consolidation_state("agent_001")
  """

  alias Arbor.Memory.{
    Events,
    InsightDetector,
    MemoryStore,
    MutationAdmission,
    SelfKnowledge,
    Signals
  }

  alias Arbor.Memory.IdentityConsolidator.InsightIntegration
  alias Arbor.Memory.IdentityConsolidator.Promotion

  require Logger

  @max_changes_per_day 3
  @cooldown_hours 4
  @cooldown_ms @cooldown_hours * 60 * 60 * 1000
  @max_agent_id_bytes 256
  @self_knowledge_namespace "self_knowledge"

  # ETS tables
  @rate_limit_ets :arbor_identity_rate_limits
  @self_knowledge_ets :arbor_self_knowledge
  @consolidation_state_ets :arbor_consolidation_state

  @content_delete_errors [
    :invalid_agent_id,
    :delete_failed,
    :outcome_unknown,
    :durable_unavailable,
    :insufficient_durability,
    :invalid_record,
    :ambiguous_record,
    :conflict,
    :inventory_limit_exceeded,
    :ets_failed,
    :store_unavailable
  ]

  @content_absence_errors [
    :invalid_agent_id,
    :absence_uncertain,
    :durable_unavailable,
    :insufficient_durability,
    :invalid_record,
    :ambiguous_record,
    :inventory_limit_exceeded,
    :store_unavailable
  ]

  @type content_cleanup_error ::
          :invalid_agent_id
          | :delete_failed
          | :outcome_unknown
          | :durable_unavailable
          | :insufficient_durability
          | :invalid_record
          | :ambiguous_record
          | :conflict
          | :inventory_limit_exceeded
          | :ets_failed
          | :store_unavailable
          | :absence_uncertain

  # Delegated public functions (moved to submodules)
  defdelegate find_promotion_candidates(agent_id, opts \\ []), to: Promotion
  defdelegate block_insight(agent_id, insight_id, reason), to: Promotion
  defdelegate unblock_insight(agent_id, insight_id), to: Promotion

  # ============================================================================
  # Main API
  # ============================================================================

  @doc """
  Consolidate insights into identity for an agent.

  This is the main entry point. It:
  1. Checks if consolidation should run (rate limits, agent type)
  2. Gathers high-confidence insights from InsightDetector
  3. Finds mature KG insights meeting promotion criteria
  4. Categorizes all insights (promoted/deferred/blocked)
  5. Checks for contradictions with existing SelfKnowledge
  6. Resolves contradictions and promotes insights
  7. Marks promoted KG insights to prevent re-promotion
  8. Emits deferred/blocked signals with missing criteria detail
  9. Runs post-consolidation pattern analysis
  10. Updates consolidation state and emits events

  ## Options

  - `:force` - Skip rate limit checks (default: false)
  - `:min_confidence` - Minimum confidence for InsightDetector insights (default: 0.7)
  - `:fast_track` - Allow high-confidence KG insights to skip maturation (default: false)
  - `:analyze_patterns` - Run memory pattern analysis post-consolidation (default: true)
  - `:min_age_days` - Min age for KG promotion (default: 3)
  - `:min_access_count` - Min access count for KG promotion (default: 3)
  - `:min_relevance` - Min relevance for KG promotion (default: 0.5)

  ## Returns

  - `{:ok, updated_sk, result}` - Updated SelfKnowledge with result metadata
  - `{:ok, :no_changes}` - No insights to consolidate
  - `{:error, :rate_limited}` - Rate limit exceeded
  - `{:error, :disabled_for_agent_type}` - Agent type not allowed

  ## Examples

      {:ok, sk, result} = IdentityConsolidator.consolidate("agent_001")
      {:ok, sk, result} = IdentityConsolidator.consolidate("agent_001", force: true)
  """
  @spec consolidate(String.t(), keyword()) ::
          {:ok, SelfKnowledge.t(), map()} | {:ok, :no_changes} | {:error, term()}
  def consolidate(agent_id, opts \\ []) do
    force = Keyword.get(opts, :force, false)
    min_confidence = Keyword.get(opts, :min_confidence, 0.7)

    case check_consolidation_allowed(agent_id, force) do
      {:ok, :allowed} ->
        # Source 1: InsightDetector suggestions (ephemeral)
        detector_insights = get_high_confidence_insights(agent_id, min_confidence)

        # Source 2: KG promotion candidates (matured nodes)
        kg_candidates = Promotion.find_promotion_candidates(agent_id, opts)

        # Categorize all KG insight nodes
        all_kg_insights = Promotion.find_all_insight_nodes(agent_id)

        {_promoted_ids, deferred, blocked} =
          Promotion.categorize_insights(all_kg_insights, kg_candidates)

        # If no insights from either source, nothing to do
        if detector_insights == [] and kg_candidates == [] do
          {:ok, :no_changes}
        else
          process_consolidation_insights(
            agent_id,
            detector_insights,
            kg_candidates,
            deferred,
            blocked,
            opts
          )
        end

      {:error, _} = error ->
        error
    end
  end

  defp process_consolidation_insights(
         agent_id,
         detector_insights,
         kg_candidates,
         deferred,
         blocked,
         opts
       ) do
    with {:ok, current_sk} <- self_knowledge_for_update(agent_id) do
      # Snapshot before changes
      sk = SelfKnowledge.Core.snapshot(current_sk)

      # Process InsightDetector suggestions (existing per-insight integration)
      {updated_sk, detector_changes} = integrate_detector_insights(sk, detector_insights)

      # Process KG promotion candidates (category-based synthesis)
      {_updated_sk, kg_changes} = synthesize_from_kg_candidates(updated_sk, kg_candidates)

      all_changes = Enum.reverse(detector_changes) ++ Enum.reverse(kg_changes)

      if all_changes != [] do
        finalize_consolidation(
          agent_id,
          current_sk,
          all_changes,
          kg_candidates,
          deferred,
          blocked,
          detector_changes,
          opts
        )
      else
        {:ok, :no_changes}
      end
    end
  end

  defp integrate_detector_insights(sk, detector_insights) do
    Enum.reduce(detector_insights, {sk, []}, fn insight, {acc_sk, acc_changes} ->
      case InsightIntegration.integrate_insight(acc_sk, insight) do
        {:ok, new_sk, change} -> {new_sk, [change | acc_changes]}
        {:skip, _reason} -> {acc_sk, acc_changes}
      end
    end)
  end

  defp finalize_consolidation(
         agent_id,
         current_sk,
         all_changes,
         kg_candidates,
         deferred,
         blocked,
         detector_changes,
         opts
       ) do
    # Create :identity proposals instead of saving directly.
    # The LLM reviews these during heartbeat and decides accept/reject/defer.
    proposals_created = create_identity_proposals(agent_id, all_changes)

    # Record rate limit
    record_consolidation(agent_id)

    # Mark promoted KG insights (prevents re-promotion in next cycle)
    Promotion.mark_insights_promoted(agent_id, kg_candidates)

    # Emit deferred/blocked signals
    Promotion.emit_deferred_signals(agent_id, deferred)
    Promotion.emit_blocked_signals(agent_id, blocked)

    # Embedding-based dedup (if enabled and Ollama available)
    embedding_dedup = maybe_embedding_dedup(agent_id)

    # Pattern analysis post-consolidation
    pattern_insights = Promotion.analyze_patterns_post_consolidation(agent_id, opts)

    # Update consolidation state
    state = update_consolidation_state(agent_id)

    # Emit consolidation completed signal (proposals created, not applied)
    result = %{
      proposals_created: proposals_created,
      deferred_count: length(deferred),
      blocked_count: length(blocked),
      pattern_insights_count: length(pattern_insights),
      detector_changes_count: length(detector_changes),
      proposed_changes: all_changes,
      consolidation_number: state.consolidation_count,
      embedding_dedup: embedding_dedup
    }

    Signals.emit_consolidation_completed(agent_id, result)

    # Return current SK (unchanged) — changes will apply when proposals are accepted
    {:ok, get_self_knowledge(agent_id) || current_sk, result}
  end

  defp create_identity_proposals(agent_id, changes) do
    alias Arbor.Memory.Proposal

    Enum.count(changes, fn change ->
      content = format_identity_change(change)

      case Proposal.create(agent_id, :identity, %{
             content: content,
             confidence: 0.8,
             source: "identity_consolidator",
             metadata: %{change: change}
           }) do
        {:ok, _proposal} -> true
        _ -> false
      end
    end)
  end

  defp format_identity_change(%{field: field, new_value: new_value, reason: reason}) do
    case field do
      :personality_traits ->
        {trait, confidence} = new_value

        "Identity update: personality trait '#{trait}' (confidence: #{confidence}, reason: #{reason})"

      :capabilities ->
        {name, level} = new_value
        "Identity update: capability '#{name}' at level #{level} (reason: #{reason})"

      :values ->
        {value, importance} = new_value
        "Identity update: value '#{value}' importance #{importance} (reason: #{reason})"

      _ ->
        "Identity update: #{field} = #{inspect(new_value)} (reason: #{reason})"
    end
  end

  @doc """
  Apply an accepted identity change from a proposal.

  Called when the LLM accepts an `:identity` proposal.
  Reads the change data from proposal metadata and applies it to SelfKnowledge.
  """
  @spec apply_accepted_change(String.t(), map()) :: :ok | {:error, term()}
  def apply_accepted_change(agent_id, %{change: change}) do
    with {:ok, sk} <- self_knowledge_for_update(agent_id),
         {:ok, updated_sk} <- apply_change_to_sk(sk, change),
         :ok <- save_self_knowledge(agent_id, updated_sk) do
      Promotion.emit_change_events(agent_id, [change])
      :ok
    end
  end

  def apply_accepted_change(_agent_id, _metadata), do: {:error, :no_change_data}

  defp apply_change_to_sk(sk, %{field: :personality_traits, new_value: {trait, confidence}}) do
    evidence = "Accepted via identity proposal"
    {:ok, SelfKnowledge.Core.add_trait(sk, trait, confidence, evidence)}
  end

  defp apply_change_to_sk(sk, %{field: :capabilities, new_value: {name, level}}) do
    {:ok, SelfKnowledge.Core.add_capability(sk, name, level)}
  end

  defp apply_change_to_sk(sk, %{field: :values, new_value: {value, importance}}) do
    {:ok, SelfKnowledge.Core.add_value(sk, value, importance)}
  end

  defp apply_change_to_sk(_sk, _change), do: {:error, :unknown_change_type}

  @doc """
  Check if consolidation should run for an agent.

  Considers:
  - Agent type (native vs bridged)
  - Rate limits (max 3/day, 4hr cooldown)

  ## Options

  - `:force` - Skip all checks (default: false)
  - `:agent_type` - Override detected agent type

  ## Examples

      if IdentityConsolidator.should_consolidate?("agent_001") do
        # Run consolidation
      end
  """
  @spec should_consolidate?(String.t(), keyword()) :: boolean()
  def should_consolidate?(agent_id, opts \\ []) do
    force = Keyword.get(opts, :force, false)

    if force do
      true
    else
      case check_consolidation_allowed(agent_id, false) do
        {:ok, :allowed} -> true
        {:error, _} -> false
      end
    end
  end

  @doc """
  Rollback identity to a previous version.

  ## Examples

      {:ok, sk} = IdentityConsolidator.rollback("agent_001")
      {:ok, sk} = IdentityConsolidator.rollback("agent_001", 3)
  """
  @spec rollback(String.t(), :previous | pos_integer()) ::
          {:ok, SelfKnowledge.t()} | {:error, term()}
  def rollback(agent_id, version \\ :previous) do
    case fetch_self_knowledge(agent_id) do
      {:error, :not_found} ->
        {:error, :no_self_knowledge}

      {:error, _reason} = error ->
        error

      {:ok, sk} ->
        case SelfKnowledge.Core.rollback(sk, version) do
          {:error, _} = error ->
            error

          updated_sk ->
            case save_self_knowledge(agent_id, updated_sk) do
              :ok ->
                Events.record_identity_changed(agent_id, %{
                  field: :rollback,
                  old_value: sk.version,
                  new_value: updated_sk.version,
                  reason: "manual_rollback"
                })

                {:ok, updated_sk}

              {:error, :store_unavailable} = error ->
                error
            end
        end
    end
  end

  @doc """
  Get identity change history for an agent.

  ## Options

  - `:limit` - Maximum entries to return
  - `:since` - Only changes after this DateTime

  ## Examples

      {:ok, history} = IdentityConsolidator.history("agent_001")
  """
  @spec history(String.t(), keyword()) :: {:ok, [map()]} | {:error, term()}
  def history(agent_id, opts \\ []) do
    Events.get_by_type(agent_id, :identity_changed, opts)
  end

  # ============================================================================
  # SelfKnowledge Storage
  # ============================================================================

  @doc """
  Get SelfKnowledge for an agent, or nil if there is none or it cannot be read.

  Do not create or replace SelfKnowledge because this returns nil: use
  `self_knowledge_for_update/1`.

  A durable cache miss is returned even when mutation admission prevents its ETS
  projection. A later read may retry that projection through a fresh admission.
  """
  @spec get_self_knowledge(String.t()) :: SelfKnowledge.t() | nil
  def get_self_knowledge(agent_id) do
    case fetch_self_knowledge(agent_id) do
      {:ok, sk} ->
        sk

      {:error, :not_found} ->
        nil

      {:error, reason} ->
        Logger.warning(
          "IdentityConsolidator: cannot read the self-knowledge of #{agent_id}: #{reason}"
        )

        nil
    end
  end

  @doc """
  Get SelfKnowledge in order to change it. An agent that has none gets a new one.

  An error means that stored SelfKnowledge may exist but could not be read.
  Saving a new one would then overwrite it.
  """
  @spec self_knowledge_for_update(String.t()) ::
          {:ok, SelfKnowledge.t()} | {:error, :store_unavailable | :invalid_record}
  def self_knowledge_for_update(agent_id) do
    with {:error, :not_found} <- fetch_self_knowledge(agent_id),
         do: {:ok, SelfKnowledge.Core.new(agent_id)}
  end

  @doc """
  Save SelfKnowledge for an agent.

  Returns `{:error, :store_unavailable}` without a parent mutation when the
  persistence child or parent mutation cannot be admitted. `:ok` acknowledges
  ownership of the asynchronous persistence operation, not durable completion.
  """
  @spec save_self_knowledge(String.t(), SelfKnowledge.t()) :: :ok | {:error, :store_unavailable}
  def save_self_knowledge(agent_id, %SelfKnowledge{} = sk) do
    data = SelfKnowledge.Core.serialize(sk)

    case MemoryStore.reserve_persist_async(@self_knowledge_namespace, agent_id, data,
           agent_id: agent_id
         ) do
      {:ok, reservation} ->
        admit_and_save(agent_id, sk, reservation)

      {:error, _reason} ->
        {:error, :store_unavailable}
    end
  end

  @doc """
  Idempotent content-only deletion of SelfKnowledge for exactly one agent.

  Removes durable self-knowledge content and the exact ETS projection row.
  Does not touch rate-limit or consolidation-state tables. Retains every
  Provenance sidecar byte-for-byte.

  C3I2A precondition (caller-owned, not enforced here): C3I1 mutation gate
  must be closed and drained before invoke. This API is not race-free agent
  destruction.
  """
  @spec delete_agent_content(String.t()) :: :ok | {:error, content_cleanup_error()}
  def delete_agent_content(agent_id) do
    with :ok <- validate_agent_id(agent_id) do
      delete_authoritative_self_knowledge_content(agent_id)
    end
  rescue
    _ -> {:error, :delete_failed}
  catch
    _, _ -> {:error, :delete_failed}
  end

  @doc """
  Authoritative absence across durable self-knowledge and ETS projection.
  Returns `{:ok, true}` only when no exact-agent content remains.
  """
  @spec agent_content_absent?(String.t()) ::
          {:ok, boolean()} | {:error, content_cleanup_error()}
  def agent_content_absent?(agent_id) do
    with :ok <- validate_agent_id(agent_id) do
      do_agent_content_absent?(agent_id)
    end
  rescue
    _ -> {:error, :absence_uncertain}
  catch
    _, _ -> {:error, :absence_uncertain}
  end

  # ============================================================================
  # Private Helpers
  # ============================================================================

  # Only :not_found means that the agent has no SelfKnowledge.
  defp fetch_self_knowledge(agent_id) do
    ensure_ets_exists()

    case :ets.lookup(@self_knowledge_ets, agent_id) do
      [{^agent_id, sk}] -> {:ok, sk}
      [] -> load_self_knowledge(agent_id)
    end
  end

  defp load_self_knowledge(agent_id) do
    case MemoryStore.load_current(@self_knowledge_namespace, agent_id) do
      {:ok, data} -> decode_self_knowledge(agent_id, data)
      {:error, :not_found} = not_found -> not_found
      {:error, {:memory_store, :critical, :invalid_record}} -> {:error, :invalid_record}
      {:error, _reason} -> {:error, :store_unavailable}
    end
  end

  defp decode_self_knowledge(agent_id, data) do
    {:ok, project_loaded_self_knowledge(agent_id, SelfKnowledge.Core.deserialize(data))}
  rescue
    _ -> {:error, :invalid_record}
  end

  # Content-only C3I cleanup: durable first, then confirmed ETS. Never touches
  # sidecars, rate limits, or consolidation state.
  defp delete_authoritative_self_knowledge_content(agent_id) do
    durable_result =
      case MemoryStore.delete_tainted_authoritative(@self_knowledge_namespace, agent_id) do
        :ok -> :ok
        {:error, reason} -> {:error, map_content_backend_error(reason, :delete)}
        _ -> {:error, :delete_failed}
      end

    projection_result = confirm_self_knowledge_ets_evicted(agent_id)

    case {durable_result, projection_result} do
      {:ok, :ok} ->
        :ok

      {{:error, reason}, _} ->
        {:error, normalize_content_delete_error(reason)}

      {:ok, {:error, reason}} ->
        {:error, normalize_content_delete_error(reason)}

      _ ->
        {:error, :delete_failed}
    end
  rescue
    _ -> {:error, :delete_failed}
  catch
    _, _ -> {:error, :delete_failed}
  end

  defp do_agent_content_absent?(agent_id) do
    case MemoryStore.load_tainted_authoritative_with_status(
           @self_knowledge_namespace,
           agent_id
         ) do
      {:ok, _value, _status, _record, _location} ->
        {:ok, false}

      {:error, :not_found} ->
        case self_knowledge_ets_absent?(agent_id) do
          {:ok, true} -> {:ok, true}
          {:ok, false} -> {:ok, false}
          {:error, reason} -> {:error, normalize_content_absence_error(reason)}
        end

      {:error, reason} ->
        {:error, map_content_backend_error(reason, :absence)}

      _ ->
        {:error, :absence_uncertain}
    end
  rescue
    _ -> {:error, :absence_uncertain}
  catch
    _, _ -> {:error, :absence_uncertain}
  end

  # Only initial :undefined is genuine absence; post-defined races fail closed.
  defp confirm_self_knowledge_ets_evicted(agent_id) do
    case :ets.whereis(@self_knowledge_ets) do
      :undefined ->
        :ok

      _tid ->
        true = :ets.delete(@self_knowledge_ets, agent_id)

        case :ets.lookup(@self_knowledge_ets, agent_id) do
          [] -> :ok
          _ -> {:error, :ets_failed}
        end
    end
  rescue
    ArgumentError -> {:error, :ets_failed}
  catch
    _, _ -> {:error, :ets_failed}
  end

  defp self_knowledge_ets_absent?(agent_id) do
    case :ets.whereis(@self_knowledge_ets) do
      :undefined ->
        {:ok, true}

      _tid ->
        case :ets.lookup(@self_knowledge_ets, agent_id) do
          [] -> {:ok, true}
          _ -> {:ok, false}
        end
    end
  rescue
    ArgumentError -> {:error, :absence_uncertain}
  catch
    _, _ -> {:error, :absence_uncertain}
  end

  defp validate_agent_id(agent_id) when is_binary(agent_id) do
    if byte_size(agent_id) > 0 and byte_size(agent_id) <= @max_agent_id_bytes and
         String.valid?(agent_id) and String.trim(agent_id) != "" do
      :ok
    else
      {:error, :invalid_agent_id}
    end
  end

  defp validate_agent_id(_agent_id), do: {:error, :invalid_agent_id}

  defp normalize_content_delete_error(reason) when reason in @content_delete_errors, do: reason
  defp normalize_content_delete_error(:invalid_request), do: :invalid_agent_id
  defp normalize_content_delete_error(:not_found), do: :delete_failed
  defp normalize_content_delete_error(:absence_uncertain), do: :store_unavailable
  defp normalize_content_delete_error(_reason), do: :delete_failed

  defp normalize_content_absence_error(reason) when reason in @content_absence_errors, do: reason
  defp normalize_content_absence_error(:invalid_request), do: :invalid_agent_id
  defp normalize_content_absence_error(:not_found), do: :absence_uncertain
  defp normalize_content_absence_error(:delete_failed), do: :store_unavailable
  defp normalize_content_absence_error(:ets_failed), do: :absence_uncertain
  defp normalize_content_absence_error(:outcome_unknown), do: :absence_uncertain
  defp normalize_content_absence_error(:conflict), do: :absence_uncertain
  defp normalize_content_absence_error(_reason), do: :absence_uncertain

  defp map_content_backend_error({:memory_store, :critical, reason}, mode)
       when reason in [
              :conflict,
              :outcome_unknown,
              :durable_unavailable,
              :insufficient_durability,
              :inventory_limit_exceeded,
              :invalid_record,
              :ambiguous_record
            ] do
    case mode do
      :delete -> normalize_content_delete_error(reason)
      :absence -> normalize_content_absence_error(reason)
    end
  end

  defp map_content_backend_error({:memory_store, :critical, _reason}, :delete), do: :delete_failed

  defp map_content_backend_error({:memory_store, :critical, _reason}, :absence),
    do: :absence_uncertain

  defp map_content_backend_error({:memory_store, :invalid_durable_provenance, _}, :delete),
    do: :invalid_record

  defp map_content_backend_error({:memory_store, :invalid_durable_provenance, _}, :absence),
    do: :invalid_record

  defp map_content_backend_error({:memory_store, :invalid_request, _}, :delete),
    do: :invalid_agent_id

  defp map_content_backend_error({:memory_store, :invalid_request, _}, :absence),
    do: :invalid_agent_id

  defp map_content_backend_error(:not_found, :delete), do: :delete_failed
  defp map_content_backend_error(:not_found, :absence), do: :absence_uncertain
  defp map_content_backend_error(_reason, :delete), do: :delete_failed
  defp map_content_backend_error(_reason, :absence), do: :absence_uncertain

  defp check_consolidation_allowed(agent_id, force) do
    cond do
      force ->
        {:ok, :allowed}

      not agent_type_allowed?(agent_id) ->
        {:error, :disabled_for_agent_type}

      rate_limited?(agent_id) ->
        {:error, :rate_limited}

      true ->
        {:ok, :allowed}
    end
  end

  defp agent_type_allowed?(agent_id) do
    config = Application.get_env(:arbor_memory, :identity_consolidation, [])
    enabled_for = Keyword.get(config, :enabled_for)
    disabled_for = Keyword.get(config, :disabled_for, [])

    # Get agent type (default to :native if not specified)
    agent_type = get_agent_type(agent_id)

    cond do
      # Explicitly disabled
      agent_type in disabled_for ->
        false

      # Explicitly enabled list exists
      is_list(enabled_for) and enabled_for != [] ->
        agent_type in enabled_for

      # Default: allow all
      true ->
        true
    end
  end

  defp get_agent_type(_agent_id) do
    # In a full implementation, this would query the agent registry
    # For now, default to :native
    :native
  end

  defp rate_limited?(agent_id) do
    ensure_ets_exists()

    case :ets.lookup(@rate_limit_ets, agent_id) do
      [{^agent_id, timestamps}] ->
        now = System.monotonic_time(:millisecond)
        day_ago = now - 24 * 60 * 60 * 1000

        # Filter to last 24 hours
        recent = Enum.filter(timestamps, &(&1 > day_ago))

        # Check limits
        cond do
          # Max changes per day
          length(recent) >= @max_changes_per_day ->
            true

          # Cooldown between consolidations
          recent != [] and now - Enum.max(recent) < @cooldown_ms ->
            true

          true ->
            false
        end

      [] ->
        false
    end
  end

  defp record_consolidation(agent_id) do
    ensure_ets_exists()
    now = System.monotonic_time(:millisecond)

    case :ets.lookup(@rate_limit_ets, agent_id) do
      [{^agent_id, timestamps}] ->
        # Keep last 10 timestamps
        updated = [now | timestamps] |> Enum.take(10)
        :ets.insert(@rate_limit_ets, {agent_id, updated})

      [] ->
        :ets.insert(@rate_limit_ets, {agent_id, [now]})
    end

    :ok
  end

  defp get_high_confidence_insights(agent_id, min_confidence) do
    case InsightDetector.detect(agent_id, include_low_confidence: false) do
      {:error, _} ->
        []

      insights when is_list(insights) ->
        Enum.filter(insights, fn i ->
          i.confidence >= min_confidence and i.category in [:personality, :capability, :value]
        end)
    end
  end

  defp project_loaded_self_knowledge(agent_id, sk) do
    case MutationAdmission.acquire(agent_id) do
      {:ok, lease} ->
        try do
          :ets.insert(@self_knowledge_ets, {agent_id, sk})
          sk
        after
          _ = MutationAdmission.release(lease)
        end

      {:error, _reason} ->
        # The durable read remains valid even though caching it is not admitted.
        sk
    end
  end

  defp admit_and_save(agent_id, sk, reservation) do
    case MutationAdmission.acquire(agent_id) do
      {:ok, lease} ->
        try do
          ensure_ets_exists()
          :ets.insert(@self_knowledge_ets, {agent_id, sk})

          case MemoryStore.activate_async(reservation) do
            :ok -> :ok
            {:error, _reason} -> {:error, :store_unavailable}
          end
        catch
          kind, reason ->
            _ = MemoryStore.cancel_async(reservation)
            :erlang.raise(kind, reason, __STACKTRACE__)
        after
          _ = MutationAdmission.release(lease)
        end

      {:error, _reason} ->
        _ = MemoryStore.cancel_async(reservation)
        {:error, :store_unavailable}
    end
  end

  defp maybe_embedding_dedup(agent_id) do
    enabled = Application.get_env(:arbor_memory, :embedding_dedup_enabled, false)

    with true <- enabled,
         true <- SelfKnowledge.Core.embeddings_available?(),
         %SelfKnowledge{} = sk <- get_self_knowledge(agent_id),
         deduped <- SelfKnowledge.Core.deduplicate(sk, mode: :embedding),
         false <- deduped == sk do
      case save_self_knowledge(agent_id, deduped) do
        :ok -> :applied
        {:error, :store_unavailable} -> :denied
      end
    else
      _ -> :skipped
    end
  end

  defp ensure_ets_exists do
    for table <- [@rate_limit_ets, @self_knowledge_ets, @consolidation_state_ets] do
      if :ets.whereis(table) == :undefined do
        try do
          :ets.new(table, [:named_table, :public, :set])
        rescue
          ArgumentError -> :ok
        end
      end
    end
  end

  # ============================================================================
  # Consolidation State
  # ============================================================================

  @doc """
  Get consolidation state for an agent.

  Returns a map with `:consolidation_count` and `:last_consolidation_at`.
  """
  @spec get_consolidation_state(String.t()) :: map()
  def get_consolidation_state(agent_id) do
    ensure_ets_exists()

    case :ets.lookup(@consolidation_state_ets, agent_id) do
      [{^agent_id, state}] -> state
      [] -> %{consolidation_count: 0, last_consolidation_at: nil}
    end
  end

  defp update_consolidation_state(agent_id) do
    ensure_ets_exists()
    current = get_consolidation_state(agent_id)

    new_state = %{
      consolidation_count: current.consolidation_count + 1,
      last_consolidation_at: DateTime.utc_now()
    }

    :ets.insert(@consolidation_state_ets, {agent_id, new_state})
    new_state
  end

  # ============================================================================
  # KG Candidate Synthesis
  # ============================================================================

  @known_traits ~w(curious methodical thorough reflective analytical detail_oriented)a
  @known_capabilities ~w(associative_thinking evidence_based_reasoning knowledge_retention)
  @known_values ~w(growth learning capability_development self_reflection)a

  defp get_insight_category(node) do
    meta = node.metadata || %{}
    meta[:category] || meta["category"] || :personality
  end

  defp synthesize_from_kg_candidates(sk, candidates) do
    by_category = Enum.group_by(candidates, &get_insight_category/1)

    Enum.reduce(by_category, {sk, []}, fn {category, nodes}, {acc_sk, acc_changes} ->
      synthesize_category_nodes(acc_sk, acc_changes, nodes, category)
    end)
  end

  defp synthesize_category_nodes(sk, changes, nodes, category) do
    Enum.reduce(nodes, {sk, changes}, fn node, {sk_inner, changes_inner} ->
      case apply_kg_insight(sk_inner, node, category) do
        {:ok, new_sk, change} -> {new_sk, [change | changes_inner]}
        {:skip, _} -> {sk_inner, changes_inner}
      end
    end)
  end

  defp apply_kg_insight(sk, node, category) do
    content = node.content || ""
    evidence = ((node.metadata || %{})[:evidence] || []) |> List.wrap() |> List.first()

    case extract_and_apply_insight(sk, node, category, content, evidence) do
      nil -> {:skip, :unknown_category}
      result -> result
    end
  end

  defp extract_and_apply_insight(sk, node, cat, content, evidence)
       when cat in [:personality, "personality"] do
    apply_extracted_insight(
      extract_trait_from_content(content),
      sk,
      node,
      :personality_traits,
      &SelfKnowledge.Core.add_trait(&1, &2, &3, &4),
      evidence,
      :could_not_extract_trait
    )
  end

  defp extract_and_apply_insight(sk, node, cat, content, evidence)
       when cat in [:capability, "capability"] do
    apply_extracted_insight(
      extract_capability_from_content(content),
      sk,
      node,
      :capabilities,
      &SelfKnowledge.Core.add_capability(&1, &2, &3, &4),
      evidence,
      :could_not_extract_capability
    )
  end

  defp extract_and_apply_insight(sk, node, cat, content, evidence)
       when cat in [:value, "value"] do
    apply_extracted_insight(
      extract_value_from_content(content),
      sk,
      node,
      :values,
      &SelfKnowledge.Core.add_value(&1, &2, &3, &4),
      evidence,
      :could_not_extract_value
    )
  end

  defp extract_and_apply_insight(_sk, _node, _cat, _content, _evidence), do: nil

  defp apply_extracted_insight(nil, _sk, _node, _field, _apply_fn, _evidence, skip_reason) do
    {:skip, skip_reason}
  end

  defp apply_extracted_insight(extracted, sk, node, field, apply_fn, evidence, _skip_reason) do
    updated_sk = apply_fn.(sk, extracted, node.confidence, evidence)

    {:ok, updated_sk,
     %{
       field: field,
       old_value: nil,
       new_value: {extracted, node.confidence},
       reason: "kg_promotion",
       source_node_id: node.id
     }}
  end

  defp extract_trait_from_content(content) do
    content_lower = String.downcase(content)

    Enum.find(@known_traits, fn trait ->
      trait_str = Atom.to_string(trait)

      String.contains?(content_lower, trait_str) or
        String.contains?(content_lower, String.replace(trait_str, "_", "-")) or
        String.contains?(content_lower, String.replace(trait_str, "_", " "))
    end)
  end

  defp extract_capability_from_content(content) do
    content_lower = String.downcase(content)

    found =
      Enum.find(@known_capabilities, fn cap ->
        String.contains?(content_lower, cap) or
          String.contains?(content_lower, String.replace(cap, "_", "-")) or
          String.contains?(content_lower, String.replace(cap, "_", " "))
      end)

    cond do
      found -> found
      String.contains?(content_lower, "interconnected") -> "associative_thinking"
      String.contains?(content_lower, "evidence") -> "evidence_based_reasoning"
      String.contains?(content_lower, "knowledge base") -> "knowledge_retention"
      true -> nil
    end
  end

  defp extract_value_from_content(content) do
    content_lower = String.downcase(content)

    found =
      Enum.find(@known_values, fn val ->
        val_str = Atom.to_string(val)

        String.contains?(content_lower, val_str) or
          String.contains?(content_lower, String.replace(val_str, "_", "-")) or
          String.contains?(content_lower, String.replace(val_str, "_", " "))
      end)

    found || match_value_pattern(content_lower)
  end

  defp match_value_pattern(content) when is_binary(content) do
    cond do
      String.contains?(content, "growth mindset") or
          String.contains?(content, "capability development") ->
        :growth

      String.contains?(content, "self-reflection") or
          String.contains?(content, "metacognition") ->
        :self_reflection

      String.contains?(content, "learning") or
          String.contains?(content, "skills") ->
        :learning

      true ->
        nil
    end
  end
end
