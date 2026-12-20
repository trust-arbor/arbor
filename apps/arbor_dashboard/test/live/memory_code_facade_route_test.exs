defmodule Arbor.Dashboard.MemoryCodeFacadeRouteTest do
  use ExUnit.Case, async: true

  @moduletag :fast

  test "the compiled code tab imports Memory Code list_code/1" do
    consumer = Arbor.Dashboard.Live.MemoryLive
    beam = :code.which(consumer)
    assert is_list(beam)
    assert {:ok, {^consumer, [imports: imports]}} = :beam_lib.chunks(beam, [:imports])

    assert {Arbor.Memory.Code, :list_code, 1} in imports
    refute {Arbor.Memory, :list_code, 1} in imports
    refute {Arbor.Memory.CodeStore, :list, 1} in imports
  end
end
