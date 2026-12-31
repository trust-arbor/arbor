defmodule Arbor.Memory.Host.SkillManifest do
  @moduledoc """
  Product skill versions for execution qualification.

  Reads authoritative working memory through its public API, then asks the fixed
  product SkillLibrary for current approvals, builtin pins and implementation
  fingerprints. An unreadable record never becomes an empty successful manifest.
  """

  alias Arbor.Common.SkillLibrary
  alias Arbor.Memory.WorkingMemoryOps

  @doc "Current approved active skill versions and builtin pins for an agent."
  @spec get(String.t()) :: {:ok, map()} | {:error, :skill_manifest_unavailable}
  def get(agent_id) when is_binary(agent_id) do
    case WorkingMemoryOps.fetch_working_memory(agent_id) do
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
