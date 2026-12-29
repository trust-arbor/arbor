defmodule Arbor.Memory.Goals do
  @moduledoc """
  Create, read, update, capture, validate, and restore an agent's goals.

  An exact provenance snapshot is an agent-bound, versioned map. Legacy Seed
  data may instead contain a list of goal maps. Validate either form before
  restoring it. Imports add or update the supplied goals; they do not delete
  goals missing from the input. An empty input is a no-op.

  The four agent-global reads use the authoritative GoalStore and return bare
  lists for collection reads. Private goal updates and context require a live
  exact-caller admission for the proven human/agent pair. They never expose
  those goals through the agent-global goal projection.
  """

  alias Arbor.Memory.GoalStore

  @doc "Create an agent-global goal from a Goal struct or description."
  @spec add_goal(String.t(), Arbor.Contracts.Memory.Goal.t() | String.t()) ::
          {:ok, Arbor.Contracts.Memory.Goal.t()}
          | {:error,
             :empty_description | :goal_limit_reached | GoalStore.persistence_mutation_error()}
  defdelegate add_goal(agent_id, goal), to: GoalStore

  @doc "Get active agent-global goals, ordered by priority."
  @spec get_active_goals(String.t()) :: [Arbor.Contracts.Memory.Goal.t()]
  defdelegate get_active_goals(agent_id), to: GoalStore

  @doc "Get all agent-global goals, including inactive goals."
  @spec get_all_goals(String.t()) :: [Arbor.Contracts.Memory.Goal.t()]
  defdelegate get_all_goals(agent_id), to: GoalStore

  @doc "Get one agent-global goal by its ID."
  @spec get_goal(String.t(), String.t()) ::
          {:ok, Arbor.Contracts.Memory.Goal.t()} | {:error, :not_found | :store_unavailable}
  defdelegate get_goal(agent_id, goal_id), to: GoalStore

  @doc "Get an agent-global goal and its descendants."
  @spec get_goal_tree(String.t(), String.t()) ::
          {:ok, map()} | {:error, :not_found | :store_unavailable}
  defdelegate get_goal_tree(agent_id, goal_id), to: GoalStore

  @doc "Update an agent-global goal's progress and emit its goal-progress signal."
  @spec update_goal_progress(String.t(), String.t(), float()) ::
          {:ok, Arbor.Contracts.Memory.Goal.t()} | {:error, GoalStore.mutation_error()}
  defdelegate update_goal_progress(agent_id, goal_id, progress), to: GoalStore

  @doc "Merge metadata into an agent-global goal."
  @spec update_goal_metadata(String.t(), String.t(), map()) ::
          {:ok, Arbor.Contracts.Memory.Goal.t()} | {:error, GoalStore.mutation_error()}
  defdelegate update_goal_metadata(agent_id, goal_id, metadata), to: GoalStore

  @doc "Export an exact provenance snapshot from the authoritative goal store."
  @spec export_goal_provenance_snapshot(String.t()) ::
          {:ok, map()} | {:error, :invalid_provenance | :store_unavailable}
  defdelegate export_goal_provenance_snapshot(agent_id), to: GoalStore

  @doc """
  Return true when a value resembles an exact provenance snapshot.

  This is a shape check, not proof of valid provenance. Use
  `validate_goal_provenance_snapshot/2` before importing.
  """
  @spec goal_provenance_snapshot?(term()) :: boolean()
  defdelegate goal_provenance_snapshot?(value), to: GoalStore

  @doc "Validate an agent-bound exact snapshot without reading or changing store state."
  @spec validate_goal_provenance_snapshot(String.t(), term()) ::
          :ok | {:error, :invalid_provenance}
  defdelegate validate_goal_provenance_snapshot(agent_id, snapshot), to: GoalStore

  @doc "Validate legacy or per-record goal maps without changing store state."
  @spec validate_goal_import(String.t(), term()) :: :ok | {:error, :invalid_provenance}
  defdelegate validate_goal_import(agent_id, goal_maps), to: GoalStore

  @doc """
  Import an agent-bound exact snapshot with additive or update semantics.

  Goals absent from the snapshot remain. An empty snapshot is a no-op.
  """
  @spec import_goal_provenance_snapshot(String.t(), term()) ::
          :ok | {:error, GoalStore.persistence_mutation_error()}
  defdelegate import_goal_provenance_snapshot(agent_id, snapshot), to: GoalStore

  @doc "Import legacy or per-record goal maps without deleting other goals."
  @spec import_goals(String.t(), [map()]) ::
          :ok | {:error, GoalStore.persistence_mutation_error()}
  defdelegate import_goals(agent_id, goal_maps), to: GoalStore

  @doc "Write a private goal for the admitted human/agent pair."
  @spec put_private_goal(term(), String.t(), map()) ::
          {:ok, String.t()} | {:error, term()}
  defdelegate put_private_goal(admission, goal_id, attrs), to: GoalStore

  @doc "Render admitted private goals within the model-relative goal token budget."
  @spec private_goal_context(term(), String.t()) ::
          {:ok, String.t()} | {:error, term()}
  defdelegate private_goal_context(admission, model), to: GoalStore

  @doc "Prepend a note to an agent-global goal, propagating store mutation errors."
  @spec add_goal_note(String.t(), String.t(), String.t()) ::
          {:ok, Arbor.Contracts.Memory.Goal.t()} | {:error, GoalStore.mutation_error()}
  defdelegate add_goal_note(agent_id, goal_id, note), to: GoalStore, as: :add_note
end
