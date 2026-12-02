defmodule Arbor.Persistence.Ecto.BoundarySurfaceTest do
  use ExUnit.Case, async: false

  @expected_exports [
    Arbor.Persistence.Ecto.EventLog,
    Arbor.Persistence.Ecto.EventLogSchema,
    Arbor.Persistence.Ecto.EventSerializer,
    Arbor.Persistence.Ecto.EventStore
  ]

  test "the adapter has an explicit, strict public SPI" do
    project = Mix.Project.config()

    assert :boundary in (project[:compilers] || [])
    assert Enum.any?(project[:deps], &(elem(&1, 0) == :boundary))

    view = Boundary.Mix.View.build()
    root = Boundary.for_module(view, Arbor.Persistence.Ecto)

    assert root.name == Arbor.Persistence.Ecto
    assert Enum.sort(root.exports) == Enum.sort(@expected_exports)
    assert root.type == :strict
    assert root.check.in and root.check.out and root.check.aliases
    assert root.dirty_xrefs == MapSet.new()
  end

  test "the application supervisor stays inside the adapter boundary" do
    view = Boundary.Mix.View.build()

    modules =
      :arbor_persistence_eventstore
      |> Application.spec(:modules)
      |> Enum.filter(&String.starts_with?(Atom.to_string(&1), "Elixir.Arbor.Persistence.Ecto."))

    refute modules == []

    for module <- modules do
      assert Boundary.for_module(view, module).name == Arbor.Persistence.Ecto,
             "unclassified adapter module: #{inspect(module)}"
    end

    assert Boundary.for_module(view, Mix.Tasks.Arbor.EventLog.Migrate).name ==
             Arbor.Persistence.Ecto

    refute Arbor.Persistence.Ecto.Application in @expected_exports
  end
end
