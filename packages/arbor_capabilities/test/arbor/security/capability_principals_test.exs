defmodule Arbor.Security.CapabilityPrincipalsTest do
  use ExUnit.Case, async: false

  alias Arbor.Security

  @moduletag :fast

  test "lists each principal that holds a capability, once" do
    holder = principal()
    caps = for path <- ["one", "two"], do: grant!(holder, "arbor://fs/read/#{path}")

    assert {:ok, principals} = Security.list_capability_principals()
    assert Enum.count(principals, &(&1 == holder)) == 1

    [first, second] = caps
    :ok = Security.revoke_fixture(first.id)
    assert {:ok, principals} = Security.list_capability_principals()
    assert holder in principals

    :ok = Security.revoke_fixture(second.id)
    assert {:ok, principals} = Security.list_capability_principals()
    refute holder in principals
  end

  defp grant!(principal, resource) do
    {:ok, cap} = Security.grant_fixture(principal: principal, resource: resource)
    cap
  end

  defp principal,
    do: "agent_" <> Base.encode16(:crypto.strong_rand_bytes(32), case: :lower)
end
