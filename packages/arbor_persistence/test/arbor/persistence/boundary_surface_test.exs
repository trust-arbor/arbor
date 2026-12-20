defmodule Arbor.Persistence.BoundarySurfaceTest do
  use ExUnit.Case, async: false

  @expected_exports %{
    Arbor.Persistence.BufferedStore => [Arbor.Persistence.BufferedStore.Client],
    Arbor.Persistence.Checkpoint => [
      Arbor.Persistence.Checkpoint.Store.Agent,
      Arbor.Persistence.Checkpoint.Store.ETS
    ],
    Arbor.Persistence.ContractProviders => [],
    Arbor.Persistence.Contracts => [
      Arbor.Persistence.Contracts.AppendOperation,
      Arbor.Persistence.Contracts.Authorization,
      Arbor.Persistence.Contracts.EventBus,
      Arbor.Persistence.Contracts.Filter,
      Arbor.Persistence.Contracts.Record,
      Arbor.Persistence.Contracts.Revision,
      Arbor.Persistence.Contracts.Store,
      Arbor.Persistence.Contracts.VectorRequest
    ],
    Arbor.Persistence.Core => [],
    Arbor.Persistence.Event => [],
    Arbor.Persistence.EventLog => [
      Arbor.Persistence.EventLog.Agent,
      Arbor.Persistence.EventLog.BoundedWorker,
      Arbor.Persistence.EventLog.Client,
      Arbor.Persistence.EventLog.ETS,
      Arbor.Persistence.EventLog.EventRecords,
      Arbor.Persistence.EventLog.Snapshots
    ],
    Arbor.Persistence.Filter => [],
    Arbor.Persistence.QueryableStore => [
      Arbor.Persistence.QueryableStore.Agent,
      Arbor.Persistence.QueryableStore.Client,
      Arbor.Persistence.QueryableStore.ETS
    ],
    Arbor.Persistence.Record => [],
    Arbor.Persistence.Revision => [],
    Arbor.Persistence.Store => [
      Arbor.Persistence.Store.Agent,
      Arbor.Persistence.Store.ETS
    ]
  }

  test "the package has an explicit, strict public module surface" do
    view = Boundary.Mix.View.build()
    source_root = Path.expand("../../../lib", __DIR__) <> "/"

    roots =
      view
      |> Boundary.all()
      |> Enum.filter(fn root ->
        root.app == :arbor_persistence and
          String.starts_with?(root.name.__info__(:compile)[:source] |> to_string(), source_root)
      end)

    actual = Map.new(roots, fn root -> {root.name, Enum.sort(root.exports)} end)
    expected = Map.new(@expected_exports, fn {root, exports} -> {root, Enum.sort(exports)} end)

    assert actual == expected
    assert Enum.all?(roots, &(&1.type == :strict))
    assert Enum.all?(roots, &(&1.check.in and &1.check.out and &1.check.aliases))
    assert Enum.all?(roots, &(&1.dirty_xrefs == MapSet.new()))
  end

  test "every production Persistence module belongs to one of those roots" do
    view = Boundary.Mix.View.build()
    source_root = Path.expand("../../../lib", __DIR__) <> "/"

    modules =
      :arbor_persistence
      |> Application.spec(:modules)
      |> Enum.filter(fn module ->
        String.starts_with?(Atom.to_string(module), "Elixir.Arbor.Persistence.") and
          String.starts_with?(module.__info__(:compile)[:source] |> to_string(), source_root)
      end)

    refute modules == []

    for module <- modules do
      assert %{name: _} = Boundary.for_module(view, module),
             "unclassified production module: #{inspect(module)}"
    end

    assert Boundary.for_module(view, Arbor.Persistence.Core.Authorization).name ==
             Arbor.Persistence.Core

    assert Boundary.for_module(view, Arbor.Persistence.EventLog.ProjectionCore).name ==
             Arbor.Persistence.EventLog

    assert Boundary.for_module(view, Arbor.Persistence.Contracts.EventBus).name ==
             Arbor.Persistence.Contracts

    refute Arbor.Persistence.Events in Application.spec(:arbor_persistence, :modules)

    refute Arbor.Persistence.Core.Authorization in @expected_exports[Arbor.Persistence.Core]

    refute Arbor.Persistence.EventLog.ProjectionCore in @expected_exports[
             Arbor.Persistence.EventLog
           ]
  end

  test "structured queries belong to the QueryableStore client" do
    client = Arbor.Persistence.QueryableStore.Client

    for {name, arities} <- [query: [3, 4], count: [3, 4], aggregate: [5, 6]],
        arity <- arities do
      assert function_exported?(client, name, arity)
      refute function_exported?(Arbor.Persistence.Core, name, arity)
    end
  end
end
