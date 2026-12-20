defmodule Arbor.Common.LazyLoaderTest do
  use ExUnit.Case, async: true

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
end
