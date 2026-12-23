defmodule Arbor.Security.CapabilityStorePersistenceRegressionTest do
  use ExUnit.Case, async: false

  @security_supervisor Arbor.Security.Supervisor
  @capability_store :arbor_security_capabilities

  alias Arbor.Contracts.Persistence.Record
  alias Arbor.Contracts.Security.Capability
  alias Arbor.Contracts.Security.Identity
  alias Arbor.Security.AuthorityStore
  alias Arbor.Security
  alias Arbor.Security.Capability.Signer
  alias Arbor.Security.CapabilityStore
  alias Arbor.Security.CapabilityStore.Serializer
  alias Arbor.Security.CapabilityStorePersistenceRegressionTest.CasUnsupportedJSONFile
  alias Arbor.Security.CapabilityStorePersistenceRegressionTest.DeleteFailingJSONFile
  alias Arbor.Security.CapabilityStorePersistenceRegressionTest.ReobserveStallingJSONFile
  alias Arbor.Security.Config
  alias Arbor.Security.Identity.Registry
  alias Arbor.Security.Store.JSONFile
  alias Arbor.Security.SystemAuthority
  alias Arbor.Security.TestBootstrap
  alias Arbor.Security.TestCapabilityMutation
  alias Arbor.Common.SafePath

  @tag :fast
  test "security regression: replacement removes the superseded JSON record" do
    principal_id = "agent_capability_store_persistence_regression"
    resource_uri = "arbor://fs/read/capability-store-persistence-regression"

    backend_dir = unique_tmp_dir("capability-store-regression")

    configure_isolated_json_store(backend_dir)

    assert {:ok, original} =
             Security.grant_fixture(principal: principal_id, resource: resource_uri)

    assert {:ok, 1} = CapabilityStore.increment_usage_fixture(original.id)

    assert {:ok, :authorized} =
             Security.authorize(principal_id, resource_uri, nil, verify_identity: false)

    assert {:ok, %Record{}} =
             AuthorityStore.authoritative_get(original.id, name: @capability_store)

    assert {:ok, replacement} =
             Security.grant_fixture(principal: principal_id, resource: resource_uri)

    assert original.id != replacement.id

    state = :sys.get_state(CapabilityStore)
    assert replacement.id in Map.get(state.by_issuer, replacement.issuer_id, [])
    refute original.id in Map.get(state.by_issuer, original.issuer_id, [])
    refute Map.has_key?(state.by_usage, original.id)

    assert {:ok, listed} = Security.list_capabilities(principal_id)
    assert [%{id: replacement_id}] = listed
    assert replacement_id == replacement.id

    assert {:ok, :authorized} =
             Security.authorize(principal_id, resource_uri, nil, verify_identity: false)

    assert {:error, :not_found} =
             AuthorityStore.authoritative_get(original.id, name: @capability_store)

    assert {:ok, %Record{}} =
             AuthorityStore.authoritative_get(replacement.id, name: @capability_store)

    restart_capability_store()

    assert {:ok, [%{id: ^replacement_id}]} = Security.list_capabilities(principal_id)

    assert {:ok, :authorized} =
             Security.authorize(principal_id, resource_uri, nil, verify_identity: false)

    assert {:error, :not_found} =
             AuthorityStore.authoritative_get(original.id, name: @capability_store)

    assert {:ok, %Record{}} =
             AuthorityStore.authoritative_get(replacement.id, name: @capability_store)
  end

  @tag :fast
  @tag :slow
  test "security regression: an applied grant whose re-read fails is outcome-unknown, not refused" do
    principal_id = "agent_capability_store_reobserve_exit_regression"
    resource_uri = "arbor://fs/read/capability-store-reobserve-exit-regression"
    backend_dir = unique_tmp_dir("capability-store-reobserve-exit")
    on_exit(&ReobserveStallingJSONFile.clear/0)

    configure_isolated_json_store(backend_dir, ReobserveStallingJSONFile)

    {:ok, cap} = Capability.new(resource_uri: resource_uri, principal_id: principal_id)
    ReobserveStallingJSONFile.arm(cap.id)

    # The store's own 5 s call to the authority owner times out on the
    # post-CAS re-read; this caller waits longer so it sees the reported result.
    result =
      Arbor.Custody.authenticated_call(
        Process.whereis(CapabilityStore),
        {:audited_mutation, Arbor.Security.InvocationProvenance.current_id(),
         {:put_fixture, cap}},
        15_000
      )

    # The record is durably stored, so the grant must never be reported refused.
    assert {:ok, %Record{}} = AuthorityStore.authoritative_get(cap.id, name: @capability_store)
    assert result == {:error, :outcome_unknown}
  end

  test "security regression: failed replacement compensates durable state" do
    principal_id = "agent_capability_store_compensation_regression"
    resource_uri = "arbor://fs/read/capability-store-compensation-regression"
    backend_dir = unique_tmp_dir("capability-store-compensation")
    on_exit(&DeleteFailingJSONFile.clear/0)

    configure_isolated_json_store(backend_dir, DeleteFailingJSONFile)

    assert {:ok, original} =
             Security.grant_fixture(principal: principal_id, resource: resource_uri)

    original_id = original.id

    DeleteFailingJSONFile.fail_deletes(1)

    assert {:error, {:capability_replacement_failed, :conflict}} =
             Security.grant_fixture(principal: principal_id, resource: resource_uri)

    assert {:ok, [%{id: ^original_id}]} = Security.list_capabilities(principal_id)

    assert {:ok, [^original_id]} =
             AuthorityStore.authoritative_list(name: @capability_store)
  end

  @tag :fast
  test "security regression: same-id replacement compensation retains restored record" do
    principal_id = "agent_capability_store_same_id_regression"
    resource_uri = "arbor://fs/read/capability-store-same-id-regression"
    backend_dir = unique_tmp_dir("capability-store-same-id")
    on_exit(&DeleteFailingJSONFile.clear/0)

    configure_isolated_json_store(backend_dir, DeleteFailingJSONFile)

    assert {:ok, original} =
             Security.grant_fixture(principal: principal_id, resource: resource_uri)

    original_id = original.id
    DeleteFailingJSONFile.fail_puts(1)

    # An unchanged record is now correctly idempotent; change the signed body
    # so this fixture still reaches the exact replacement CAS.
    changed = %{original | metadata: %{replacement_fixture: true}}
    {:ok, changed} = SystemAuthority.sign_capability_for_test(changed)

    assert {:error, {:capability_replacement_failed, :conflict}} =
             CapabilityStore.put_fixture(changed)

    assert {:ok, [%{id: ^original_id}]} = Security.list_capabilities(principal_id)

    assert {:ok, %Record{}} =
             AuthorityStore.authoritative_get(original_id, name: @capability_store)
  end

  @tag :fast
  test "security regression: unknown replacement compensation never reports success" do
    principal_id = "agent_capability_store_unknown_outcome_regression"
    resource_uri = "arbor://fs/read/capability-store-unknown-outcome-regression"
    backend_dir = unique_tmp_dir("capability-store-unknown")
    on_exit(&DeleteFailingJSONFile.clear/0)

    configure_isolated_json_store(backend_dir, DeleteFailingJSONFile)

    assert {:ok, original} =
             Security.grant_fixture(principal: principal_id, resource: resource_uri)

    original_id = original.id

    DeleteFailingJSONFile.fail_deletes(2)

    result = Security.grant_fixture(principal: principal_id, resource: resource_uri)
    assert {:error, {:capability_replacement_outcome_unknown, details}} = result
    assert details.original == :conflict

    assert {:ok, persisted_ids} = AuthorityStore.authoritative_list(name: @capability_store)
    assert original_id in persisted_ids
    assert length(persisted_ids) == 2
  end

  @tag :fast
  test "security regression: delegated capability remains authorized after persistence restart" do
    backend_dir = unique_tmp_dir("capability-store-delegation")

    configure_isolated_json_store(backend_dir)

    {:ok, parent} = Identity.generate(name: "restart-delegator")
    {:ok, worker} = Identity.generate(name: "restart-delegatee")
    :ok = Registry.register_fixture(parent)
    :ok = Registry.register_fixture(worker)

    resource = "arbor://fs/read/delegation-restart-regression"

    assert {:ok, parent_cap} =
             Security.grant_fixture(
               principal: parent.agent_id,
               resource: resource,
               delegation_depth: 3
             )

    assert {:ok, delegated} =
             TestCapabilityMutation.delegate(parent_cap.id, worker.agent_id,
               delegator_private_key: parent.private_key
             )

    assert is_binary(hd(delegated.delegation_chain).delegator_signature)

    assert {:ok, :authorized} =
             Security.authorize(worker.agent_id, resource, nil, verify_identity: false)

    restart_capability_store()

    assert {:ok, :authorized} =
             Security.authorize(worker.agent_id, resource, nil, verify_identity: false)
  end

  @tag :fast
  test "security regression: limited-use capability cannot regain uses after restart" do
    principal_id = "agent_capability_store_limited_restart"
    resource_uri = "arbor://fs/read/capability-store-limited-restart"
    backend_dir = unique_tmp_dir("capability-store-limited")

    configure_isolated_json_store(backend_dir)

    assert {:ok, _cap} =
             Security.grant_fixture(principal: principal_id, resource: resource_uri, max_uses: 3)

    assert {:ok, :authorized} =
             Security.authorize(principal_id, resource_uri, nil, verify_identity: false)

    restart_capability_store()

    assert {:error, :unauthorized} =
             Security.authorize(principal_id, resource_uri, nil, verify_identity: false)

    assert %{restore_rejected: 1, restore_active: 0} = CapabilityStore.stats()
  end

  # This test seeds 10,001 records before its two separately bounded startups.
  @tag slow: true, timeout: 900_000
  test "security regression: authorize survives full AuthorityStore+CapabilityStore restart above 10_000 durable records" do
    backend_dir = unique_tmp_dir("capability-store-hydrate-10k")
    on_exit(&restore_security_children/0)

    target_principal = "agent_capability_store_hydrate_target"
    target_resource = "arbor://fs/read/capability-store-hydrate-target"
    target_id = "cap_hydrate_target"

    {:ok, target_cap} =
      Capability.new(
        id: target_id,
        principal_id: target_principal,
        resource_uri: target_resource,
        granted_at: DateTime.utc_now(),
        delegation_depth: 0
      )

    # Seed durable backend only — do not leave residual ETS from a live store.
    seed_count = 10_001
    seed_durable_capabilities!(backend_dir, target_cap, seed_count)

    # Replace the canonical children under the same supervisor so startup
    # authority, authenticated mutations, and security-sync provenance remain
    # identical to production while the backend root stays test-isolated.
    remove_security_child!(CapabilityStore)
    remove_security_child!(@capability_store)

    start_capability_authority_store!(backend_dir)
    start_capability_store!()

    assert {:ok, :authorized} =
             Security.authorize(target_principal, target_resource, nil, verify_identity: false)

    assert {:ok,
            %{
              status: :ready,
              loaded_count: loaded,
              configured_limit: limit
            }} = AuthorityStore.hydration_status(name: @capability_store)

    assert loaded == seed_count
    assert limit >= seed_count

    # Full recreate of both test-owned processes so parent cannot pass via residual ETS.
    remove_security_child!(CapabilityStore)
    remove_security_child!(@capability_store)

    start_capability_authority_store!(backend_dir)

    assert {:ok, %{status: :ready, loaded_count: loaded_after}} =
             AuthorityStore.hydration_status(name: @capability_store)

    assert loaded_after == seed_count

    start_capability_store!()

    assert {:ok, :authorized} =
             Security.authorize(target_principal, target_resource, nil, verify_identity: false)
  end

  @tag :fast
  test "security regression: acknowledged mutation fails closed on a CAS-unsupported backend" do
    # Use an explicit CRUD-only double (no compare_and_swap/compare_and_delete)
    # so acknowledged CAS admission fails closed (:outcome_unknown) and never
    # reports success or mutates live/durable state. (Authoritative failure mode
    # for unsupported backends per the C3A correction. JSONFile itself now
    # implements CAS in P2; this regression pins the unsupported-backend path.)
    principal = "agent_ack_unsupported_backend"
    resource = "arbor://fs/read/ack-unsupported-backend"

    backend_dir = unique_tmp_dir("ack-unsupported")

    configure_isolated_json_store(backend_dir, CasUnsupportedJSONFile)

    if function_exported?(Security, :acknowledged_grant, 1) and
         function_exported?(Security, :acknowledged_revoke, 1) do
      det_id = "cap_" <> (:erlang.md5("ack-unsupported") |> Base.encode16(case: :lower))

      opts = [
        capability_id: det_id,
        granted_at: ~U[2026-01-01 00:00:00Z],
        principal: principal,
        resource: resource
      ]

      assert {:error, :outcome_unknown} = Security.acknowledged_grant_fixture(opts)
      assert {:error, :not_found} = CapabilityStore.get(det_id)

      # No durable mutation either: the CAS-unsupported backend never admitted.
      assert {:error, :not_found} =
               AuthorityStore.authoritative_get(det_id, name: @capability_store)

      # Both public creation lanes require exact mutation support. Seed a
      # historical signed record through the real JSON backend, then reload it
      # under the deliberately unsupported adapter to exercise the revoke gate.
      assert {:error, _} = Security.grant_fixture(principal: principal, resource: resource)
      {:ok, seeded} = Capability.new(principal_id: principal, resource_uri: resource)
      {:ok, seeded} = SystemAuthority.sign_capability_for_test(seeded)
      seed_durable_capabilities!(backend_dir, seeded, 1)
      restart_capability_store()
      assert {:error, :outcome_unknown} = TestCapabilityMutation.acknowledged_revoke(seeded.id)

      assert {:ok, :authorized} =
               Security.authorize(principal, resource, nil, verify_identity: false)

      # The seeded cap remains durable (the failed acknowledged revoke mutated
      # nothing on the CAS-unsupported backend).
      assert {:ok, %Record{}} =
               AuthorityStore.authoritative_get(seeded.id, name: @capability_store)
    end
  end

  # P3 public admission proof on the default durable JSONFile backend.
  # Store-layer causal ABA evidence: JSONFileDurableCasTest (P2) and pre-P2
  # baseline 4582ec8de9acb2280109b76c6d797d8872240a2d. This test adds the
  # public facade + AuthorityStore + CapabilityStore dual-restart path.
  @tag :fast
  test "security regression: public acknowledged grant/revoke on JSONFile survives full two-process restart with generation fence (ABA)" do
    principal = "agent_ack_jsonfile_public"
    resource = "arbor://fs/read/ack-jsonfile-public"

    cap_id =
      "cap_" <> Base.encode16(:erlang.md5("ack-jsonfile-public-p3"), case: :lower)

    granted_at = ~U[2026-01-15 12:00:00Z]

    opts = [
      capability_id: cap_id,
      granted_at: granted_at,
      principal: principal,
      resource: resource
    ]

    backend_dir = unique_tmp_dir("ack-jsonfile-public")

    # Real default durable backend — not CASSandbox, ETS, or a CAS wrapper.
    configure_isolated_json_store(backend_dir)

    # Phase A — public grant + idempotency + authorize
    assert {:ok, :applied, id} = Security.acknowledged_grant_fixture(opts)
    assert id == cap_id
    assert {:ok, :idempotent, ^id} = Security.acknowledged_grant_fixture(opts)

    assert {:ok, :authorized} =
             Security.authorize(principal, resource, nil, verify_identity: false)

    assert {:ok, %Record{generation: g1, revision: r1} = pre_revoke} =
             AuthorityStore.authoritative_get(id, name: @capability_store)

    assert is_integer(g1) and g1 >= 1
    assert is_integer(r1) and r1 >= 1

    # Phase B — restart #1: both named processes over the same JSON directory
    full_restart_capability_stack!(backend_dir)

    assert {:ok, :authorized} =
             Security.authorize(principal, resource, nil, verify_identity: false)

    assert {:ok, :idempotent, ^id} = Security.acknowledged_grant_fixture(opts)

    assert {:ok, %Record{generation: ^g1, revision: ^r1}} =
             AuthorityStore.authoritative_get(id, name: @capability_store)

    # Phase C — public revoke + idempotency + no live auth
    assert {:ok, :applied, ^id} = TestCapabilityMutation.acknowledged_revoke(id)
    assert {:ok, :idempotent, ^id} = TestCapabilityMutation.acknowledged_revoke(id)

    assert {:error, :unauthorized} =
             Security.authorize(principal, resource, nil, verify_identity: false)

    assert {:error, :not_found} =
             AuthorityStore.authoritative_get(id, name: @capability_store)

    # Phase D — restart #2: revocation must not resurrect
    full_restart_capability_stack!(backend_dir)

    assert {:error, :unauthorized} =
             Security.authorize(principal, resource, nil, verify_identity: false)

    assert {:ok, []} = Security.list_capabilities(principal)

    assert {:error, :not_found} =
             AuthorityStore.authoritative_get(id, name: @capability_store)

    assert {:ok, :idempotent, ^id} = TestCapabilityMutation.acknowledged_revoke(id)

    # Phase E — same-id re-grant advances durable generation
    assert {:ok, :applied, ^id} = Security.acknowledged_grant_fixture(opts)

    assert {:ok, :authorized} =
             Security.authorize(principal, resource, nil, verify_identity: false)

    assert {:ok, %Record{generation: g2, revision: r2}} =
             AuthorityStore.authoritative_get(id, name: @capability_store)

    # Tombstone + reinsert must strictly advance the Record generation fence.
    assert g2 > g1

    # Phase F — stale pre-revoke fence rejected by real JSONFile CAS/CAD
    json_opts = [base_dir: backend_dir, name: "capabilities"]

    stale_data =
      case pre_revoke.data do
        data when is_map(data) -> Map.put(data, "_stale", true)
        _ -> %{"_stale" => true}
      end

    assert {:error, :conflict} =
             JSONFile.compare_and_swap(
               id,
               {:value, pre_revoke},
               Record.update(pre_revoke, stale_data),
               json_opts
             )

    assert {:error, :conflict} =
             JSONFile.compare_and_delete(id, pre_revoke, json_opts)

    assert {:ok, %Record{generation: ^g2, revision: ^r2}} =
             JSONFile.get(id, json_opts)

    assert {:ok, :authorized} =
             Security.authorize(principal, resource, nil, verify_identity: false)

    assert {:ok, :idempotent, ^id} = Security.acknowledged_grant_fixture(opts)
  end

  # A capability that was replaced or used up is not there to lead a revocation
  # to what was delegated from it, and after a restart no index remembers it.
  describe "a line of delegations after a restart" do
    setup do
      configure_isolated_json_store(
        unique_tmp_dir("capability-store-line"),
        DeleteFailingJSONFile
      )

      on_exit(&DeleteFailingJSONFile.clear/0)

      identities =
        Map.new([:root, :middle, :leaf, :operator], fn name ->
          {:ok, identity} = Identity.generate(name: "restart-line-#{name}")
          :ok = Registry.register_fixture(identity)
          {name, identity}
        end)

      {:ok, _} =
        Security.grant_fixture(
          principal: identities.operator.agent_id,
          resource: "arbor://security/revoke/**"
        )

      %{identities: identities, uri: "arbor://fs/read/capability-store-line"}
    end

    @tag :fast
    test "security regression: the root takes what a replaced capability left behind", ctx do
      [root, _middle, leaf] = line!(ctx, [])
      replacement = delegate!(ctx, root, :root, :middle)
      restart_capability_store()
      assert allowed?(ctx, :leaf)

      assert :ok = Security.revoke(root.id, actor_authority: authority!(ctx, :operator))
      refute allowed?(ctx, :leaf)

      for %{id: id} <- [root, replacement, leaf] do
        assert {:error, :not_found} =
                 AuthorityStore.authoritative_get(id, name: @capability_store)
      end

      restart_capability_store()
      refute allowed?(ctx, :leaf)
    end

    @tag :fast
    test "security regression: a failed delete there keeps the root, and a retry finishes", ctx do
      [root, _middle, _leaf] = line!(ctx, [])
      delegate!(ctx, root, :root, :middle)
      operator = authority!(ctx, :operator)

      # The root now has two descendants, the replacement and the leaf. Either
      # one can be the one that is not deleted.
      DeleteFailingJSONFile.fail_deletes(1)

      assert {:error, {:partial_revocation, 1, 1}} =
               Security.revoke(root.id, actor_authority: operator)

      assert allowed?(ctx, :root)
      assert [_not_deleted] = Enum.filter([:middle, :leaf], &allowed?(ctx, &1))

      assert :ok = Security.revoke(root.id, actor_authority: operator)
      for name <- [:root, :middle, :leaf], do: refute(allowed?(ctx, name))
    end

    # Limited uses are counted in memory only, so such a capability does not
    # come back, and one delegated from it is limited as well.
    @tag :fast
    test "nothing comes back below a used-up capability", ctx do
      [root, middle, _leaf] = line!(ctx, max_uses: 2)
      for _ <- 1..2, do: assert(allowed?(ctx, :middle))
      assert {:error, :not_found} = CapabilityStore.get(middle.id)
      assert allowed?(ctx, :leaf)

      restart_capability_store()
      refute allowed?(ctx, :leaf)

      assert :ok = Security.revoke(root.id, actor_authority: authority!(ctx, :operator))
      assert {:ok, []} = Security.list_capabilities(ctx.identities.leaf.agent_id)
    end

    # A loaded delegation record has other keys than the one that was stored,
    # so the authority compares what the delegators signed.
    @tag :fast
    test "a capability can be delegated further, also from a copy read before the restart", ctx do
      {:ok, root} = grant_root(ctx)
      middle = delegate!(ctx, root, :root, :middle)
      restart_capability_store()
      assert {:ok, loaded} = CapabilityStore.get(middle.id)
      assert loaded.delegation_chain != middle.delegation_chain

      leaf = delegate!(ctx, middle, :middle, :leaf)
      assert length(leaf.delegation_chain) == 2
      assert allowed?(ctx, :leaf)

      {:ok, child} =
        Capability.delegate(middle, ctx.identities.leaf.agent_id,
          metadata: %{"granter_id" => middle.principal_id}
        )

      link = Signer.sign_delegation(middle, child, ctx.identities.middle.private_key)
      child = %{child | delegation_chain: middle.delegation_chain ++ [link]}

      assert {:ok, admitted, receipt} =
               SystemAuthority.authorize_capability_mutation(
                 authority!(ctx, :middle),
                 :delegate,
                 child
               )

      assert {:ok, _stored} = CapabilityStore.put_authorized(admitted, :delegate, receipt)
      assert allowed?(ctx, :leaf)
    end
  end

  # root -> middle -> leaf, each delegated by its holder.
  defp line!(ctx, middle_opts) do
    {:ok, root} = grant_root(ctx)
    middle = delegate!(ctx, root, :root, :middle, middle_opts)
    [root, middle, delegate!(ctx, middle, :middle, :leaf)]
  end

  defp grant_root(ctx) do
    Security.grant_fixture(
      principal: ctx.identities.root.agent_id,
      resource: ctx.uri,
      delegation_depth: 3
    )
  end

  defp delegate!(ctx, parent, from, to, opts \\ []) do
    {:ok, child} =
      Security.delegate(
        parent.id,
        ctx.identities[to].agent_id,
        [actor_authority: authority!(ctx, from)] ++ opts
      )

    child
  end

  defp allowed?(ctx, name) do
    match?(
      {:ok, _},
      Security.authorize(ctx.identities[name].agent_id, ctx.uri, nil, verify_identity: false)
    )
  end

  defp authority!(ctx, name) do
    identity = ctx.identities[name]

    {:ok, proof} =
      Security.build_signing_authority_acquisition_proof(identity.agent_id, identity.private_key,
        purpose: :capability_store_line_security_regression
      )

    {:ok, authority} = Security.open_ephemeral_signing_authority(proof, identity.private_key)
    authority
  end

  defp configure_isolated_json_store(tmp_dir, backend \\ JSONFile) do
    on_exit(&restore_security_children/0)

    remove_security_child!(CapabilityStore)
    remove_security_child!(@capability_store)
    start_capability_authority_store!(tmp_dir, backend)
    start_capability_store!()
  end

  defp restart_capability_store do
    remove_security_child!(CapabilityStore)
    start_capability_store!()
  end

  # Full recreate of both test-owned processes so residual ETS cannot pass a
  # durability assertion. Same isolated JSON directory is re-attached.
  defp full_restart_capability_stack!(backend_dir) do
    remove_security_child!(CapabilityStore)
    remove_security_child!(@capability_store)
    start_capability_authority_store!(backend_dir)

    assert {:ok, %{status: :ready}} =
             AuthorityStore.hydration_status(name: @capability_store)

    start_capability_store!()
  end

  defp start_capability_authority_store!(backend_dir, backend \\ JSONFile) do
    spec =
      Supervisor.child_spec(
        {AuthorityStore,
         name: @capability_store,
         backend: backend,
         backend_opts: [base_dir: absolute_test_root(backend_dir)],
         namespace: "capabilities",
         hydration_limit: Config.max_global_capabilities(),
         mutation_owners: [CapabilityStore],
         defer_hydration: true},
        id: @capability_store
      )

    {:ok, pid} = Supervisor.start_child(@security_supervisor, spec)
    {:ok, timeout} = Config.startup_timeout_ms(Config.max_global_capabilities())

    :ok =
      AuthorityStore.complete_startup(
        security_supervisor_pid!(),
        @capability_store,
        timeout
      )

    pid
  end

  defp start_capability_store! do
    {:ok, pid} = Supervisor.start_child(@security_supervisor, {CapabilityStore, []})
    :ok = CapabilityStore.complete_startup(security_supervisor_pid!())
    pid
  end

  defp absolute_test_root(dir) when is_binary(dir) do
    if Path.type(dir) == :absolute, do: dir, else: Path.expand(dir)
  end

  defp unique_tmp_dir(label) do
    {:ok, canonical_tmp} = SafePath.resolve_real(System.tmp_dir!())
    suffix = Base.url_encode64(:crypto.strong_rand_bytes(18), padding: false)
    dir = Path.join(canonical_tmp, "#{label}-#{suffix}")
    :ok = File.mkdir!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    dir
  end

  defp seed_durable_capabilities!(backend_dir, target_cap, total_count)
       when total_count >= 1 do
    assert :ok =
             JSONFile.put(
               target_cap.id,
               Record.new(target_cap.id, Serializer.serialize(target_cap)),
               name: "capabilities",
               base_dir: backend_dir
             )

    filler_count = total_count - 1

    for i <- 1..filler_count//1 do
      id = "cap_hydrate_filler_#{i}"
      principal = "agent_capability_store_hydrate_filler_#{i}"
      resource = "arbor://fs/read/capability-store-hydrate-filler-#{i}"

      {:ok, cap} =
        Capability.new(
          id: id,
          principal_id: principal,
          resource_uri: resource,
          granted_at: DateTime.utc_now(),
          delegation_depth: 0
        )

      assert :ok =
               JSONFile.put(
                 id,
                 Record.new(id, Serializer.serialize(cap)),
                 name: "capabilities",
                 base_dir: backend_dir
               )
    end
  end

  # Isolation tests occupy supervisor-owned names. Restore through TestBootstrap
  # so success requires supervisor pid equality, not name occupancy.
  defp restore_security_children do
    try do
      remove_security_child!(CapabilityStore)
      remove_security_child!(@capability_store)
    after
      TestBootstrap.restore_supervised_tree!()
    end
  end

  defp remove_security_child!(id) do
    supervisor = security_supervisor_pid!()

    case Supervisor.terminate_child(supervisor, id) do
      :ok ->
        :ok = Supervisor.delete_child(supervisor, id)

      {:error, :not_found} ->
        :ok
    end

    case Process.whereis(id) do
      pid when is_pid(pid) -> GenServer.stop(pid)
      nil -> :ok
    end
  end

  defp security_supervisor_pid! do
    case Process.whereis(@security_supervisor) do
      pid when is_pid(pid) -> pid
      nil -> raise "Security.Supervisor is unavailable"
    end
  end
end
