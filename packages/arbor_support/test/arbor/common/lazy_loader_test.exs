defmodule Arbor.Common.LazyLoaderTest do
  use ExUnit.Case, async: false

  alias Arbor.Common.LazyLoader

  @moduletag :fast

  test "the optional-module bridge has exactly one Support owner" do
    assert Code.ensure_loaded?(LazyLoader)

    support_modules = Application.spec(:arbor_support, :modules) || []
    runtime_modules = Application.spec(:arbor_kernel_runtime, :modules) || []

    assert LazyLoader in support_modules
    refute LazyLoader in runtime_modules
    assert Application.get_application(LazyLoader) == :arbor_support
    assert "arbor_support" in Path.split(List.to_string(:code.which(LazyLoader)))
  end

  test "loadable and absent exports retain their current results" do
    assert LazyLoader.exported?(Enum, :map, 2)
    refute LazyLoader.exported?(Enum, :no_such_function, 2)
    refute LazyLoader.exported?(Arbor.Common.NoSuchLazyModule, :map, 2)
    refute LazyLoader.exported?(Enum, :map, -1)
  end

  test "a cold module is loaded before its export is checked" do
    suffix = System.unique_integer([:positive, :monotonic])
    module = Module.concat(__MODULE__, "ColdProbe#{suffix}")

    tmp_dir =
      Path.join(
        System.tmp_dir!(),
        "arbor-lazy-loader-#{Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)}"
      )

    File.mkdir!(tmp_dir)
    beam_path = Path.join(tmp_dir, "#{module}.beam")

    try do
      {:module, ^module, beam, _} =
        Module.create(module, quote(do: def(probe(), do: :ready)), Macro.Env.location(__ENV__))

      File.write!(beam_path, beam)
      :code.purge(module)
      :code.delete(module)
      assert :code.is_loaded(module) == false

      Code.append_path(tmp_dir)
      assert LazyLoader.exported?(module, :probe, 0)
      assert {:file, loaded_path} = :code.is_loaded(module)
      assert File.read!(loaded_path) == beam
      assert apply(module, :probe, []) == :ready
    after
      Code.delete_path(tmp_dir)
      :code.purge(module)
      :code.delete(module)
      File.rm_rf!(tmp_dir)
    end

    assert :code.is_loaded(module) == false
    refute String.to_charlist(tmp_dir) in :code.get_path()
    refute File.exists?(tmp_dir)
  end
end
