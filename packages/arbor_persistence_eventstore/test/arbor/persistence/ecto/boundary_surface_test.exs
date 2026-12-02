defmodule Arbor.Persistence.Ecto.BoundarySurfaceTest do
  use ExUnit.Case, async: false

  @expected_exports [
    Arbor.Persistence.Ecto.EventLog,
    Arbor.Persistence.Ecto.EventLogSchema,
    Arbor.Persistence.Ecto.EventSerializer,
    Arbor.Persistence.Ecto.EventStore
  ]

  @expected_deps [
    {Arbor.Persistence.Event, :runtime},
    {Arbor.Persistence.EventLog, :runtime},
    {EventStore, :runtime},
    {Jason, :runtime},
    {Logger, :runtime},
    {Mix, :runtime},
    {Postgrex, :runtime}
  ]

  test "the adapter has an explicit, strict public SPI" do
    project = Mix.Project.config()

    assert :boundary in (project[:compilers] || [])
    assert Enum.any?(project[:deps], &(elem(&1, 0) == :boundary))

    view = Boundary.Mix.View.build()
    root = Boundary.for_module(view, Arbor.Persistence.Ecto)
    [definition] = Keyword.fetch!(Arbor.Persistence.Ecto.__info__(:attributes), Boundary)

    assert root.name == Arbor.Persistence.Ecto
    assert Enum.sort(root.exports) == Enum.sort(@expected_exports)
    assert Enum.sort(root.deps) == Enum.sort(@expected_deps)
    assert definition.opts[:top_level?] == true
    assert root.type == :strict
    assert root.check.in and root.check.out and root.check.aliases
    assert root.dirty_xrefs == MapSet.new()
  end

  test "the application supervisor stays inside the adapter boundary" do
    view = Boundary.Mix.View.build()
    source_root = Path.expand("../../../../lib", __DIR__) <> "/"

    modules =
      :arbor_persistence_eventstore
      |> Application.spec(:modules)
      |> Enum.filter(fn module ->
        String.starts_with?(module.__info__(:compile)[:source] |> to_string(), source_root)
      end)

    refute modules == []

    for module <- modules do
      assert Boundary.for_module(view, module).name == Arbor.Persistence.Ecto,
             "unclassified adapter module: #{inspect(module)}"
    end

    refute Arbor.Persistence.Ecto.Application in Boundary.for_module(view, Arbor.Persistence.Ecto).exports
  end
end
