defmodule Arbor.RepoGuards.RegistryCoreCustodyRouteTest do
  use ExUnit.Case, async: true

  @registries [
    Arbor.Common.ActionRegistry,
    Arbor.Common.ComputeRegistry,
    Arbor.Common.HandlerRegistry,
    Arbor.Common.PipelineResolver,
    Arbor.Common.ReadableRegistry,
    Arbor.Common.WriteableRegistry
  ]

  test "registry core registration uses the public custody mechanism without the host facade" do
    for registry <- @registries do
      assert Code.ensure_loaded?(registry)

      {:ok, {^registry, [imports: imports]}} =
        :beam_lib.chunks(:code.which(registry), [:imports])

      assert {Arbor.Custody, :supervised_registered_child_pid, 4} in imports,
             "#{inspect(registry)} must use the canonical custody mechanism"

      refute {Arbor.Common, :supervised_registered_child_pid, 4} in imports,
             "#{inspect(registry)} must not depend on the Kernel Runtime facade for custody"
    end
  end
end
