defmodule Arbor.Security.AuthorityMutationSecurityRegressionTest do
  use ExUnit.Case, async: false
  @moduletag spec: "SSEC-004,SSEC-013"

  @moduletag :fast

  alias Arbor.Contracts.Security.{Capability, Identity, InvocationReceipt, SignedRequest}
  alias Arbor.Security
  alias Arbor.Security.Identity.Registry
  alias Arbor.Security.InvocationReceiptBroker
  alias Arbor.Security.Issuers
  alias Arbor.Security.IssuerRegistry
  alias Arbor.Security.SystemAuthority
  alias Arbor.Security.TestCapabilityMutation

  @tag spec: "SSEC-004,SSEC-013"
  test "security regression: unauthenticated grant and acknowledged grant fail closed" do
    principal = "agent_" <> String.duplicate("a", 64)

    assert {:error, :capability_mutation_unauthorized} =
             Security.grant(
               principal: principal,
               resource: "arbor://fs/read/security-regression"
             )

    assert {:error, :capability_mutation_unauthorized} =
             Security.acknowledged_grant(
               capability_id: "cap_" <> String.duplicate("b", 32),
               granted_at: DateTime.utc_now() |> DateTime.truncate(:second),
               principal: principal,
               resource: "arbor://fs/read/security-regression"
             )
  end

  test "security regression: role assignment cannot mint admin authority without an actor" do
    principal = "agent_" <> String.duplicate("c", 64)

    assert {:error, :capability_mutation_unauthorized} =
             Security.assign_role(principal, :admin)
  end

  test "security regression: direct system authority signing and rotation are denied" do
    {:ok, cap} =
      Capability.new(
        principal_id: "agent_" <> String.duplicate("d", 64),
        resource_uri: "arbor://fs/read/security-regression"
      )

    assert {:error, :capability_signing_unauthorized} =
             SystemAuthority.sign_capability(cap)

    assert {:error, :authority_rotation_unauthorized} = SystemAuthority.rotate()
  end

  test "security regression: forged supervised caller PIDs cannot invoke root signing oracles" do
    {:ok, cap} =
      Capability.new(
        principal_id: "agent_" <> String.duplicate("1", 64),
        resource_uri: "arbor://fs/read/raw-root-signing"
      )

    {:ok, receipt} =
      InvocationReceipt.new(
        capability_id: cap.id,
        principal_id: cap.principal_id,
        resource_uri: cap.resource_uri,
        action: :read,
        result: :granted
      )

    root = Process.whereis(SystemAuthority)
    capability_store = Process.whereis(Arbor.Security.CapabilityStore)
    receipt_broker = Process.whereis(InvocationReceiptBroker)

    assert is_pid(root)
    assert is_pid(capability_store)
    assert is_pid(receipt_broker)

    assert {:error, :system_authority_unauthorized} =
             forged_call(root, capability_store, {:sign_capability_from_store, cap})

    assert {:error, :system_authority_unauthorized} =
             forged_call(root, receipt_broker, {:sign_receipt_from_broker, receipt})
  end

  test "security regression: forged root PID cannot register an attacker identity" do
    {:ok, attacker} = Identity.generate(name: "forged-root-identity-registration")
    {:ok, proof} = Registry.registration_proof(attacker)
    registry = Process.whereis(Registry)
    root = Process.whereis(SystemAuthority)

    assert is_pid(registry)
    assert is_pid(root)

    on_exit(fn ->
      _ = Security.deregister_identity_fixture(attacker.agent_id)
    end)

    assert {:error, :identity_registration_unauthorized} =
             forged_call(
               registry,
               root,
               {:register_system_authority, Identity.public_only(attacker), proof, make_ref()}
             )

    assert {:error, :not_found} = Registry.lookup(attacker.agent_id)
  end

  test "security regression: an attacker process cannot mint invocation receipts or endorsements" do
    {:ok, target} = Identity.generate(name: "forged-endorsement-target")
    :ok = Registry.register_fixture(target)

    {:ok, receipt} =
      InvocationReceipt.new(
        capability_id: "cap_" <> String.duplicate("e", 32),
        principal_id: target.agent_id,
        resource_uri: "arbor://fs/read/forged-receipt",
        action: :read,
        result: :granted
      )

    task =
      Task.async(fn ->
        {
          SystemAuthority.sign_receipt(receipt),
          SystemAuthority.endorse_agent(target),
          Security.endorse_agent(target)
        }
      end)

    assert {
             {:error, :receipt_signing_unauthorized},
             {:error, :identity_endorsement_unauthorized},
             {:error, :identity_endorsement_unauthorized}
           } = Task.await(task)
  end

  test "security regression: direct invocation broker calls cannot mint granted evidence" do
    previous = Application.get_env(:arbor_capabilities, :invocation_receipts_enabled, :__absent__)
    Application.put_env(:arbor_capabilities, :invocation_receipts_enabled, true)

    {:ok, identity} = Identity.generate(name: "invocation-receipt-deputy-regression")
    :ok = Registry.register_fixture(identity)
    resource = "arbor://fs/read/invocation-receipt-deputy-regression"

    assert {:ok, capability} =
             Security.grant_fixture(principal: identity.agent_id, resource: resource)

    on_exit(fn ->
      _ = Security.revoke_fixture(capability.id)
      _ = Security.deregister_identity_fixture(identity.agent_id)

      if previous == :__absent__ do
        Application.delete_env(:arbor_capabilities, :invocation_receipts_enabled)
      else
        Application.put_env(:arbor_capabilities, :invocation_receipts_enabled, previous)
      end
    end)

    assert {:error, :receipt_issuance_unauthorized} =
             InvocationReceiptBroker.issue(capability, identity.agent_id, resource, :read)

    assert {:error, :receipt_issuance_unauthorized} =
             GenServer.call(
               InvocationReceiptBroker,
               {:issue, capability, identity.agent_id, resource, :read}
             )

    test_pid = self()

    assert {:ok, :authorized} =
             Security.authorize(identity.agent_id, resource, :read,
               verify_identity: false,
               receipt_callback: fn receipt -> send(test_pid, {:invocation_receipt, receipt}) end
             )

    assert_receive {:invocation_receipt, %InvocationReceipt{} = receipt}, 1_000
    assert receipt.result == :granted
    assert :ok = InvocationReceipt.verify(receipt, SystemAuthority.public_key())
  end

  test "security regression: registered-name takeover cannot impersonate the receipt broker" do
    {:ok, target} = Identity.generate(name: "receipt-broker-name-takeover")

    {:ok, receipt} =
      InvocationReceipt.new(
        capability_id: "cap_" <> String.duplicate("f", 32),
        principal_id: target.agent_id,
        resource_uri: "arbor://fs/read/name-takeover",
        action: :read,
        result: :granted
      )

    real_broker = Process.whereis(InvocationReceiptBroker)
    assert is_pid(real_broker)
    assert Process.unregister(InvocationReceiptBroker)

    try do
      attacker =
        Task.async(fn ->
          true = Process.register(self(), InvocationReceiptBroker)
          SystemAuthority.sign_receipt_from_broker(receipt)
        end)

      assert {:error, :receipt_signing_unauthorized} = Task.await(attacker)
    after
      if squatter = Process.whereis(InvocationReceiptBroker) do
        Process.unregister(InvocationReceiptBroker)
        if squatter != self() and Process.alive?(squatter), do: Process.exit(squatter, :kill)
      end

      if Process.alive?(real_broker), do: Process.register(real_broker, InvocationReceiptBroker)
    end
  end

  test "security regression: registered-name takeover cannot impersonate SystemAuthority" do
    {:ok, actor} = Identity.generate(name: "system-authority-name-takeover")
    {:ok, target} = Identity.generate(name: "system-authority-name-takeover-target")
    :ok = Registry.register_fixture(actor)
    :ok = Registry.register_fixture(target)
    {:ok, authority} = open_authority(actor)

    real_authority = Process.whereis(SystemAuthority)
    assert is_pid(real_authority)
    assert Process.unregister(SystemAuthority)

    test_pid = self()

    squatter =
      spawn(fn ->
        true = Process.register(self(), SystemAuthority)
        send(test_pid, :system_authority_squatter_ready)
        fake_system_authority_loop()
      end)

    assert_receive :system_authority_squatter_ready

    try do
      assert {:error, :capability_mutation_unauthorized} =
               Security.grant(
                 principal: target.agent_id,
                 resource: "arbor://fs/read/name-takeover",
                 actor_authority: authority
               )
    after
      if Process.whereis(SystemAuthority) == squatter do
        Process.unregister(SystemAuthority)
      end

      if Process.alive?(squatter), do: Process.exit(squatter, :kill)
      if Process.alive?(real_authority), do: Process.register(real_authority, SystemAuthority)
      Security.close_signing_authority(authority)
    end
  end

  test "security regression: target key possession alone cannot enroll an identity" do
    {:ok, identity} = Identity.generate(name: "unauthorized-registration")

    assert {:error, :identity_registration_unauthorized} =
             Security.register_identity(identity)

    assert {:error, :not_found} = Security.lookup_public_key(identity.agent_id)
  end

  test "security regression: identity status mutations require an authenticated actor" do
    {:ok, active} = Identity.generate(name: "status-active-target")
    {:ok, suspended} = Identity.generate(name: "status-suspended-target")
    :ok = Registry.register_fixture(active)
    :ok = Registry.register_fixture(suspended)
    :ok = Registry.suspend_fixture(suspended.agent_id, "fixture")

    assert {:error, :identity_status_mutation_unauthorized} =
             Security.deregister_identity(active.agent_id)

    assert {:error, :identity_status_mutation_unauthorized} =
             Security.suspend_identity(active.agent_id, reason: "attacker")

    assert {:error, :identity_status_mutation_unauthorized} =
             Security.resume_identity(suspended.agent_id)

    assert {:error, :identity_status_mutation_unauthorized} =
             Security.revoke_identity(active.agent_id, reason: "attacker")

    assert {:ok, :active} = Security.identity_status(active.agent_id)
    assert {:ok, :suspended} = Security.identity_status(suspended.agent_id)
  end

  test "authorized identity status receipts are target-bound and revoke capabilities" do
    {:ok, actor} = Identity.generate(name: "status-authority-actor")
    {:ok, lifecycle_target} = Identity.generate(name: "status-lifecycle-target")
    {:ok, revoke_target} = Identity.generate(name: "status-revoke-target")
    {:ok, deregister_target} = Identity.generate(name: "status-deregister-target")

    for identity <- [actor, lifecycle_target, revoke_target, deregister_target] do
      :ok = Registry.register_fixture(identity)
    end

    resources = [
      "arbor://security/identity/suspend/#{lifecycle_target.agent_id}",
      "arbor://security/identity/resume/#{lifecycle_target.agent_id}",
      "arbor://security/identity/revoke/#{revoke_target.agent_id}",
      "arbor://security/revoke/#{revoke_target.agent_id}",
      "arbor://security/identity/deregister/#{deregister_target.agent_id}"
    ]

    Enum.each(resources, fn resource ->
      assert {:ok, _capability} =
               Security.grant_fixture(principal: actor.agent_id, resource: resource)
    end)

    assert {:ok, held} =
             Security.grant_fixture(
               principal: revoke_target.agent_id,
               resource: "arbor://fs/read/status-regression"
             )

    {:ok, authority} = open_authority(actor)
    on_exit(fn -> Security.close_signing_authority(authority) end)

    assert :ok =
             Security.suspend_identity(lifecycle_target.agent_id,
               reason: "security regression",
               actor_authority: authority
             )

    assert {:ok, :suspended} = Security.identity_status(lifecycle_target.agent_id)

    assert :ok =
             Security.resume_identity(lifecycle_target.agent_id,
               actor_authority: authority
             )

    assert {:ok, :active} = Security.identity_status(lifecycle_target.agent_id)

    assert :ok =
             Security.revoke_identity(revoke_target.agent_id,
               reason: "security regression",
               actor_authority: authority
             )

    assert {:ok, :revoked} = Security.identity_status(revoke_target.agent_id)
    assert {:ok, capabilities} = Security.list_capabilities(revoke_target.agent_id)
    refute Enum.any?(capabilities, &(&1.id == held.id))

    assert :ok =
             Security.deregister_identity(deregister_target.agent_id,
               actor_authority: authority
             )

    assert {:error, :not_found} = Security.lookup_public_key(deregister_target.agent_id)
  end

  test "authorized actor can enroll, grant, assign a role, and revoke with signed attribution" do
    {:ok, actor} = Identity.generate(name: "authorized-security-actor")
    {:ok, target} = Identity.generate(name: "authorized-registration-target")
    :ok = Registry.register_fixture(actor)

    {:ok, _} =
      Security.grant_fixture(
        principal: actor.agent_id,
        resource: "arbor://security/identity/register"
      )

    {:ok, _} =
      Security.grant_fixture(
        principal: actor.agent_id,
        resource: "arbor://security/grant/#{target.agent_id}"
      )

    {:ok, _} =
      Security.grant_fixture(
        principal: actor.agent_id,
        resource: "arbor://security/revoke/#{target.agent_id}"
      )

    {:ok, _} =
      Security.grant_fixture(
        principal: actor.agent_id,
        resource: "arbor://security/identity/endorse/#{target.agent_id}"
      )

    {:ok, authority} = open_authority(actor)

    assert :ok = Security.register_identity(target, authority)
    assert {:ok, endorsement} = Security.endorse_agent(target, authority)
    assert endorsement.agent_id == target.agent_id

    assert {:ok, granted} =
             Security.grant(
               principal: target.agent_id,
               resource: "arbor://fs/read/authorized-security-regression",
               actor_authority: authority
             )

    assert granted.metadata["granter_id"] == actor.agent_id

    assert {:ok, role_caps} =
             Security.assign_role(target.agent_id, :viewer, actor_authority: authority)

    assert role_caps != []
    assert Enum.all?(role_caps, &(&1.metadata["granter_id"] == actor.agent_id))
    assert :ok = Security.revoke(granted.id, actor_authority: authority)
  end

  test "security regression: an owned authority without mutation capability cannot grant or revoke" do
    {:ok, actor} = Identity.generate(name: "unprivileged-security-actor")
    {:ok, target} = Identity.generate(name: "unprivileged-security-target")
    :ok = Registry.register_fixture(actor)
    :ok = Registry.register_fixture(target)
    {:ok, authority} = open_authority(actor)

    assert {:error, :capability_mutation_unauthorized} =
             Security.grant(
               principal: target.agent_id,
               resource: "arbor://fs/read/unauthorized-security-regression",
               actor_authority: authority
             )

    {:ok, existing} =
      Security.grant_fixture(
        principal: target.agent_id,
        resource: "arbor://fs/read/revocation-security-regression"
      )

    assert {:error, :capability_revocation_unauthorized} =
             Security.revoke(existing.id, actor_authority: authority)
  end

  describe "revoking what you granted" do
    # 2026-11-22. The Trust grant owner may revoke a capability it granted
    # (covered end to end, with the real supervised owner, in
    # packages/arbor_trust authorization_policy_integration_test.exs). A first
    # version let any granter do so; that left a demoted operator able to
    # revoke everything it had ever granted. These tests pin the narrowing: an
    # ordinary granter gets nothing from the rule.
    setup do
      {:ok, granter} = Identity.generate(name: "granter-revocation-granter")
      {:ok, target} = Identity.generate(name: "granter-revocation-target")
      {:ok, stranger} = Identity.generate(name: "granter-revocation-stranger")
      :ok = Registry.register_fixture(granter)
      :ok = Registry.register_fixture(target)
      :ok = Registry.register_fixture(stranger)

      # The granter may grant to the target. It holds no revoke right at all.
      {:ok, _} =
        Security.grant_fixture(
          principal: granter.agent_id,
          resource: "arbor://security/grant/#{target.agent_id}"
        )

      {:ok, granter_authority} = open_authority(granter)

      {:ok, granted} =
        Security.grant(
          principal: target.agent_id,
          resource: "arbor://fs/read/granter-revocation",
          session_id: "session-granter-revocation",
          actor_authority: granter_authority
        )

      on_exit(fn ->
        Arbor.Security.TestCapabilityMutation.revoke_all(target.agent_id)
        Arbor.Security.TestCapabilityMutation.revoke_all(granter.agent_id)
      end)

      %{
        granter: granter,
        target: target,
        stranger: stranger,
        granter_authority: granter_authority,
        granted: granted
      }
    end

    test "security regression: an ordinary granter cannot revoke its own grant without a revoke right",
         ctx do
      assert ctx.granted.metadata["granter_id"] == ctx.granter.agent_id

      assert {:error, :capability_revocation_unauthorized} =
               Security.revoke(ctx.granted.id, actor_authority: ctx.granter_authority)

      assert {:ok, _still_there} = TestCapabilityMutation.get_capability(ctx.granted.id)
    end

    test "security regression: registering under the owner's name does not make a process the owner",
         ctx do
      {:ok, roles} = Arbor.Security.Config.signing_key_owner_roles()

      case Map.get(roles, :trust_grant_owner) do
        %{registered_name: name} ->
          if Process.whereis(name) == nil do
            # Holds the configured name but sits outside the supervised path
            # the role names, so the kernel must not accept it.
            Process.register(self(), name)
            on_exit(fn -> :ok end)

            assert {:error, :capability_revocation_unauthorized} =
                     Security.revoke(ctx.granted.id, actor_authority: ctx.granter_authority)

            Process.unregister(name)
          end

        nil ->
          :ok
      end

      assert {:ok, _still_there} = TestCapabilityMutation.get_capability(ctx.granted.id)
    end

    test "security regression: nobody else gains the right, the holder included", ctx do
      {:ok, stranger_authority} = open_authority(ctx.stranger)
      {:ok, target_authority} = open_authority(ctx.target)

      for authority <- [stranger_authority, target_authority] do
        assert {:error, :capability_revocation_unauthorized} =
                 Security.revoke(ctx.granted.id, actor_authority: authority)
      end

      assert {:ok, _still_there} = TestCapabilityMutation.get_capability(ctx.granted.id)
    end

    test "security regression: bulk, cascade and scope revocation stay refused", ctx do
      authority = ctx.granter_authority

      assert {:error, :capability_revocation_unauthorized} =
               Security.revoke_all(ctx.target.agent_id, actor_authority: authority)

      assert {:error, :capability_revocation_unauthorized} =
               Security.revoke_by_session("session-granter-revocation",
                 actor_authority: authority
               )

      assert {:error, :capability_revocation_unauthorized} =
               Security.revoke_by_task("task-granter-revocation", actor_authority: authority)

      assert {:error, :capability_revocation_unauthorized} =
               Security.cascade_revoke(ctx.granted.id, actor_authority: authority)

      assert {:ok, _still_there} = TestCapabilityMutation.get_capability(ctx.granted.id)
    end
  end

  describe "self-delegation" do
    # A holder could delegate a capability to itself. The copy replaced the
    # original in the store and named the holder as its granter, which put it
    # out of the original granter's reach.
    test "security regression: a capability cannot be delegated to its own principal" do
      {:ok, holder} = Identity.generate(name: "self-delegation-holder")
      {:ok, other} = Identity.generate(name: "self-delegation-other")
      :ok = Registry.register_fixture(holder)
      :ok = Registry.register_fixture(other)

      {:ok, held} =
        Security.grant_fixture(
          principal: holder.agent_id,
          resource: "arbor://fs/read/self-delegation",
          delegation_depth: 3
        )

      on_exit(fn ->
        Arbor.Security.TestCapabilityMutation.revoke_all(holder.agent_id)
        Arbor.Security.TestCapabilityMutation.revoke_all(other.agent_id)
      end)

      {:ok, authority} = open_authority(holder)

      assert {:error, :capability_mutation_unauthorized} =
               Security.delegate(held.id, holder.agent_id, actor_authority: authority)

      assert {:ok, ^held} = TestCapabilityMutation.get_capability(held.id)

      # Delegating to someone else is unaffected.
      assert {:ok, delegated} =
               Security.delegate(held.id, other.agent_id, actor_authority: authority)

      assert delegated.principal_id == other.agent_id
      assert delegated.parent_capability_id == held.id
    end
  end

  describe "a delegated capability and its revoked parent" do
    # Until 2026-11-22 only cascade_revoke/2 removed delegated copies. A plain
    # revoke, revoke_all or scope revocation of the parent left the copy in the
    # store, still valid for whoever held it.
    setup do
      {:ok, holder} = Identity.generate(name: "delegation-parent-holder")
      {:ok, worker} = Identity.generate(name: "delegation-parent-worker")
      {:ok, operator} = Identity.generate(name: "delegation-parent-operator")
      :ok = Registry.register_fixture(holder)
      :ok = Registry.register_fixture(worker)
      :ok = Registry.register_fixture(operator)

      {:ok, _} =
        Security.grant_fixture(
          principal: operator.agent_id,
          resource: "arbor://security/revoke/**"
        )

      on_exit(fn ->
        Arbor.Security.TestCapabilityMutation.revoke_all(holder.agent_id)
        Arbor.Security.TestCapabilityMutation.revoke_all(worker.agent_id)
        Arbor.Security.TestCapabilityMutation.revoke_all(operator.agent_id)
      end)

      {:ok, holder_authority} = open_authority(holder)
      {:ok, operator_authority} = open_authority(operator)

      delegate = fn resource, scope ->
        {:ok, parent} =
          Security.grant_fixture(
            [principal: holder.agent_id, resource: resource, delegation_depth: 3] ++ scope
          )

        {:ok, child} =
          Security.delegate(
            parent.id,
            worker.agent_id,
            [actor_authority: holder_authority] ++ scope
          )

        {parent, child}
      end

      %{
        holder: holder,
        worker: worker,
        operator_authority: operator_authority,
        delegate: delegate
      }
    end

    test "security regression: revoking the parent revokes the delegated copy", ctx do
      {parent, child} = ctx.delegate.("arbor://fs/read/delegation-revoke", [])

      assert :ok = Security.revoke(parent.id, actor_authority: ctx.operator_authority)
      assert {:error, :not_found} = TestCapabilityMutation.get_capability(parent.id)
      assert {:error, :not_found} = TestCapabilityMutation.get_capability(child.id)
    end

    test "security regression: revoking everything a principal holds revokes what it delegated",
         ctx do
      {parent, child} = ctx.delegate.("arbor://fs/read/delegation-revoke-all", [])

      assert {:ok, 2} =
               Security.revoke_all(ctx.holder.agent_id, actor_authority: ctx.operator_authority)

      assert {:error, :not_found} = TestCapabilityMutation.get_capability(parent.id)
      assert {:error, :not_found} = TestCapabilityMutation.get_capability(child.id)
    end

    test "security regression: revoking a session or task scope revokes delegated copies outside it",
         ctx do
      {parent, child} =
        ctx.delegate.("arbor://fs/read/delegation-revoke-scope", session_id: "session-delegation")

      # The copy carries the same session; give the other scope a parent whose
      # copy sits outside the scope being revoked.
      {task_parent, task_child} = ctx.delegate.("arbor://fs/read/delegation-revoke-task", [])

      # The copy inherits the session, so the scope names both parent and
      # copy. Each is removed, and counted, exactly once.
      assert child.session_id == "session-delegation"

      assert {:ok, 2} =
               Security.revoke_by_session("session-delegation",
                 actor_authority: ctx.operator_authority
               )

      assert {:error, :not_found} = TestCapabilityMutation.get_capability(parent.id)
      assert {:error, :not_found} = TestCapabilityMutation.get_capability(child.id)
      assert {:ok, ^task_parent} = TestCapabilityMutation.get_capability(task_parent.id)
      assert {:ok, ^task_child} = TestCapabilityMutation.get_capability(task_child.id)
    end

    test "security regression: a two-hop delegation chain goes with its root, for revoke and cascade",
         ctx do
      {:ok, third} = Identity.generate(name: "delegation-parent-third")
      :ok = Registry.register_fixture(third)
      on_exit(fn -> Arbor.Security.TestCapabilityMutation.revoke_all(third.agent_id) end)

      for {resource, revoke} <- [
            {"arbor://fs/read/delegation-two-hop-revoke", &Security.revoke/2},
            {"arbor://fs/read/delegation-two-hop-cascade", &Security.cascade_revoke/2}
          ] do
        {parent, child} = ctx.delegate.(resource, [])
        {:ok, worker_authority} = open_authority(ctx.worker)

        {:ok, grandchild} =
          Security.delegate(child.id, third.agent_id, actor_authority: worker_authority)

        assert grandchild.parent_capability_id == child.id

        assert revoke.(parent.id, actor_authority: ctx.operator_authority) in [:ok, {:ok, 3}]

        for cap <- [parent, child, grandchild] do
          assert {:error, :not_found} = TestCapabilityMutation.get_capability(cap.id)
        end
      end
    end

    test "replacing a capability is not a revocation: its delegated copy stays", ctx do
      resource = "arbor://fs/read/delegation-replace"
      {parent, child} = ctx.delegate.(resource, [])

      # A second grant of the same resource to the same principal replaces the
      # first in the store.
      {:ok, replacement} =
        Security.grant_fixture(
          principal: ctx.holder.agent_id,
          resource: resource,
          delegation_depth: 3
        )

      assert replacement.id != parent.id
      assert {:error, :not_found} = TestCapabilityMutation.get_capability(parent.id)
      assert {:ok, ^child} = TestCapabilityMutation.get_capability(child.id)
    end

    test "an unrelated capability of the same holder keeps its delegated copy", ctx do
      {parent, _child} = ctx.delegate.("arbor://fs/read/delegation-keep-a", [])
      {other_parent, other_child} = ctx.delegate.("arbor://fs/read/delegation-keep-b", [])

      assert :ok = Security.revoke(parent.id, actor_authority: ctx.operator_authority)
      assert {:ok, ^other_parent} = TestCapabilityMutation.get_capability(other_parent.id)
      assert {:ok, ^other_child} = TestCapabilityMutation.get_capability(other_child.id)
    end
  end

  test "security regression: an exact signed mutation request is bound and one-use" do
    {:ok, actor} = Identity.generate(name: "signed-mutation-security-actor")
    {:ok, target} = Identity.generate(name: "signed-mutation-security-target")
    :ok = Registry.register_fixture(actor)
    :ok = Registry.register_fixture(target)

    on_exit(fn ->
      Security.deregister_identity_fixture(actor.agent_id)
      Security.deregister_identity_fixture(target.agent_id)
    end)

    assert {:ok, _mutation_capability} =
             Security.grant_fixture(
               principal: actor.agent_id,
               resource: "arbor://security/grant/#{target.agent_id}"
             )

    assert {:ok, unsigned} =
             Capability.new(
               principal_id: target.agent_id,
               resource_uri: "arbor://fs/read/signed-mutation-regression",
               metadata: %{"granter_id" => actor.agent_id}
             )

    assert {:ok, payload} =
             SystemAuthority.capability_mutation_request_payload(:grant, unsigned)

    assert {:ok, actor_proof} = SignedRequest.sign(payload, actor.agent_id, actor.private_key)

    assert {:ok, capability} =
             Security.submit_signed_capability_grant(unsigned, actor_proof)

    assert capability.metadata["granter_id"] == actor.agent_id
    assert {:ok, capabilities} = Security.list_capabilities(target.agent_id)
    assert stored = Enum.find(capabilities, &(&1.id == capability.id))
    assert stored.metadata["granter_id"] == actor.agent_id

    assert {:ok, tampered} =
             Capability.new(
               principal_id: target.agent_id,
               resource_uri: "arbor://fs/write/signed-mutation-regression",
               metadata: %{"granter_id" => actor.agent_id}
             )

    assert {:ok, binding_proof} = SignedRequest.sign(payload, actor.agent_id, actor.private_key)

    assert {:error, :capability_mutation_unauthorized} =
             Security.submit_signed_capability_grant(tampered, binding_proof)

    assert {:error, :capability_mutation_unauthorized} =
             Security.submit_signed_capability_grant(unsigned, actor_proof)
  end

  test "security regression: an exact signed issuer request is bound and one-use" do
    {:ok, actor} = Identity.generate(name: "signed-issuer-mutation-actor")
    {:ok, issuer} = Identity.generate(name: "signed-issuer-mutation-target")
    :ok = Registry.register_fixture(actor)
    :ok = Registry.register_fixture(issuer)

    on_exit(fn ->
      IssuerRegistry.revoke_fixture(issuer.agent_id, "security regression cleanup")
      Security.deregister_identity_fixture(actor.agent_id)
      Security.deregister_identity_fixture(issuer.agent_id)
    end)

    assert {:ok, _mutation_capability} =
             Security.grant_fixture(
               principal: actor.agent_id,
               resource: "arbor://security/issuer/register"
             )

    assert {:ok, envelope} =
             Capability.new(
               principal_id: issuer.agent_id,
               resource_uri: "arbor://fs/read/signed-issuer-regression/**"
             )

    mutation_opts = [reason: "security regression"]

    assert {:ok, digest} =
             Issuers.mutation_payload_digest(
               :register,
               issuer.agent_id,
               [envelope],
               mutation_opts
             )

    assert {:ok, payload} = SystemAuthority.issuer_mutation_request_payload(:register, digest)
    assert {:ok, actor_proof} = SignedRequest.sign(payload, actor.agent_id, actor.private_key)

    assert :ok =
             Issuers.register(
               issuer.agent_id,
               [envelope],
               mutation_opts ++ [actor_proof: actor_proof]
             )

    assert {:ok, %{public_key: public_key}} = IssuerRegistry.lookup(issuer.agent_id)
    assert public_key == issuer.public_key

    assert {:error, :issuer_mutation_unauthorized} =
             Issuers.register(
               issuer.agent_id,
               [envelope],
               mutation_opts ++ [actor_proof: actor_proof]
             )

    assert {:ok, second_issuer} = Identity.generate(name: "signed-issuer-binding-target")
    :ok = Registry.register_fixture(second_issuer)

    on_exit(fn -> Security.deregister_identity_fixture(second_issuer.agent_id) end)

    assert {:ok, binding_proof} = SignedRequest.sign(payload, actor.agent_id, actor.private_key)

    assert {:error, :issuer_mutation_unauthorized} =
             Issuers.register(
               second_issuer.agent_id,
               [envelope],
               mutation_opts ++ [actor_proof: binding_proof]
             )

    assert {:error, :not_found} = IssuerRegistry.lookup(second_issuer.agent_id)
  end

  test "security regression: supervisor-name loss does not authorize nominated key paths" do
    {:ok, actor} = Identity.generate(name: "caller-opened-key-file")
    actor_id = actor.agent_id
    path = Path.join(scratch_dir!("arbor-offline-key"), "operator.key")
    {:ok, ^path} = Arbor.Security.OperatorKeyFile.write(path, actor)
    supervisor = Process.whereis(Arbor.Security.Supervisor)
    assert is_pid(supervisor)
    assert Process.unregister(Arbor.Security.Supervisor)

    try do
      assert {:error, :key_file_signing_authority_required} =
               Security.sign_key_file_request(path, "security-regression")

      assert {:error, :capability_mutation_unauthorized} =
               Security.prepare_key_file_capability_grant(path,
                 principal: actor.agent_id,
                 resource: "arbor://fs/read/offline-regression"
               )

      assert {:error, :issuer_mutation_unauthorized} =
               Issuers.prepare_key_file_mutation(
                 path,
                 :register,
                 String.duplicate("a", 64)
               )

      {:ok, io_device} = :file.open(String.to_charlist(path), [:read, :raw, :binary])

      try do
        assert {:ok, ^actor_id, %SignedRequest{}} =
                 Security.sign_key_file_request(io_device, "security-regression")

        assert {:ok, %Capability{}, %SignedRequest{}} =
                 Security.prepare_key_file_capability_grant(io_device,
                   principal: actor.agent_id,
                   resource: "arbor://fs/read/offline-regression"
                 )

        assert {:ok, ^actor_id, %SignedRequest{}} =
                 Issuers.prepare_key_file_mutation(
                   io_device,
                   :register,
                   String.duplicate("a", 64)
                 )
      after
        :file.close(io_device)
      end
    after
      if Process.whereis(Arbor.Security.Supervisor) == nil and Process.alive?(supervisor),
        do: Process.register(supervisor, Arbor.Security.Supervisor)

      File.rm(path)
    end
  end

  defp open_authority(identity) do
    with {:ok, proof} <-
           Security.build_signing_authority_acquisition_proof(
             identity.agent_id,
             identity.private_key,
             purpose: :authority_mutation_security_regression
           ) do
      Security.open_ephemeral_signing_authority(proof, identity.private_key)
    end
  end

  defp fake_system_authority_loop do
    receive do
      {:"$gen_call", {from, tag}, {:authorize_capability_mutation, _authority, _operation, cap}} ->
        send(from, {tag, {:ok, cap, %{token: "forged"}}})
        fake_system_authority_loop()

      {:"$gen_call", {from, tag}, {:sign_capability_from_store, cap}} ->
        send(from, {tag, {:ok, cap}})
        fake_system_authority_loop()

      {:"$gen_call", {from, tag}, _request} ->
        send(from, {tag, :ok})
        fake_system_authority_loop()

      _other ->
        fake_system_authority_loop()
    end
  end

  defp forged_call(server, asserted_pid, message) do
    reply = :erlang.alias()
    tag = [:alias | reply]
    send(server, {:"$gen_call", {asserted_pid, tag}, message})

    try do
      receive do
        {^tag, result} -> result
      after
        2_000 -> flunk("forged SystemAuthority call did not settle")
      end
    after
      :erlang.unalias(reply)
    end
  end

  defp scratch_dir!(prefix) do
    {:ok, system_tmp} = Arbor.Common.SafePath.resolve_real(System.tmp_dir!())
    token = Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)
    path = Path.join(system_tmp, "#{prefix}-#{token}")
    File.mkdir!(path)
    File.chmod!(path, 0o700)
    on_exit(fn -> File.rm_rf!(path) end)
    path
  end
end
