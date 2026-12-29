defmodule Arbor.Memory.SelfKnowledge do
  @moduledoc """
  The existing self-knowledge value identity and its public summary.

  IdentityOps owns operations that read or change stored self knowledge.
  """

  @type capability :: %{
          name: String.t(),
          proficiency: float(),
          evidence: String.t() | nil,
          added_at: DateTime.t()
        }

  @type personality_trait :: %{
          trait: atom(),
          strength: float(),
          evidence: String.t() | nil,
          added_at: DateTime.t()
        }

  @type value :: %{
          value: atom(),
          importance: float(),
          evidence: String.t() | nil,
          added_at: DateTime.t()
        }

  @type preference :: %{
          preference: atom() | String.t(),
          strength: float(),
          added_at: DateTime.t()
        }

  @type growth_entry :: %{
          area: atom() | String.t(),
          change: String.t(),
          timestamp: DateTime.t()
        }

  @type t :: %__MODULE__{
          agent_id: String.t(),
          capabilities: [capability()],
          personality_traits: [personality_trait()],
          values: [value()],
          preferences: [preference()],
          growth_log: [growth_entry()],
          architecture: map(),
          version: pos_integer(),
          version_history: [map()]
        }

  @enforce_keys [:agent_id]
  defstruct [
    :agent_id,
    capabilities: [],
    personality_traits: [],
    values: [],
    preferences: [],
    growth_log: [],
    architecture: %{},
    version: 1,
    version_history: []
  ]

  @doc """
  Generate a human-readable summary of self-knowledge.

  ## Examples

      summary = SelfKnowledge.summarize(sk)
  """
  @spec summarize(t()) :: String.t()
  defdelegate summarize(sk), to: Arbor.Memory.SelfKnowledge.Core
end
