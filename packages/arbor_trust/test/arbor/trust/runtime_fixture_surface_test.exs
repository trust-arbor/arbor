defmodule Arbor.Trust.RuntimeFixtureSurfaceTest do
  use ExUnit.Case, async: true

  @moduletag :fast
  @package_root Path.expand("../../..", __DIR__)

  test "runtime restore fixture belongs to package test support, not the root facade" do
    module = Arbor.Trust.TestSupport.Runtime

    assert Code.ensure_loaded?(module)
    assert Application.get_application(module) == :arbor_trust

    source = module.module_info(:compile)[:source] |> List.to_string()

    assert Path.relative_to(source, @package_root) ==
             "test/support/arbor/trust/test_support/runtime.ex"

    assert function_exported?(module, :restore_runtime_fixture, 0)
    assert function_exported?(module, :restart_capability_grant_owner_fixture, 0)
    assert Code.ensure_loaded?(Arbor.Trust)
    refute function_exported?(Arbor.Trust, :restore_runtime_fixture, 0)
    refute function_exported?(Arbor.Trust, :restart_capability_grant_owner_fixture, 0)
  end
end
