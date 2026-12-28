defmodule Arbor.Memory.WorkingMemoryOps do
  @moduledoc """
  Public working-memory operations. Exposes raw and error-bearing working-memory
  reads and the skill-version manifest; other routes move here as consumers migrate.

  The skill-version manifest reflects the agent's stored active skills and
  current skill approval state; reading it does not grant approval.
  """

  alias Arbor.Common.SkillLibrary
  alias Arbor.Memory.WorkingMemoryStore

  @doc "Read stored working memory, returning nil when absent or unavailable."
  @spec get_working_memory(String.t()) :: Arbor.Memory.WorkingMemory.t() | nil
  defdelegate get_working_memory(agent_id), to: WorkingMemoryStore

  @doc "Read stored working memory, distinguishing absence from a failed read."
  @spec fetch_working_memory(String.t()) ::
          {:ok, Arbor.Memory.WorkingMemory.t()}
          | {:error, :not_found | {:working_memory_store, atom()}}
  defdelegate fetch_working_memory(agent_id), to: WorkingMemoryStore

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
