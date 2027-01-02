defmodule Arbor.RegistryStandaloneOwnershipTest do
  use ExUnit.Case, async: false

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

  test "predefined typed instances start without a host and keep protected local state" do
    refute :arbor_kernel_runtime in Enum.map(Application.loaded_applications(), &elem(&1, 0))
    assert Process.whereis(:arbor_registry) == nil

    for {registry, table} <- [
          {Arbor.Common.HandlerRegistry, :handler_registry},
          {Arbor.Common.ComputeRegistry, :compute_registry},
          {Arbor.Common.ReadableRegistry, :readable_registry},
          {Arbor.Common.WriteableRegistry, :writeable_registry},
          {Arbor.Common.PipelineResolver, :pipeline_resolver}
        ] do
      assert Process.whereis(registry) == nil
      pid = start_supervised!(registry)
      assert :ets.info(table, :owner) == pid
      assert :ets.info(table, :protection) == :protected
      heir = :ets.info(table, :heir)
      assert is_pid(heir)
      on_exit(fn -> if Process.alive?(heir), do: Process.exit(heir, :kill) end)
      assert {:error, :not_found} = registry.resolve("missing")

      assert {:error, :unauthenticated_remote_resolution} =
               registry.resolve("missing", node: :remote@host)

      assert :ok = registry.lock_core(1_000)
      assert registry.core_locked?()
      assert {:error, :test_only} = registry.reset()
      assert {:error, :test_only} = registry.restore(registry.snapshot())
    end

    assert Process.whereis(:arbor_registry) == nil
    assert :code.which(Arbor.Common.Config) == :non_existing
  end
end
