defmodule Arbor.RepoGuards.PersistenceBufferedStorePublicSurfaceTest do
  use ExUnit.Case, async: true

  @moduletag :fast

  @client Arbor.Persistence.BufferedStore.Client
  @expected_imports [
    {@client, :authority_mode, 1},
    {@client, :hydration_status, 1},
    {@client, :authoritative_get, 2},
    {@client, :authoritative_list, 1},
    {@client, :authoritative_list_by_prefix, 2},
    {@client, :authoritative_entries, 1},
    {@client, :acknowledged_put, 3},
    {@client, :acknowledged_delete, 2},
    {@client, :acknowledged_compare_and_swap, 4},
    {@client, :acknowledged_compare_and_delete, 3}
  ]
  @retired_imports [
    {Arbor.Persistence.Core, :buffered_store_authority_mode, 1},
    {Arbor.Persistence.Core, :buffered_store_hydration_status, 1},
    {Arbor.Persistence.Core, :buffered_store_authoritative_get, 2},
    {Arbor.Persistence.Core, :buffered_store_authoritative_list, 1},
    {Arbor.Persistence.Core, :buffered_store_authoritative_list_by_prefix, 2},
    {Arbor.Persistence.Core, :buffered_store_authoritative_entries, 1},
    {Arbor.Persistence.Core, :buffered_store_acknowledged_put, 3},
    {Arbor.Persistence.Core, :buffered_store_acknowledged_delete, 2},
    {Arbor.Persistence.Core, :buffered_store_acknowledged_compare_and_swap, 4},
    {Arbor.Persistence.Core, :buffered_store_acknowledged_compare_and_delete, 3}
  ]

  test "the product facade imports the BufferedStore client, not Core wrappers" do
    facade = Arbor.Persistence
    assert Code.ensure_loaded?(facade)
    beam = :code.which(facade)
    assert is_list(beam)
    assert {:ok, {^facade, [imports: imports]}} = :beam_lib.chunks(beam, [:imports])

    assert MapSet.subset?(MapSet.new(@expected_imports), MapSet.new(imports))
    assert Enum.filter(imports, &(&1 in @retired_imports)) == []
  end
end
