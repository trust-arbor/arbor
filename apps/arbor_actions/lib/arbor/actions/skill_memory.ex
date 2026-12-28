defmodule Arbor.Actions.SkillMemory do
  @moduledoc """
  Default host adapter for Actions Skill's working-memory callbacks.

  Keeps the configured `:arbor_actions, :memory_module` interface stable while
  routing storage through Memory's public operations and activation through its
  pure value API. Skill approval and version verification remain in the action.
  """

  alias Arbor.Memory.{WorkingMemory, WorkingMemoryOps}

  defdelegate load_working_memory(agent_id), to: WorkingMemoryOps
  defdelegate save_working_memory(agent_id, working_memory), to: WorkingMemoryOps

  defdelegate activate_working_memory_skill(working_memory, skill),
    to: WorkingMemory,
    as: :activate_skill
end
