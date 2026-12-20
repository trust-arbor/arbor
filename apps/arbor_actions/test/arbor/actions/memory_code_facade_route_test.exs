defmodule Arbor.Actions.MemoryCodeFacadeRouteTest do
  use ExUnit.Case, async: true

  @moduletag :fast

  @routes [
    {Arbor.Actions.MemoryCode.StoreCode, :store_code, 2},
    {Arbor.Actions.MemoryCode.ListCode, :list_code, 2},
    {Arbor.Actions.MemoryCode.DeleteCode, :delete_code, 2},
    {Arbor.Actions.MemoryCode.ViewCode, :get_code, 2},
    {Arbor.Actions.MemoryCode.ViewCode, :find_code_by_purpose, 2}
  ]

  test "compiled code actions import the Memory Code facade" do
    for {consumer, function, arity} <- @routes do
      beam = :code.which(consumer)
      assert is_list(beam)
      assert {:ok, {^consumer, [imports: imports]}} = :beam_lib.chunks(beam, [:imports])

      assert {Arbor.Memory.Code, function, arity} in imports
      refute {Arbor.Memory, function, arity} in imports

      refute Enum.any?(imports, fn {module, _function, _arity} ->
               module == Arbor.Memory.CodeStore
             end)
    end
  end
end
