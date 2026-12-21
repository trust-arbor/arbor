defmodule Arbor.Actions.MemoryIndexRunningRouteTest do
  use ExUnit.Case, async: false

  alias Arbor.Actions.Memory, as: ActionsMemory
  alias Arbor.Memory
  alias Arbor.Memory.{IndexOps, IndexSupervisor, Lifecycle}

  @moduletag :fast

  test "ensure_memory restarts a missing index even when a durable graph remains" do
    agent_id = "actions_index_rehydrate_#{System.unique_integer([:positive])}"

    assert {:ok, _pid} = Memory.init_for_agent(agent_id)
    on_exit(fn -> Memory.cleanup_for_agent(agent_id) end)

    assert Memory.initialized?(agent_id)
    assert IndexOps.index_running?(agent_id)

    assert :ok = IndexSupervisor.stop_index(agent_id)
    assert Memory.initialized?(agent_id)
    refute IndexOps.index_running?(agent_id)

    assert :ok = ActionsMemory.ensure_memory(agent_id)
    assert IndexOps.index_running?(agent_id)
  end

  test "compiled consumers use IndexOps without a root alias" do
    assert Code.ensure_loaded?(IndexOps)
    assert Code.ensure_loaded?(Memory)
    assert function_exported?(IndexOps, :index_running?, 1)
    refute function_exported?(Memory, :index_running?, 1)

    for consumer <- [ActionsMemory, Lifecycle] do
      Code.ensure_loaded!(consumer)
      beam_path = :code.which(consumer)
      assert is_list(beam_path)

      assert {:ok, {^consumer, [imports: imports]}} = :beam_lib.chunks(beam_path, [:imports])

      assert {IndexOps, :index_running?, 1} in imports
      refute {Memory, :index_running?, 1} in imports
    end
  end
end
