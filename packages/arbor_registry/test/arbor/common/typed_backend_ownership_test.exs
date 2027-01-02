defmodule Arbor.Registry.TypedBackendOwnershipTest do
  use ExUnit.Case, async: true

  @registries [
    Arbor.Common.HandlerRegistry,
    Arbor.Common.ComputeRegistry,
    Arbor.Common.ReadableRegistry,
    Arbor.Common.WriteableRegistry,
    Arbor.Common.PipelineResolver
  ]
  @contracts [
    Arbor.Contracts.Handler,
    Arbor.Contracts.Handler.Composable,
    Arbor.Contracts.Handler.Computable,
    Arbor.Contracts.Handler.ComputePolicy,
    Arbor.Contracts.Handler.Readable,
    Arbor.Contracts.Handler.Writeable,
    Arbor.Contracts.Handler.ScopedContext
  ]

  test "typed backend registries have one normal Registry library owner" do
    for module <- @registries do
      assert {:module, ^module} = Code.ensure_loaded(module)
      assert Application.get_application(module) == :arbor_registry
    end
  end

  test "backend port contracts travel with their lowest library consumer" do
    for module <- @contracts do
      assert {:module, ^module} = Code.ensure_loaded(module)
      assert Application.get_application(module) == :arbor_registry
    end
  end
end
