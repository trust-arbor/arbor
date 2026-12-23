defmodule Arbor.Security.DelegationChainSecurityRegressionTest do
  @moduledoc """
  Security regression tests: a delegated capability names every capability it
  descends from, and it is stored only while its parent is live.

  Its signed delegation chain is what leads a revocation to it once the
  capabilities in between are gone, see `RevocationReachSecurityRegressionTest`.
  But the system authority only checked that the records in a chain fit
  together, so the holder of B in A -> B -> C could assemble C with the record
  B -> C alone and leave A out. And the chain is no part of what the authority's
  receipt covers: it could be exchanged between admission and storage, and a
  receipt could be kept until after the parent was revoked.
  """

  use ExUnit.Case, async: false
  @moduletag :fast

  alias Arbor.Contracts.Security.{Capability, Identity}
  alias Arbor.Security
  alias Arbor.Security.Capability.Signer
  alias Arbor.Security.{CapabilityStore, SystemAuthority}
  alias Arbor.Security.Identity.Registry
  alias Arbor.Security.TestCapabilityMutation

  @uri "arbor://fs/read/delegation-chain/**"
  @file_uri "arbor://fs/read/delegation-chain/note.txt"

  @refused {:error, :capability_mutation_unauthorized}
  @wrong_chains ["empty", "cut short", "from another tree", "too long", "forged"]

  setup do
    [a, b, c, stranger, operator] =
      for name <- ["a", "b", "c", "stranger", "operator"] do
        {:ok, identity} = Identity.generate(name: "delegation-chain-#{name}")
        :ok = Registry.register_fixture(identity)
        identity
      end

    on_exit(fn ->
      for %{agent_id: principal} <- [a, b, c, stranger, operator] do
        TestCapabilityMutation.revoke_all(principal)
        Security.deregister_identity_fixture(principal)
      end
    end)

    {:ok, _} =
      Security.grant_fixture(principal: operator.agent_id, resource: "arbor://security/revoke/**")

    ctx = %{
      a: a,
      b: b,
      c: c,
      stranger: stranger,
      a_authority: open_authority!(a),
      b_authority: open_authority!(b),
      operator_authority: open_authority!(operator)
    }

    # A holds the root and has delegated it to B.
    {:ok, root} =
      Security.grant_fixture(principal: a.agent_id, resource: @uri, delegation_depth: 3)

    {:ok, middle} = Security.delegate(root.id, b.agent_id, actor_authority: ctx.a_authority)
    Map.merge(ctx, %{root: root, middle: middle})
  end

  test "security regression: the authority refuses a chain that is not the parent's plus one",
       ctx do
    {child, link} = hand_built(ctx)

    for variant <- @wrong_chains do
      assert admit(ctx, %{child | delegation_chain: chain(variant, ctx, link)}) == @refused,
             "admitted with a chain that is #{variant}"
    end

    assert {:ok, _child, _receipt} =
             admit(ctx, %{child | delegation_chain: chain("whole", ctx, link)})
  end

  test "security regression: the store refuses a chain exchanged after its admission", ctx do
    for variant <- @wrong_chains do
      {admitted, link, receipt} = admitted!(ctx)
      exchanged = %{admitted | delegation_chain: chain(variant, ctx, link)}

      assert CapabilityStore.put_authorized(exchanged, :delegate, receipt) == @refused,
             "stored with a chain that is #{variant}"

      refute allowed?(ctx.c)
    end

    {admitted, _link, receipt} = admitted!(ctx)
    assert {:ok, _stored} = CapabilityStore.put_authorized(admitted, :delegate, receipt)
    assert allowed?(ctx.c)
  end

  test "security regression: a receipt from before a revocation stores nothing after it", ctx do
    {admitted, _link, receipt} = admitted!(ctx)

    assert :ok = Security.revoke(ctx.root.id, actor_authority: ctx.operator_authority)
    refute allowed?(ctx.b)

    assert {:error, :capability_mutation_unauthorized} =
             CapabilityStore.put_authorized(admitted, :delegate, receipt)

    refute allowed?(ctx.c)
    assert {:ok, []} = Security.list_capabilities(ctx.c.agent_id)
  end

  # The store keeps one capability per holder and resource. B could hand A a
  # copy that replaced A's own, and with it the capability to revoke B by.
  test "security regression: a delegation cannot replace a capability it descends from", ctx do
    assert {:error, :capability_mutation_unauthorized} =
             Security.delegate(ctx.middle.id, ctx.a.agent_id, actor_authority: ctx.b_authority)

    assert {:ok, root} = TestCapabilityMutation.get_capability(ctx.root.id)
    assert root == ctx.root

    assert :ok = Security.revoke(ctx.root.id, actor_authority: ctx.operator_authority)
    refute allowed?(ctx.b)
  end

  test "Security.delegate/3 names every ancestor, and a narrower copy may go back", ctx do
    assert {:ok, child} =
             Security.delegate(ctx.middle.id, ctx.c.agent_id, actor_authority: ctx.b_authority)

    assert Enum.map(child.delegation_chain, & &1.parent_capability_id) ==
             [ctx.root.id, ctx.middle.id]

    assert allowed?(ctx.c)

    assert {:ok, _narrower} =
             Security.delegate(ctx.middle.id, ctx.a.agent_id,
               actor_authority: ctx.b_authority,
               resource_uri: @file_uri
             )
  end

  # What B can assemble itself: a child of its own capability, for C, and the
  # record that B really signed for it.
  defp hand_built(ctx) do
    {:ok, child} =
      Capability.new(
        resource_uri: @uri,
        principal_id: ctx.c.agent_id,
        parent_capability_id: ctx.middle.id,
        delegation_depth: ctx.middle.delegation_depth - 1,
        metadata: %{"granter_id" => ctx.b.agent_id}
      )

    {child, Signer.sign_delegation(ctx.middle, child, ctx.b.private_key)}
  end

  defp admitted!(ctx) do
    {child, link} = hand_built(ctx)
    {:ok, admitted, receipt} = admit(ctx, %{child | delegation_chain: chain("whole", ctx, link)})
    {admitted, link, receipt}
  end

  defp chain("whole", ctx, link), do: ctx.middle.delegation_chain ++ [link]
  defp chain("empty", _ctx, _link), do: []

  # These three consist of correctly signed records that fit together.
  defp chain("cut short", _ctx, link), do: [link]
  defp chain("from another tree", ctx, link), do: [strangers_record(ctx, ctx.middle), link]

  defp chain("too long", ctx, link),
    do: [strangers_record(ctx, ctx.root) | chain("whole", ctx, link)]

  defp chain("forged", ctx, link) do
    [record] = ctx.middle.delegation_chain
    [%{record | delegator_signature: <<0::512>>}, link]
  end

  # An accomplice claims to have delegated `capability`.
  defp strangers_record(ctx, capability) do
    {:ok, elsewhere} =
      Capability.new(
        resource_uri: "arbor://fs/read/elsewhere",
        principal_id: ctx.stranger.agent_id,
        delegation_depth: 3
      )

    Signer.sign_delegation(elsewhere, capability, ctx.stranger.private_key)
  end

  defp admit(ctx, child),
    do: SystemAuthority.authorize_capability_mutation(ctx.b_authority, :delegate, child)

  defp allowed?(%{agent_id: principal}),
    do: match?({:ok, _}, Security.authorize(principal, @file_uri, nil, verify_identity: false))

  defp open_authority!(identity) do
    {:ok, proof} =
      Security.build_signing_authority_acquisition_proof(identity.agent_id, identity.private_key,
        purpose: :delegation_chain_security_regression
      )

    {:ok, authority} = Security.open_ephemeral_signing_authority(proof, identity.private_key)
    authority
  end
end
