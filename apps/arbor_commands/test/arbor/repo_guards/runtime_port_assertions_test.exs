defmodule Arbor.RepoGuards.RuntimePortAssertionsTest do
  use ExUnit.Case, async: true
  alias Arbor.RepoGuards.RuntimePortAssertions
  @moduletag :fast

  alias Arbor.RepoGuards.RuntimePortFixtures.{CorrectRole, ReboundRole, ShadowedRole, WrongRole}

  test "compiled zero-arity calls distinguish the requested port from a different role" do
    assert calls(CorrectRole) == %{invocation_audit: [current_id: 0]}
    assert calls(WrongRole) == %{trust: [current_id: 0]}
    refute Map.has_key?(calls(WrongRole), :invocation_audit)
  end

  test "compiled rebinding and nested shadowing cannot credit the earlier provider role" do
    refute Map.has_key?(calls(ReboundRole), :invocation_audit)
    refute Map.has_key?(calls(ShadowedRole), :invocation_audit)
  end

  defp calls(module) do
    {:ok, {^module, [abstract_code: {:raw_abstract_v1, forms}]}} =
      :beam_lib.chunks(:code.which(module), [:abstract_code])

    RuntimePortAssertions.provider_calls(forms)
  end
end
