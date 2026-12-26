defmodule Arbor.Memory.Goals do
  @moduledoc """
  Capture, validate, and restore an agent's goals.

  An exact provenance snapshot is an agent-bound, versioned map. Legacy Seed
  data may instead contain a list of goal maps. Validate either form before
  restoring it. Imports add or update the supplied goals; they do not delete
  goals missing from the input. An empty input is a no-op.

  Private goal updates and context require a live exact-caller admission for
  the proven human/agent pair. They never expose those goals through the
  agent-global goal projection.
  """

  alias Arbor.Memory.GoalStore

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
end
