defmodule Arbor.Memory.GoalIntentOps do
  @moduledoc """
  Sub-facade for goal management, intent/percept lifecycle, and bridge operations.

  Handles BDI goal store, intent queue with peek-lock-ack pattern,
  percept recording, and Mind-Body bridge communication.

  This module is internal. External consumers use the named Memory facades
  for routed operations.
  """

  alias Arbor.Memory.{
    Bridge,
    GoalStore,
    IntentStore
  }

  # ============================================================================
  # Goals (Seed/Host Phase 3)
  # ============================================================================

  @doc """
  Mark a goal as achieved.
  """
  @spec achieve_goal(String.t(), String.t()) :: {:ok, struct()} | {:error, :not_found}
  defdelegate achieve_goal(agent_id, goal_id), to: GoalStore

  @doc """
  Mark a goal as abandoned with an optional reason.
  """
  @spec abandon_goal(String.t(), String.t(), String.t() | nil) ::
          {:ok, struct()} | {:error, :not_found}
  defdelegate abandon_goal(agent_id, goal_id, reason \\ nil), to: GoalStore

  @doc """
  Mark a goal as failed with an optional reason.
  """
  @spec fail_goal(String.t(), String.t(), String.t() | nil) ::
          {:ok, struct()} | {:error, :not_found}
  defdelegate fail_goal(agent_id, goal_id, reason \\ nil), to: GoalStore

  @doc """
  Add a note to a goal's notes list.
  """
  @spec add_goal_note(String.t(), String.t(), String.t()) ::
          {:ok, struct()} | {:error, :not_found}
  def add_goal_note(agent_id, goal_id, note) do
    GoalStore.add_note(agent_id, goal_id, note)
  end

  @doc """
  Export all goals for an agent as serializable maps.

  Used by Seed capture to snapshot goal state.
  """
  @spec export_all_goals(String.t()) :: [map()]
  defdelegate export_all_goals(agent_id), to: GoalStore

  @doc """
  Import goals from serializable maps.

  Used by Seed restore to restore goal state.
  """
  @spec import_goals(String.t(), [map()]) :: :ok
  defdelegate import_goals(agent_id, goal_maps), to: GoalStore

  # ============================================================================
  # Intents & Percepts
  # ============================================================================

  @doc """
  Get the percept (outcome) for a specific intent.
  """
  @spec get_percept_for_intent(String.t(), String.t()) ::
          {:ok, struct()} | {:error, :not_found}
  defdelegate get_percept_for_intent(agent_id, intent_id), to: IntentStore

  @doc """
  Export non-completed intents with payload-bound provenance for explicit portability.

  Returns versioned serializable entries whose intent and status envelopes retain
  their exact labels through `import_intents/2`. Percept history is not included,
  and these APIs are not yet wired into `Arbor.Agent.Seed`; C3I owns that audit.
  """
  @spec export_pending_intents(String.t()) :: [map()]
  defdelegate export_pending_intents(agent_id), to: IntentStore

  @doc """
  Import intents from a versioned export, restoring pending work and exact labels.

  Skips intents that already exist (by ID). Legacy flattened entries receive
  conservative missing-provenance labels. `Arbor.Agent.Seed` does not currently
  invoke this API; C3I owns that integration audit.
  """
  @spec import_intents(String.t(), [map()]) :: :ok | {:error, atom()}
  defdelegate import_intents(agent_id, intent_maps), to: IntentStore

  # ============================================================================
  # Bridge (Seed/Host Phase 4)
  # ============================================================================

  @doc """
  Execute an intent and wait for the percept response.

  ## Options

  - `:timeout` -- maximum wait time in ms (default: 30_000)
  """
  @spec execute_and_wait(String.t(), struct(), keyword()) ::
          {:ok, struct()} | {:error, :timeout}
  defdelegate execute_and_wait(agent_id, intent, opts \\ []), to: Bridge
end
