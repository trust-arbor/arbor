defmodule Arbor.Memory.WorkingMemoryOpsSerializationTest do
  use ExUnit.Case, async: true

  @moduletag :fast

  alias Arbor.Memory.{WorkingMemory, WorkingMemoryOps}

  test "named serialization preserves the version-4 JSON-safe representation" do
    memory =
      WorkingMemory.new("agent_serialization", rebuild_from_signals: false)
      |> WorkingMemory.add_thought("Portable thought")

    serialized = WorkingMemoryOps.serialize_working_memory(memory)

    assert %{"agent_id" => "agent_serialization", "version" => 4} = serialized
    assert serialized == WorkingMemory.Core.serialize(memory)
    assert Jason.decode!(Jason.encode!(serialized)) == serialized

    assert WorkingMemoryOps.deserialize_working_memory(serialized) ==
             WorkingMemory.Core.deserialize(serialized)
  end

  test "named deserialization retains legacy item migration and invalid-input fallback" do
    legacy = %{
      "agent_id" => "agent_legacy",
      "recent_thoughts" => ["Legacy thought"],
      "version" => 1
    }

    restored = WorkingMemoryOps.deserialize_working_memory(legacy)

    assert restored == WorkingMemory.Core.deserialize(legacy)
    assert restored.version == 4
    assert hd(restored.recent_thoughts).content == "Legacy thought"

    assert WorkingMemoryOps.deserialize_working_memory(:not_a_map) ==
             WorkingMemory.Core.deserialize(:not_a_map)
  end
end
