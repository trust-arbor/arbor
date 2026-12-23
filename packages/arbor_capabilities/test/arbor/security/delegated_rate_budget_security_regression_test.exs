defmodule Arbor.Security.DelegatedRateBudgetSecurityRegressionTest do
  @moduledoc """
  Security regression: delegation multiplied a rate limit.

  A use was counted for the principal that made it, and only there. The holder
  of a capability with `rate_limit: 3` could hand out copies, and each copy
  brought three uses of its own. Every use now also counts against the
  capabilities that the used one was delegated from.
  """

  use ExUnit.Case, async: false
  @moduletag :fast

  alias Arbor.Contracts.Security.Identity
  alias Arbor.Security
  alias Arbor.Security.Identity.Registry
  alias Arbor.Security.TestCapabilityMutation

  setup do
    [holder, first, second] =
      for name <- ["holder", "first", "second"] do
        {:ok, identity} = Identity.generate(name: "delegated-rate-budget-#{name}")
        :ok = Registry.register_fixture(identity)

        on_exit(fn ->
          TestCapabilityMutation.revoke_all(identity.agent_id)
          Security.deregister_identity_fixture(identity.agent_id)
        end)

        {:ok, proof} =
          Security.build_signing_authority_acquisition_proof(
            identity.agent_id,
            identity.private_key,
            purpose: :delegated_rate_budget_security_regression
          )

        {:ok, authority} = Security.open_ephemeral_signing_authority(proof, identity.private_key)
        %{id: identity.agent_id, authority: authority}
      end

    tool = "arbor://shell/exec/budget_#{System.unique_integer([:positive])}"
    %{holder: holder, first: first, second: second, tool: tool}
  end

  test "security regression: copies spend the holder's limit instead of bringing their own",
       ctx do
    root = grant(ctx.holder, ctx.tool, %{rate_limit: 3})
    delegate(root, ctx.holder, ctx.first)
    delegate(root, ctx.holder, ctx.second)

    assert [true, true, true, false, false] =
             Enum.map(
               [ctx.first, ctx.second, ctx.first, ctx.second, ctx.holder],
               &use?(&1, ctx.tool)
             )
  end

  test "security regression: a copy of a copy counts against every capability above it", ctx do
    root = grant(ctx.holder, ctx.tool, %{rate_limit: 2})
    copy = delegate(root, ctx.holder, ctx.first)
    delegate(copy, ctx.first, ctx.second)

    assert use?(ctx.second, ctx.tool)
    assert use?(ctx.holder, ctx.tool)

    for spender <- [ctx.second, ctx.first, ctx.holder], do: refute(use?(spender, ctx.tool))
  end

  test "security regression: copies still share a limit when the original is used up", ctx do
    root = grant(ctx.holder, ctx.tool <> "/**", %{rate_limit: 1}, max_uses: 1)
    delegate(root, ctx.holder, ctx.first)
    delegate(root, ctx.holder, ctx.second)

    # The holder's only use, on another resource, leaves the shared limit alone.
    assert use?(ctx.holder, ctx.tool <> "/other")
    assert {:error, :not_found} = TestCapabilityMutation.get_capability(root.id)

    assert use?(ctx.first, ctx.tool <> "/shared")
    refute use?(ctx.second, ctx.tool <> "/shared")
  end

  test "a copy with a lower limit keeps it and does not lower the holder's", ctx do
    root = grant(ctx.holder, ctx.tool, %{rate_limit: 3})
    delegate(root, ctx.holder, ctx.first, %{rate_limit: 1})

    # The copy is used first, so this also creates the holder's budget.
    assert use?(ctx.first, ctx.tool)

    # Refused uses cost the holder nothing.
    for _ <- 1..5, do: refute(use?(ctx.first, ctx.tool))

    assert use?(ctx.holder, ctx.tool)
    assert use?(ctx.holder, ctx.tool)
    refute use?(ctx.holder, ctx.tool)
  end

  test "a limit that only the copy has does not bind the holder", ctx do
    root = grant(ctx.holder, ctx.tool, %{})
    delegate(root, ctx.holder, ctx.first, %{rate_limit: 1})

    assert use?(ctx.first, ctx.tool)
    refute use?(ctx.first, ctx.tool)
    for _ <- 1..5, do: assert(use?(ctx.holder, ctx.tool))
  end

  test "a capability that returns to its first holder is counted once per use", ctx do
    root = grant(ctx.holder, ctx.tool <> "/**", %{rate_limit: 2})
    copy = delegate(root, ctx.holder, ctx.first)
    # Only a part can come back. A copy of the whole would replace the root.
    returned = delegate(copy, ctx.first, ctx.holder, %{}, ctx.tool <> "/tool")
    assert returned.principal_id == ctx.holder.id

    assert use?(ctx.holder, ctx.tool <> "/tool")
    assert use?(ctx.holder, ctx.tool <> "/tool")
    refute use?(ctx.holder, ctx.tool <> "/tool")
  end

  test "a grant of someone else has its own budget", ctx do
    root = grant(ctx.holder, ctx.tool, %{rate_limit: 1})
    delegate(root, ctx.holder, ctx.first)
    grant(ctx.second, ctx.tool, %{rate_limit: 1})

    assert use?(ctx.first, ctx.tool)
    refute use?(ctx.holder, ctx.tool)
    assert use?(ctx.second, ctx.tool)
  end

  defp grant(holder, resource, constraints, opts \\ []) do
    {:ok, capability} =
      Security.grant_fixture(
        [
          principal: holder.id,
          resource: resource,
          constraints: constraints,
          delegation_depth: 3
        ] ++ opts
      )

    capability
  end

  defp delegate(capability, from, to, constraints \\ %{}, part \\ nil) do
    {:ok, copy} =
      Security.delegate(capability.id, to.id,
        actor_authority: from.authority,
        constraints: constraints,
        resource_uri: part || capability.resource_uri
      )

    copy
  end

  defp use?(spender, resource) do
    case Security.authorize(spender.id, resource) do
      {:ok, :authorized} -> true
      {:error, {:constraint_violated, :rate_limit, %{remaining: 0}}} -> false
    end
  end
end
