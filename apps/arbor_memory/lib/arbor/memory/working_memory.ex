defmodule Arbor.Memory.WorkingMemory do
  @moduledoc """
  Working-memory values and the observed thought, concern, curiosity and active-skill operations.

  The existing struct identity, fields and version-4 serialization remain stable.
  Use WorkingMemoryOps for storage, serialization and provenance operations.
  """

  alias Arbor.Memory.TokenBudget
  @version 4

  @type thought :: %{
          id: String.t(),
          content: String.t(),
          timestamp: DateTime.t(),
          cached_tokens: non_neg_integer(),
          referenced_date: DateTime.t() | nil
        }

  @type goal :: %{
          id: String.t(),
          description: String.t(),
          type: atom(),
          priority: atom(),
          progress: number(),
          added_at: DateTime.t()
        }

  @type active_skill :: %{
          id: String.t(),
          name: String.t(),
          description: String.t(),
          body: String.t(),
          activated_at: DateTime.t()
        }

  @type t :: %__MODULE__{
          agent_id: String.t(),
          name: String.t() | nil,
          current_human: String.t() | nil,
          current_conversation: map() | nil,
          recent_thoughts: [thought()],
          active_goals: [goal()],
          active_skills: [active_skill()],
          relationship_context: String.t() | map() | nil,
          concerns: [String.t()],
          concern_ids: [String.t()],
          curiosity: [String.t()],
          curiosity_ids: [String.t()],
          engagement_level: float(),
          max_tokens: TokenBudget.spec() | nil,
          model: String.t() | nil,
          last_consolidated_at: DateTime.t() | nil,
          started_at: DateTime.t() | nil,
          thought_count: non_neg_integer(),
          version: pos_integer()
        }

  defstruct [
    :agent_id,
    :name,
    :current_human,
    :current_conversation,
    recent_thoughts: [],
    active_goals: [],
    active_skills: [],
    relationship_context: nil,
    concerns: [],
    concern_ids: [],
    curiosity: [],
    curiosity_ids: [],
    engagement_level: 0.5,
    max_tokens: nil,
    model: nil,
    last_consolidated_at: nil,
    started_at: nil,
    thought_count: 0,
    version: @version
  ]

  @doc """
  Create a new working memory for an agent.

  ## Options

  - `:name` - Agent name (default: nil)
  - `:max_tokens` - Token budget for thought trimming (default: nil, uses count)
  - `:model` - Model ID for context size lookup (default: nil)
  - `:engagement_level` - Initial engagement level (default: 0.5)
  - `:rebuild_from_signals` - Whether to rebuild from long-term memory (default: false)

  ## Examples

      wm = WorkingMemory.new("agent_001")
      wm = WorkingMemory.new("agent_001", name: "Atlas", max_tokens: 5000)
  """
  @spec new(String.t(), keyword()) :: t()
  defdelegate new(agent_id, opts \\ []), to: Arbor.Memory.WorkingMemory.Core

  @doc "Activate a skill using the existing limit of five; returns an updated value or the existing already-active/limit error."
  @spec activate_skill(t(), map() | struct()) :: {:ok, t()} | {:error, atom()}
  defdelegate activate_skill(wm, skill), to: Arbor.Memory.WorkingMemory.Core

  @doc """
  Deactivate a skill by name.
  """
  @spec deactivate_skill(t(), String.t()) :: t()
  defdelegate deactivate_skill(wm, skill_name), to: Arbor.Memory.WorkingMemory.Core

  @doc """
  List currently active skills.
  """
  @spec list_active_skills(t()) :: [active_skill()]
  defdelegate list_active_skills(wm), to: Arbor.Memory.WorkingMemory.Core

  @doc """
  Add a thought to working memory.

  Accepts either a plain string or a structured map. Strings are automatically
  wrapped with timestamp and token count metadata.

  Thoughts are prepended (newest first) and bounded by `max_thoughts` (count-based)
  or `max_tokens` (token-based).

  ## Examples

      wm = WorkingMemory.add_thought(wm, "User seems curious about Elixir")

      wm = WorkingMemory.add_thought(wm, %{
        content: "Important insight",
        timestamp: DateTime.utc_now(),
        cached_tokens: 10
      })
  """
  @spec add_thought(t(), String.t() | map(), keyword()) :: t()
  defdelegate add_thought(wm, thought, opts \\ []), to: Arbor.Memory.WorkingMemory.Core

  @doc "Add a concern using the existing default retention settings."
  @spec add_concern(t(), String.t()) :: t()
  defdelegate add_concern(wm, concern), to: Arbor.Memory.WorkingMemory.Core

  @doc "Add a curiosity using the existing default retention settings."
  @spec add_curiosity(t(), String.t()) :: t()
  defdelegate add_curiosity(wm, item), to: Arbor.Memory.WorkingMemory.Core

  @doc "Format the value as prompt text using the existing default options."
  @spec to_prompt_text(t()) :: String.t()
  defdelegate to_prompt_text(wm), to: Arbor.Memory.WorkingMemory.Core
end
