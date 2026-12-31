defmodule Arbor.RegistryStandaloneOwnershipTest do
  use ExUnit.Case, async: true

  test "loading the standalone package needs no product host or application callback" do
    assert Application.spec(:arbor_registry, :mod) in [nil, []]
    refute :arbor_kernel_runtime in Enum.map(Application.loaded_applications(), &elem(&1, 0))
    assert :code.which(Arbor.Common.Config) == :non_existing
    assert :code.which(Arbor.Common.ActionRegistry) == :non_existing

    for module <- [
          Arbor.Common.RegistryBase,
          Arbor.Common.RegistryBase.ConfigProvider,
          Arbor.Contracts.Handler.Registry
        ] do
      assert Code.ensure_loaded?(module)
      assert Application.get_application(module) == :arbor_registry
    end
  end
end
