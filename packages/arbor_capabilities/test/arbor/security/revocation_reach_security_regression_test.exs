defmodule Arbor.Security.RevocationReachSecurityRegressionTest do
  @moduledoc """
  Security regression tests: revoking a capability reaches everything that was
  delegated from it, also when a capability in between is already gone.

  A capability leaves the store without a revocation when its last use is spent
  or when a newer one for the same resource replaces it. What was delegated
  from it stays valid, and that is intended. But revocation found descendants
  only through the capabilities in between. With A -> B -> C and B used up,
  revoking A reported success and C kept authorizing.

  The signed delegation chain of a capability names all its ancestors, and
  revocation now follows it as well. `DelegationChainSecurityRegressionTest`
  covers that the chain is complete, and `CapabilityStorePersistenceRegressionTest`
  the cases that need a durable backend.

  Finding 53 in `findings-from-slice-extractions-2026-11-07.md`.
  """

  use ExUnit.Case, async: false
  @moduletag :fast

  alias Arbor.Contracts.Security.{Capability, Identity}
  alias Arbor.Security
  alias Arbor.Security.Capability.Signer
  alias Arbor.Security.CapabilityStore
  alias Arbor.Security.Identity.Registry
  alias Arbor.Security.SignalSync
  alias Arbor.Security.TestBootstrap
  alias Arbor.Security.TestCapabilityMutation

  # Stands in for the signal bus between nodes.
  defmodule PeerTransport do
    @moduledoc false
    def security_sync_transport_configured?, do: true
    def security_sync_role_configured?(_role), do: true

    def subscribe_security_sync(_role, _type),
      do: {:ok, "peer", self(), Application.fetch_env!(:arbor_capabilities, __MODULE__)}

    def unsubscribe(_subscription), do: :ok
    def admit_remote_security_mutation?(_type), do: true
    def emit(_category, _type, _data, _opts), do: :ok
  end

  setup do
    # Unfixed, the last test puts a circle into the store, and the next
    # revocation follows it without end. The limit has to hold for the cleanup
    # below too, so it is set first and lifted last.
    limit_store_heap!()

    identities =
      Map.new([:a, :b, :c, :d, :operator], fn name ->
        {:ok, identity} = Identity.generate(name: "revocation-reach-#{name}")
        :ok = Registry.register_fixture(identity)
        {name, identity}
      end)

    for right <- ["grant", "revoke"] do
      {:ok, _} =
        Security.grant_fixture(
          principal: identities.operator.agent_id,
          resource: "arbor://security/#{right}/**"
        )
    end

    on_exit(fn ->
      for {_name, %{agent_id: principal}} <- identities do
        TestCapabilityMutation.revoke_all(principal)
        Security.deregister_identity_fixture(principal)
      end
    end)

    %{
      identities: identities,
      authorities:
        Map.new(identities, fn {name, identity} -> {name, open_authority!(identity)} end),
      uri: "arbor://fs/read/revocation-reach/#{System.unique_integer([:positive])}"
    }
  end

  describe "with the capability in between used up" do
    for function <- [:revoke, :acknowledged_revoke, :cascade_revoke, :revoke_all] do
      @tag function: function
      test "security regression: #{function}/2 on the root takes the delegated capability", ctx do
        [a, b, c] = line!(ctx, a: [], b: [max_uses: 2], c: [])
        use_up!(ctx, :b, b)

        # Using up B is not a revocation.
        assert allowed?(ctx, :c)

        {target, expected} =
          case ctx.function do
            :revoke -> {a.id, :ok}
            :acknowledged_revoke -> {a.id, {:ok, :applied, a.id}}
            :cascade_revoke -> {a.id, {:ok, 2}}
            :revoke_all -> {a.principal_id, {:ok, 2}}
          end

        opts = [actor_authority: ctx.authorities.operator]
        assert expected == apply(Security, ctx.function, [target, opts])

        refute allowed?(ctx, :c)
        refute held?(ctx, :c, c)
      end
    end

    test "security regression: a longer line goes with its root", ctx do
      [a, b, c, d] = line!(ctx, a: [], b: [max_uses: 3], c: [max_uses: 2], d: [])
      use_up!(ctx, :b, b)
      use_up!(ctx, :c, c)
      assert allowed?(ctx, :d)

      assert :ok = Security.revoke(a.id, actor_authority: ctx.authorities.operator)
      refute allowed?(ctx, :d)
      refute held?(ctx, :d, d)
    end

    test "security regression: both capabilities delegated from it go with the root", ctx do
      [a, b, c] = line!(ctx, a: [], b: [max_uses: 2], c: [])
      sibling = delegate!(ctx, b, :b, :d, [])
      use_up!(ctx, :b, b)

      assert {:ok, 3} = Security.cascade_revoke(a.id, actor_authority: ctx.authorities.operator)
      refute held?(ctx, :c, c)
      refute held?(ctx, :d, sibling)
    end

    test "revoking an unrelated capability leaves the delegated one alone", ctx do
      [a, b, c] = line!(ctx, a: [], b: [max_uses: 2], c: [])
      [other, _delegated] = line!(%{ctx | uri: ctx.uri <> "/other"}, a: [], b: [])
      use_up!(ctx, :b, b)

      assert :ok = Security.revoke(other.id, actor_authority: ctx.authorities.operator)
      assert held?(ctx, :a, a)
      assert held?(ctx, :c, c)
      assert allowed?(ctx, :c)
    end
  end

  # Another node names only the capability that was revoked there. This one
  # follows its own copies, and here too the capability in between is gone.
  test "security regression: a revocation on another node takes the delegated capability", ctx do
    [a, b, c] = line!(ctx, a: [], b: [max_uses: 2], c: [])
    use_up!(ctx, :b, b)

    data = %{capability_ids: [a.id], origin_node: :peer@localhost}
    signal = %{type: :capabilities_cascade_revoked, data: data}
    send(CapabilityStore, {:signal_received, connect_peer!(signal.type), signal})

    refute held?(ctx, :c, c)
    refute allowed?(ctx, :c)
  end

  describe "with a replaced capability" do
    test "security regression: the root takes what was delegated from the replaced one", ctx do
      [a, b, c] = line!(ctx, a: [], b: [], c: [])

      # A second delegation of the same resource to the same agent replaces B.
      replacement = delegate!(ctx, a, :a, :b, [])
      refute held?(ctx, :b, b)
      assert allowed?(ctx, :c)

      assert :ok = Security.revoke(a.id, actor_authority: ctx.authorities.operator)
      refute held?(ctx, :b, replacement)
      refute held?(ctx, :c, c)
      refute allowed?(ctx, :c)
    end
  end

  # Nobody can name a root that is gone, but its holder can still be named.
  describe "with the root itself gone" do
    test "security regression: revoke_all/2 takes what a used-up root left behind", ctx do
      [a, b, c] = line!(ctx, a: [max_uses: 3], b: [], c: [])
      use_up!(ctx, :a, a)
      assert allowed?(ctx, :b)
      assert allowed?(ctx, :c)

      assert {:ok, 2} =
               Security.revoke_all(a.principal_id, actor_authority: ctx.authorities.operator)

      refute held?(ctx, :b, b)
      refute held?(ctx, :c, c)
    end

    test "security regression: revoke_all/2 takes what a replaced root left behind", ctx do
      [a, b] = line!(ctx, a: [], b: [])
      [replacement] = line!(ctx, a: [])
      refute held?(ctx, :a, a)
      assert allowed?(ctx, :b)

      assert {:ok, 2} =
               Security.revoke_all(a.principal_id, actor_authority: ctx.authorities.operator)

      refute held?(ctx, :a, replacement)
      refute held?(ctx, :b, b)
    end

    test "revoke_all/2 for another principal leaves it alone", ctx do
      [a, b] = line!(ctx, a: [max_uses: 2], b: [])
      use_up!(ctx, :a, a)

      assert {:ok, 0} =
               Security.revoke_all(ctx.identities.d.agent_id,
                 actor_authority: ctx.authorities.operator
               )

      assert held?(ctx, :b, b)
    end
  end

  # Expiry cannot leave a live capability behind: none outlives its parent.
  test "an expired capability has no live capability below it", ctx do
    soon = DateTime.add(DateTime.utc_now(), 3600)
    later = DateTime.add(soon, 3600)
    [_a, b, c] = line!(ctx, a: [], b: [expires_at: soon], c: [expires_at: later])

    assert c.expires_at == soon
    assert delegate!(ctx, b, :b, :d, []).expires_at == soon
  end

  # Whoever delegates chooses the id of the new capability. B uses up what it got
  # from A and hands on something unrelated under the same id. The capability
  # that C's was delegated from then seems to be there.
  describe "with the id of a used-up capability in other hands" do
    setup ctx do
      [a, b, c] = line!(ctx, a: [], b: [max_uses: 2], c: [])
      use_up!(ctx, :b, b)
      [unrelated] = line!(%{ctx | uri: ctx.uri <> "-unrelated"}, b: [])
      %{a: a, c: c, disguise: hand_built(ctx, unrelated, :b, :d, b.id)}
    end

    test "security regression: the root still takes what was delegated", ctx do
      assert {:ok, :stored} = CapabilityStore.put_fixture(ctx.disguise)

      assert :ok = Security.revoke(ctx.a.id, actor_authority: ctx.authorities.operator)
      refute held?(ctx, :c, ctx.c)
      refute allowed?(ctx, :c)
      assert held?(ctx, :d, ctx.disguise)
    end
  end

  # With the id of B's own used-up parent, the index leads from B to C and from
  # C back to B. The next revocation above them never ended and took all memory
  # with it.
  describe "with the id of a used-up ancestor" do
    setup ctx do
      [a, b] = line!(ctx, a: [max_uses: 2], b: [])
      use_up!(ctx, :a, a)
      %{b: b, circle: hand_built(ctx, b, :b, :c, a.id)}
    end

    test "security regression: a revocation comes to an end", ctx do
      assert {:ok, :stored} = CapabilityStore.put_fixture(ctx.circle)

      assert :ok = Security.revoke(ctx.b.id, actor_authority: ctx.authorities.operator)
      refute held?(ctx, :b, ctx.b)
      refute held?(ctx, :c, ctx.circle)
    end
  end

  # Grants the root to the first holder and hands it down the line, each step a
  # delegation by its holder. Returns the capabilities from the root down.
  defp line!(ctx, [{holder, opts} | steps]) do
    {:ok, root} =
      Security.grant(
        [
          principal: ctx.identities[holder].agent_id,
          resource: ctx.uri,
          delegation_depth: 5,
          actor_authority: ctx.authorities.operator
        ] ++ opts
      )

    {delegated, _last} =
      Enum.map_reduce(steps, {holder, root}, fn {to, opts}, {from, parent} ->
        child = delegate!(ctx, parent, from, to, opts)
        {child, {to, child}}
      end)

    [root | delegated]
  end

  defp delegate!(ctx, parent, from, to, opts) do
    {:ok, child} =
      Security.delegate(
        parent.id,
        ctx.identities[to].agent_id,
        [actor_authority: ctx.authorities[from]] ++ opts
      )

    child
  end

  # A delegation with an id of the holder's choice.
  defp hand_built(ctx, parent, from, to, id) do
    {:ok, child} =
      Capability.new(
        id: id,
        resource_uri: parent.resource_uri,
        principal_id: ctx.identities[to].agent_id,
        parent_capability_id: parent.id,
        max_uses: parent.max_uses,
        metadata: %{"granter_id" => parent.principal_id}
      )

    link = Signer.sign_delegation(parent, child, ctx.identities[from].private_key)
    %{child | delegation_chain: parent.delegation_chain ++ [link]}
  end

  defp use_up!(ctx, name, %Capability{max_uses: uses} = capability) do
    for _ <- 1..uses, do: assert(allowed?(ctx, name))
    refute held?(ctx, name, capability)
  end

  defp allowed?(ctx, name) do
    match?(
      {:ok, _},
      Security.authorize(ctx.identities[name].agent_id, ctx.uri, nil, verify_identity: false)
    )
  end

  defp held?(ctx, name, capability) do
    {:ok, held} = Security.list_capabilities(ctx.identities[name].agent_id)
    Enum.any?(held, &(&1.id == capability.id))
  end

  # Subscribes the store to one type of signal and returns the reference it
  # accepts deliveries with.
  defp connect_peer!(type) do
    delivery_ref = make_ref()
    previous = Application.fetch_env(:arbor_capabilities, :signal_transport)
    Application.put_env(:arbor_capabilities, :signal_transport, PeerTransport)
    Application.put_env(:arbor_capabilities, PeerTransport, delivery_ref)

    update_signal_sync(fn nil ->
      {:ok, sync} = SignalSync.establish(:capability_store, [type], true)
      sync
    end)

    on_exit(fn ->
      update_signal_sync(fn sync ->
        SignalSync.release(sync)
        nil
      end)

      Application.delete_env(:arbor_capabilities, PeerTransport)

      case previous do
        {:ok, transport} -> Application.put_env(:arbor_capabilities, :signal_transport, transport)
        :error -> Application.delete_env(:arbor_capabilities, :signal_transport)
      end
    end)

    delivery_ref
  end

  defp update_signal_sync(fun),
    do: :sys.replace_state(CapabilityStore, &%{&1 | signal_sync: fun.(&1.signal_sync)})

  # A walk that does not end by itself takes down the store, not the machine.
  # The VM keeps freed heaps for a while, so it holds several times the limit.
  defp limit_store_heap! do
    {:total_heap_size, words} =
      Process.info(Process.whereis(CapabilityStore), :total_heap_size)

    # A collection needs room for the old and the new heap at once.
    limit = 4 * words + 2_000_000
    previous = store_heap_limit!(%{size: limit, kill: true, error_logger: false})

    on_exit(fn ->
      TestBootstrap.restore_supervised_tree!()
      store_heap_limit!(previous)
    end)
  end

  defp store_heap_limit!(limit) do
    test = self()

    :sys.replace_state(CapabilityStore, fn state ->
      send(test, {:previous_heap_limit, Process.flag(:max_heap_size, limit)})
      state
    end)

    assert_receive {:previous_heap_limit, previous}
    previous
  end

  defp open_authority!(identity) do
    {:ok, proof} =
      Security.build_signing_authority_acquisition_proof(identity.agent_id, identity.private_key,
        purpose: :revocation_reach_security_regression
      )

    {:ok, authority} = Security.open_ephemeral_signing_authority(proof, identity.private_key)
    authority
  end
end
