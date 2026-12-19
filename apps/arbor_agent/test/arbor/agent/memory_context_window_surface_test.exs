defmodule Arbor.Agent.MemoryContextWindowSurfaceTest do
  @moduledoc """
  Agent's context-window consumers call the value owner directly. The Memory
  root's older verbose aliases are not part of the package boundary.
  """

  use ExUnit.Case, async: true

  @moduletag :fast

  @routes [
    {Arbor.Agent.AgentSeed, :add_context_entry, 3, :add_entry, 3},
    {Arbor.Agent.CheckpointManager, :deserialize_context_window, 1, :deserialize, 1},
    {Arbor.Agent.CheckpointManager, :serialize_context_window, 1, :serialize, 1},
    {Arbor.Agent.ContextManager, :context_entry_count, 1, :entry_count, 1},
    {Arbor.Agent.ContextManager, :context_should_summarize?, 1, :should_summarize?, 1},
    {Arbor.Agent.ContextManager, :deserialize_context_window, 1, :deserialize, 1},
    {Arbor.Agent.ContextManager, :new_context_window, 2, :new, 2},
    {Arbor.Agent.ContextManager, :serialize_context_window, 1, :serialize, 1},
    {Arbor.Agent.HeartbeatPrompt, :context_to_prompt_text, 1, :to_prompt_text, 1}
  ]

  test "compiled Agent context consumers use the short owner API" do
    for {consumer, old_name, old_arity, owner_name, owner_arity} <- @routes do
      Code.ensure_loaded!(consumer)
      beam_path = :code.which(consumer)
      assert is_list(beam_path), "no BEAM for #{inspect(consumer)}"

      assert {:ok, {^consumer, [{:imports, imports}]}} =
               :beam_lib.chunks(beam_path, [:imports])

      refute {Arbor.Memory, old_name, old_arity} in imports,
             "#{inspect(consumer)} still imports Arbor.Memory.#{old_name}/#{old_arity}"

      assert {Arbor.Memory.ContextWindow, owner_name, owner_arity} in imports,
             "#{inspect(consumer)} does not import ContextWindow.#{owner_name}/#{owner_arity}"
    end
  end
end
