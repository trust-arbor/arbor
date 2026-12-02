defmodule Arbor.Persistence.SQL.BoundarySurfaceTest do
  use ExUnit.Case, async: false

  @expected_roots %{
    Arbor.Persistence.SQL => [Arbor.Persistence.SQL.Repo],
    Arbor.Persistence.Schemas => [
      Arbor.Persistence.Schemas.Event,
      Arbor.Persistence.Schemas.EventLogOperation,
      Arbor.Persistence.Schemas.Record
    ],
    Arbor.Persistence.EventLog.Ecto => [],
    Arbor.Persistence.EventLog.PostgresRepair => [],
    Arbor.Persistence.QueryableStore.Postgres => [],
    Arbor.Persistence.MigrationHelper => [],
    Arbor.Persistence.SQLiteBusyTimeout => []
  }

  @expected_deps %{
    Arbor.Persistence.SQL => [
      Ecto,
      Ecto.Adapters.Postgres,
      Ecto.Adapters.SQL,
      Ecto.Adapters.SQLite3
    ],
    Arbor.Persistence.Schemas => [
      Arbor.Persistence.ContractProviders,
      Arbor.Persistence.Event,
      Ecto
    ],
    Arbor.Persistence.EventLog.Ecto => [
      Arbor.Persistence.Event,
      Arbor.Persistence.EventLog,
      Arbor.Persistence.SQL,
      Arbor.Persistence.SQLiteBusyTimeout,
      Arbor.Persistence.Schemas,
      DBConnection,
      Ecto,
      Ecto.Adapters.Postgres,
      Ecto.Adapters.SQL,
      Ecto.Adapters.SQLite3,
      Logger
    ],
    Arbor.Persistence.EventLog.PostgresRepair => [
      Arbor.Persistence.Event,
      Arbor.Persistence.EventLog,
      Arbor.Persistence.SQL,
      Ecto,
      Ecto.Adapters.Postgres,
      Mix
    ],
    Arbor.Persistence.QueryableStore.Postgres => [
      Arbor.Persistence.ContractProviders,
      Arbor.Persistence.Contracts,
      Arbor.Persistence.SQL,
      Arbor.Persistence.Schemas,
      Ecto,
      Ecto.Adapters.Postgres,
      Ecto.Adapters.SQLite3,
      Jason,
      Logger
    ],
    Arbor.Persistence.MigrationHelper => [
      Ecto,
      Ecto.Adapters.Postgres,
      Ecto.Adapters.SQLite3,
      Ecto.Migration
    ],
    Arbor.Persistence.SQLiteBusyTimeout => [DBConnection, Ecto, Ecto.Adapters.SQL, Exqlite]
  }

  test "the SQL adapter has explicit strict roots and exports" do
    project = Mix.Project.config()
    source_root = Path.expand("../../../../lib", __DIR__) <> "/"

    assert :boundary in (project[:compilers] || [])
    assert Enum.any?(project[:deps], &(elem(&1, 0) == :boundary))

    view = Boundary.Mix.View.build()

    actual =
      view
      |> Boundary.all()
      |> Enum.filter(fn root ->
        root.app == :arbor_persistence_sql and
          String.starts_with?(root.name.__info__(:compile)[:source] |> to_string(), source_root)
      end)
      |> Map.new(fn root -> {root.name, Enum.sort(root.exports)} end)

    expected = Map.new(@expected_roots, fn {root, exports} -> {root, Enum.sort(exports)} end)
    assert actual == expected

    for root_name <- Map.keys(@expected_roots) do
      root = Boundary.for_module(view, root_name)
      [definition] = Keyword.fetch!(root_name.__info__(:attributes), Boundary)

      assert definition.opts[:top_level?] == true

      assert Enum.sort(root.deps) ==
               Enum.sort(Enum.map(Map.fetch!(@expected_deps, root_name), &{&1, :runtime}))

      assert root.type == :strict
      assert root.check.in and root.check.out and root.check.aliases
      assert root.dirty_xrefs == MapSet.new()
    end

    test_support = Boundary.for_module(view, Arbor.Persistence.SQL.TestSupport)
    assert test_support.type == :strict

    assert Enum.sort(test_support.exports) ==
             Enum.sort([
               Arbor.Persistence.SQL.TestSupport.DatabaseCase,
               Arbor.Persistence.SQL.TestSupport.PostgresDelayProxy
             ])
  end

  test "every production module belongs to its package root" do
    view = Boundary.Mix.View.build()
    source_root = Path.expand("../../../../lib", __DIR__) <> "/"

    modules =
      :arbor_persistence_sql
      |> Application.spec(:modules)
      |> Enum.filter(fn module ->
        String.starts_with?(module.__info__(:compile)[:source] |> to_string(), source_root)
      end)

    assert length(modules) == 13

    for module <- modules do
      assert %{app: :arbor_persistence_sql} = Boundary.for_module(view, module),
             "unclassified SQL adapter module: #{inspect(module)}"
    end

    assert Boundary.for_module(view, Arbor.Persistence.SQL.Config).name == Arbor.Persistence.SQL

    assert Boundary.for_module(view, Mix.Tasks.Arbor.EventLog.Repair).name ==
             Arbor.Persistence.EventLog.PostgresRepair

    refute Arbor.Persistence.SQL.Config in Boundary.for_module(view, Arbor.Persistence.SQL).exports

    refute Arbor.Persistence.EventLog.PostgresRepair in Boundary.for_module(
             view,
             Arbor.Persistence.EventLog.Ecto
           ).exports
  end
end
