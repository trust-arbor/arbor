defmodule Arbor.Memory.TemporalGroupingOwnershipTest do
  use ExUnit.Case, async: true

  alias Arbor.Memory.WorkingMemory

  @moduletag :fast

  test "the grouping helper has only the Memory application as its compiled owner" do
    memory_modules = Application.spec(:arbor_memory, :modules) || []
    runtime_modules = Application.spec(:arbor_kernel_runtime, :modules) || []

    assert Arbor.Memory.TemporalGrouping in memory_modules
    refute Arbor.Memory.TemporalGrouping in runtime_modules
    refute Arbor.Common.TemporalGrouping in runtime_modules

    assert {:module, Arbor.Memory.TemporalGrouping} =
             Code.ensure_loaded(Arbor.Memory.TemporalGrouping)

    assert Application.get_application(Arbor.Memory.TemporalGrouping) == :arbor_memory
    assert :code.which(Arbor.Common.TemporalGrouping) == :non_existing
  end

  test "WorkingMemory implementation imports the Memory helper, not the former Common helper" do
    assert Code.ensure_loaded?(WorkingMemory.Core)
    beam = :code.which(WorkingMemory.Core)
    assert is_list(beam)
    assert {:ok, {WorkingMemory.Core, [imports: imports]}} = :beam_lib.chunks(beam, [:imports])

    assert {Arbor.Memory.TemporalGrouping, :group_by_time, 2} in imports
    assert {Arbor.Memory.TemporalGrouping, :format_grouped, 3} in imports

    assert {:ok, {WorkingMemory, [imports: public_imports]}} =
             :beam_lib.chunks(:code.which(WorkingMemory), [:imports])

    for imports <- [imports, public_imports] do
      refute Enum.any?(imports, fn {module, _function, _arity} ->
               module == Arbor.Common.TemporalGrouping
             end)
    end
  end
end
