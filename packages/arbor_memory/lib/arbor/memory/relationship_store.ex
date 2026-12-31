defmodule Arbor.Memory.RelationshipStore do
  @moduledoc """
  Memory-owned relationship adapter.

  Converts `Arbor.Memory.Relationship` structs to/from closed plain maps and
  delegates durable effects through the configured relationship persistence
  provider. Tracks access, emits signals, and records events.

  Synchronous mutations and tracked reads acquire one caller-owned
  `MutationAdmission` root. When admission cannot be proven (including after
  drain), they return `{:error, :store_unavailable}` with no relationship,
  Signal, or Event effect. Ordinary reads, `delete_all/1`, and `absent?/1`
  remain root-free.
  """

  alias Arbor.Memory.{Events, MutationAdmission, PrivateRelationships, Relationship, Signals}
  alias Arbor.Memory.RelationshipPersistenceProvider, as: Provider

  require Logger

  @relationship_list_fields ~w(background values connections key_moments personal_details current_focus uncertainties)a

  # ============================================================================
  # CRUD Operations
  # ============================================================================

  @doc """
  Store a relationship for an agent.

  If a relationship with the same name already exists, it will be updated.
  Returns the saved relationship with any generated fields (like id).
  """
  @spec put(String.t(), Relationship.t()) :: {:ok, Relationship.t()} | {:error, term()}
  def put(agent_id, %Relationship{} = relationship) do
    attrs = relationship_to_attrs(relationship)

    with_fresh_admission(agent_id, fn ->
      with {:ok, provider} <- Provider.resolve(), do: persist_put(provider, agent_id, attrs)
    end)
  end

  @doc """
  Get a relationship by ID for an agent.
  """
  @spec get(String.t(), String.t()) :: {:ok, Relationship.t()} | {:error, term()}
  def get(agent_id, relationship_id) do
    with {:ok, provider} <- Provider.resolve(),
         do: get_with_provider(provider, agent_id, relationship_id)
  end

  @doc """
  Get a relationship by name for an agent.
  """
  @spec get_by_name(String.t(), String.t()) :: {:ok, Relationship.t()} | {:error, term()}
  def get_by_name(agent_id, name) do
    with {:ok, provider} <- Provider.resolve(),
         do: get_by_name_with_provider(provider, agent_id, name)
  end

  @doc """
  List relationships for an agent.

  ## Options

  - `:sort_by` - Sort by field: `:salience` (default), `:last_interaction`, `:name`, `:access_count`
  - `:sort_dir` - Sort direction: `:desc` (default), `:asc`
  - `:limit` - Maximum relationships to return (default: 100; max 1000)
  """
  @spec list(String.t(), keyword()) :: {:ok, [Relationship.t()]} | {:error, term()}
  def list(agent_id, opts \\ []) do
    with {:ok, provider} <- Provider.resolve(),
         {:ok, plains} <- Provider.call(provider, :list_relationships, [agent_id, opts], :records),
         do: decode_relationships(plains)
  end

  @doc """
  Delete a relationship by ID.
  """
  @spec delete(String.t(), String.t()) :: :ok | {:error, term()}
  def delete(agent_id, relationship_id) do
    with_fresh_admission(agent_id, fn ->
      with {:ok, provider} <- Provider.resolve(),
           do: persist_delete(provider, agent_id, relationship_id)
    end)
  end

  @doc """
  Update a relationship by ID.

  Accepts a map of changes to apply to the relationship.
  """
  @spec update(String.t(), String.t(), map()) :: {:ok, Relationship.t()} | {:error, term()}
  def update(agent_id, relationship_id, changes) when is_map(changes) do
    attrs = prepare_update_attrs(changes)

    with_fresh_admission(agent_id, fn ->
      with {:ok, provider} <- Provider.resolve(),
           do: persist_update(provider, agent_id, relationship_id, attrs)
    end)
  end

  @doc """
  Get the primary relationship for an agent (highest salience).
  """
  @spec get_primary(String.t()) :: {:ok, Relationship.t()} | {:error, term()}
  def get_primary(agent_id) do
    with {:ok, provider} <- Provider.resolve(),
         do: get_primary_with_provider(provider, agent_id)
  end

  @doc """
  Touch a relationship to update access tracking.

  Increments access_count and updates last_interaction timestamp.
  """
  @spec touch(String.t(), String.t()) :: {:ok, Relationship.t()} | {:error, term()}
  def touch(agent_id, relationship_id) do
    with_fresh_admission(agent_id, fn ->
      with {:ok, provider} <- Provider.resolve(),
           do: persist_touch(provider, agent_id, relationship_id)
    end)
  end

  @doc """
  Count relationships for an agent.
  """
  @spec count(String.t()) :: {:ok, non_neg_integer()} | {:error, term()}
  def count(agent_id) do
    with {:ok, provider} <- Provider.resolve(),
         do: Provider.call(provider, :count_relationships, [agent_id], :count)
  end

  @doc """
  Idempotently delete every relationship for exactly one agent.

  Content-only: does not delete provenance, identity, profile, events, or any
  other Memory domain. Precondition for C3I coordinators: the future agent
  mutation gate must be closed and drained before invoking this primitive.
  This module does not implement or check that gate.
  """
  @spec delete_all(String.t()) :: :ok | {:error, term()}
  def delete_all(agent_id) do
    with {:ok, private} <- PrivateRelationships.inventory(agent_id),
         {:ok, provider} <- Provider.resolve(),
         :ok <- Provider.call(provider, :delete_all_relationships, [agent_id], :unit),
         do: PrivateRelationships.delete_inventory(private)
  end

  @doc """
  Authoritative absence check for an agent's relationship rows.
  """
  @spec absent?(String.t()) :: {:ok, true} | {:ok, false} | {:error, term()}
  def absent?(agent_id) do
    with {:ok, private} <- PrivateRelationships.inventory(agent_id),
         {:ok, provider} <- Provider.resolve(),
         {:ok, legacy_absent} <-
           Provider.call(provider, :relationships_absent?, [agent_id], :boolean),
         do: {:ok, private == [] and legacy_absent}
  end

  # ============================================================================
  # Facade-Level Operations (with touch/signals/events)
  # ============================================================================

  @doc """
  Get a relationship by ID with access tracking and signal emission.
  """
  @spec get_with_tracking(String.t(), String.t()) ::
          {:ok, Relationship.t()} | {:error, term()}
  def get_with_tracking(agent_id, relationship_id) do
    with {:ok, provider} <- Provider.resolve() do
      case get_with_provider(provider, agent_id, relationship_id) do
        {:ok, rel} -> track_access(provider, agent_id, rel, relationship_id)
        error -> error
      end
    end
  end

  @doc """
  Get a relationship by name with access tracking and signal emission.
  """
  @spec get_by_name_with_tracking(String.t(), String.t()) ::
          {:ok, Relationship.t()} | {:error, term()}
  def get_by_name_with_tracking(agent_id, name) do
    with {:ok, provider} <- Provider.resolve() do
      case get_by_name_with_provider(provider, agent_id, name) do
        {:ok, rel} -> track_access(provider, agent_id, rel, rel.id)
        error -> error
      end
    end
  end

  @doc """
  Get the primary relationship with access tracking and signal emission.
  """
  @spec get_primary_with_tracking(String.t()) ::
          {:ok, Relationship.t()} | {:error, term()}
  def get_primary_with_tracking(agent_id) do
    with {:ok, provider} <- Provider.resolve() do
      case get_primary_with_provider(provider, agent_id) do
        {:ok, rel} -> track_access(provider, agent_id, rel, rel.id)
        error -> error
      end
    end
  end

  @doc """
  Save a relationship with signal/event emission for create vs update.

  Fail-closed on existence reads: only `{:error, :not_found}` is treated as a
  create. Any other read error (`:backend_failure`, `:indeterminate`, etc.) is
  returned without putting or emitting created/updated signals/events.
  """
  @spec save(String.t(), Relationship.t()) ::
          {:ok, Relationship.t()} | {:error, term()}
  def save(agent_id, %Relationship{} = relationship) do
    with {:ok, provider} <- Provider.resolve() do
      case get_with_provider(provider, agent_id, relationship.id) do
        {:ok, _} ->
          attrs = relationship_to_attrs(relationship)
          with_fresh_admission(agent_id, fn -> put_and_emit(provider, agent_id, attrs, false) end)

        {:error, :not_found} ->
          attrs = relationship_to_attrs(relationship)
          with_fresh_admission(agent_id, fn -> put_and_emit(provider, agent_id, attrs, true) end)

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  defp put_and_emit(provider, agent_id, attrs, is_new) do
    case persist_put(provider, agent_id, attrs) do
      {:ok, saved_rel} ->
        if is_new do
          Signals.emit_relationship_created(agent_id, saved_rel.id, saved_rel.name)
          Events.record_relationship_created(agent_id, saved_rel.id, saved_rel.name)
        else
          Signals.emit_relationship_updated(agent_id, saved_rel.id, %{action: :saved})
        end

        {:ok, saved_rel}

      error ->
        error
    end
  end

  @doc """
  Add a key moment to a relationship with signal/event emission.
  """
  @spec add_moment(String.t(), String.t(), String.t(), keyword()) ::
          {:ok, Relationship.t()} | {:error, term()}
  def add_moment(agent_id, relationship_id, summary, opts \\ []) do
    with {:ok, provider} <- Provider.resolve() do
      case get_with_provider(provider, agent_id, relationship_id) do
        {:ok, rel} ->
          updated_rel = Relationship.add_moment(rel, summary, opts)
          attrs = relationship_to_attrs(updated_rel)

          with_fresh_admission(agent_id, fn ->
            case persist_put(provider, agent_id, attrs) do
              {:ok, saved_rel} ->
                Signals.emit_moment_added(agent_id, relationship_id, summary)

                Events.record_relationship_moment(agent_id, relationship_id, %{
                  summary: summary,
                  emotional_markers: Keyword.get(opts, :emotional_markers, []),
                  salience: Keyword.get(opts, :salience, 0.5)
                })

                {:ok, saved_rel}

              error ->
                error
            end
          end)

        error ->
          error
      end
    end
  end

  # ============================================================================
  # Private Helpers
  # ============================================================================

  defp with_fresh_admission(agent_id, fun) when is_function(fun, 0) do
    case MutationAdmission.acquire(agent_id) do
      {:ok, lease} ->
        try do
          fun.()
        after
          _ = MutationAdmission.release(lease)
        end

      {:error, _reason} ->
        {:error, :store_unavailable}
    end
  end

  defp track_access(provider, agent_id, rel, relationship_id) do
    with_fresh_admission(agent_id, fn ->
      case persist_touch(provider, agent_id, relationship_id) do
        {:ok, _} ->
          Signals.emit_relationship_accessed(agent_id, relationship_id)
          {:ok, rel}

        error ->
          error
      end
    end)
  end

  defp get_with_provider(provider, agent_id, relationship_id) do
    provider
    |> Provider.call(:fetch_relationship, [agent_id, relationship_id], :record)
    |> decode_relationship()
  end

  defp get_by_name_with_provider(provider, agent_id, name) do
    provider
    |> Provider.call(:fetch_relationship_by_name, [agent_id, name], :record)
    |> decode_relationship()
  end

  defp get_primary_with_provider(provider, agent_id) do
    provider
    |> Provider.call(:fetch_primary_relationship, [agent_id], :record)
    |> decode_relationship()
  end

  defp persist_put(provider, agent_id, attrs) do
    case Provider.call(provider, :put_relationship, [agent_id, attrs], :record) do
      {:ok, plain} ->
        decode_relationship({:ok, plain})

      {:error, reason} ->
        Logger.warning("Failed to save relationship: #{inspect(reason)}")
        {:error, reason}
    end
  end

  defp persist_update(provider, agent_id, relationship_id, attrs) do
    provider
    |> Provider.call(:update_relationship, [agent_id, relationship_id, attrs], :record)
    |> decode_relationship()
  end

  defp persist_delete(provider, agent_id, relationship_id) do
    Provider.call(provider, :delete_relationship, [agent_id, relationship_id], :unit)
  end

  defp persist_touch(provider, agent_id, relationship_id) do
    provider
    |> Provider.call(:touch_relationship, [agent_id, relationship_id], :record)
    |> decode_relationship()
  end

  defp decode_relationship({:ok, plain}) do
    try do
      if valid_list_fields?(plain) do
        {:ok, attrs_to_relationship(plain)}
      else
        {:error, :backend_failure}
      end
    rescue
      _ -> {:error, :backend_failure}
    catch
      _, _ -> {:error, :backend_failure}
    end
  end

  defp decode_relationship({:error, _} = error), do: error

  defp valid_list_fields?(plain) do
    Enum.all?(@relationship_list_fields, fn field ->
      Enum.all?([field, Atom.to_string(field)], fn key ->
        case Map.fetch(plain, key) do
          :error -> true
          {:ok, nil} -> true
          {:ok, value} -> is_list(value)
        end
      end)
    end)
  end

  defp decode_relationships(plains) do
    Enum.reduce_while(plains, {:ok, []}, fn plain, {:ok, relationships} ->
      case decode_relationship({:ok, plain}) do
        {:ok, relationship} -> {:cont, {:ok, [relationship | relationships]}}
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, relationships} -> {:ok, Enum.reverse(relationships)}
      error -> error
    end
  end

  defp relationship_to_attrs(%Relationship{} = rel) do
    %{
      id: rel.id,
      name: rel.name,
      preferred_name: rel.preferred_name,
      background: rel.background,
      values: rel.values,
      connections: rel.connections,
      key_moments: Enum.map(rel.key_moments, &moment_to_attrs/1),
      relationship_dynamic: rel.relationship_dynamic,
      personal_details: rel.personal_details,
      current_focus: rel.current_focus,
      uncertainties: rel.uncertainties,
      first_encountered: rel.first_encountered,
      last_interaction: rel.last_interaction,
      salience: rel.salience,
      access_count: rel.access_count
    }
  end

  defp moment_to_attrs(moment) when is_map(moment) do
    markers = Map.get(moment, :emotional_markers) || Map.get(moment, "emotional_markers") || []

    %{
      summary: Map.get(moment, :summary) || Map.get(moment, "summary"),
      timestamp: Map.get(moment, :timestamp) || Map.get(moment, "timestamp"),
      emotional_markers: Enum.map(markers, &to_string/1),
      salience: Map.get(moment, :salience) || Map.get(moment, "salience") || 0.5
    }
  end

  defp attrs_to_relationship(plain) when is_map(plain) do
    Relationship.from_map(plain)
  end

  defp prepare_update_attrs(changes) when is_map(changes) do
    Map.new(changes, fn
      {:key_moments, moments} when is_list(moments) ->
        {:key_moments, Enum.map(moments, &moment_to_attrs/1)}

      {key, value} when is_atom(key) ->
        {key, value}

      other ->
        other
    end)
  end
end
