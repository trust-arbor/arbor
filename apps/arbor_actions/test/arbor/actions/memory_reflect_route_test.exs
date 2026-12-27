defmodule Arbor.Actions.MemoryReflectRouteTest do
  use ExUnit.Case, async: true

  @moduletag :fast

  test "compiled Reflect action imports the Memory identity owner" do
    consumer = Arbor.Actions.Memory.Reflect
    Code.ensure_loaded!(consumer)
    beam = :code.which(consumer)
    assert is_list(beam), "no BEAM for #{inspect(consumer)}"

    assert {:ok, {^consumer, [imports: imports]}} = :beam_lib.chunks(beam, [:imports])
    assert imports != []

    assert {Arbor.Memory.IdentityOps, :reflect, 2} in imports
    refute {Arbor.Memory, :reflect, 2} in imports
  end

  test "only IdentityOps exports the public reflection arities" do
    Code.ensure_loaded!(Arbor.Memory)
    Code.ensure_loaded!(Arbor.Memory.IdentityOps)

    assert function_exported?(Arbor.Memory.IdentityOps, :reflect, 2)
    assert function_exported?(Arbor.Memory.IdentityOps, :reflect, 3)
    refute function_exported?(Arbor.Memory, :reflect, 2)
    refute function_exported?(Arbor.Memory, :reflect, 3)
  end
end
