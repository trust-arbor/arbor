defmodule Arbor.Persistence.BufferedStoreClientSurfaceTest do
  use ExUnit.Case, async: true

  @expected [
    authority_mode: 1,
    hydration_status: 1,
    authoritative_get: 2,
    authoritative_list: 1,
    authoritative_list_by_prefix: 2,
    authoritative_entries: 1,
    authoritative_entries_matching: 2,
    acknowledged_put: 3,
    acknowledged_delete: 2,
    acknowledged_compare_and_swap: 4,
    acknowledged_compare_and_delete: 3
  ]

  test "BufferedStore client owns the named operations formerly on Core" do
    client = Arbor.Persistence.BufferedStore.Client
    assert Code.ensure_loaded?(client)
    assert Code.ensure_loaded?(Arbor.Persistence.Core)

    for {function, arity} <- @expected do
      assert function_exported?(client, function, arity)
      refute function_exported?(Arbor.Persistence.Core, :"buffered_store_#{function}", arity)
    end
  end
end
