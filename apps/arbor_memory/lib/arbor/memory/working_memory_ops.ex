defmodule Arbor.Memory.WorkingMemoryOps do
  @moduledoc """
  Public working-memory storage and update operations. Exposes raw and
  error-bearing reads, saves, model-authored updates, versioned serialization,
  provenance snapshots, and the skill-version manifest.

  A load creates a new value only when the authoritative store confirms absence.
  An unreadable record returns an error; it must never be replaced with a fresh
  value. Saves retain the existing conservative provenance boundary.

  The skill-version manifest reflects the agent's stored active skills and
  current skill approval state; reading it does not grant approval.
  """

  alias Arbor.Common.SkillLibrary
  alias Arbor.Memory.WorkingMemory
  alias Arbor.Memory.WorkingMemoryStore
  alias Arbor.Memory.WorkingMemoryUpdates

  @doc "Load stored working memory, creating a new value only when absent."
  @spec load_working_memory(String.t()) :: WorkingMemory.t() | {:error, term()}
  defdelegate load_working_memory(agent_id), to: WorkingMemoryStore

  @doc "Save working memory through the conservative raw provenance boundary."
  @spec save_working_memory(String.t(), WorkingMemory.t()) :: :ok | {:error, term()}
  defdelegate save_working_memory(agent_id, working_memory), to: WorkingMemoryStore

  @doc """
  Apply model-authored notes as working-memory thoughts, not semantic facts.

  Accepts a turn map containing `memory_notes` (including the `session.` prefix),
  a list of strings/maps, or nil. The report counts actual transformations,
  skipped inputs and storage errors; retention limits still apply.
  """
  @spec index_notes(String.t(), term()) ::
          {:ok, WorkingMemoryUpdates.report()} | {:error, WorkingMemoryUpdates.report()}
  defdelegate index_notes(agent_id, turn_data_or_notes), to: WorkingMemoryUpdates

  @doc """
  Apply validated notes, concerns and curiosity in one working-memory save.

  Empty or wholly invalid inputs perform no read or write. An unreadable record
  is never replaced with a fresh value, and save failures are returned.
  """
  @spec apply_updates(String.t(), map()) ::
          {:ok, WorkingMemoryUpdates.report()} | {:error, WorkingMemoryUpdates.report()}
  defdelegate apply_updates(agent_id, updates), to: WorkingMemoryUpdates

  @doc "Read stored working memory, returning nil when absent or unavailable."
  @spec get_working_memory(String.t()) :: Arbor.Memory.WorkingMemory.t() | nil
  defdelegate get_working_memory(agent_id), to: WorkingMemoryStore

  @doc "Read stored working memory, distinguishing absence from a failed read."
  @spec fetch_working_memory(String.t()) ::
          {:ok, Arbor.Memory.WorkingMemory.t()}
          | {:error, :not_found | {:working_memory_store, atom()}}
  defdelegate fetch_working_memory(agent_id), to: WorkingMemoryStore

  @doc "Serialize working memory to the version-4 JSON-safe map."
  @spec serialize_working_memory(WorkingMemory.t()) :: map()
  defdelegate serialize_working_memory(wm), to: WorkingMemory.Core, as: :serialize

  @doc "Deserialize a map to working memory, including legacy formats."
  @spec deserialize_working_memory(map()) :: WorkingMemory.t()
  defdelegate deserialize_working_memory(data), to: WorkingMemory.Core, as: :deserialize

  @doc "Export the exact versioned durable working-memory provenance snapshot."
  @spec export_working_memory_provenance_snapshot(String.t()) ::
          {:ok, map() | nil} | {:error, term()}
  defdelegate export_working_memory_provenance_snapshot(agent_id), to: WorkingMemoryStore

  @doc "Identify maps intended for the working-memory provenance snapshot decoder."
  @spec working_memory_provenance_snapshot?(term()) :: boolean()
  defdelegate working_memory_provenance_snapshot?(snapshot), to: WorkingMemoryStore

  @doc "Validate an exact provenance snapshot without reading or mutating memory state."
  @spec validate_working_memory_provenance_snapshot(String.t(), term()) ::
          :ok | {:error, term()}
  defdelegate validate_working_memory_provenance_snapshot(agent_id, snapshot),
    to: WorkingMemoryStore

  @doc "Import a versioned, payload-bound working-memory provenance snapshot."
  @spec import_working_memory_provenance_snapshot(String.t(), term()) ::
          :ok | {:error, term()}
  defdelegate import_working_memory_provenance_snapshot(agent_id, snapshot),
    to: WorkingMemoryStore

  @doc "Current approved active skill versions and builtin pins for execution qualification."
  def skill_version_manifest(agent_id) when is_binary(agent_id) do
    case WorkingMemoryStore.fetch_working_memory(agent_id) do
      {:ok, %{active_skills: skills}} -> SkillLibrary.version_manifest(agent_id, skills)
      {:error, :not_found} -> SkillLibrary.version_manifest(agent_id, [])
      {:error, _reason} -> {:error, :skill_manifest_unavailable}
    end
  rescue
    _ -> {:error, :skill_manifest_unavailable}
  catch
    _, _ -> {:error, :skill_manifest_unavailable}
  end
end
