defmodule Arbor.Security.ConstraintSheddingSecurityRegressionTest do
  @moduledoc """
  Security regression tests: a capability that leaves out a constraint its
  parent, or its issuer's envelope, carries must not be admitted.

  `Capability.constraints_subset?/2` walked only the child's keys. A constraint
  the parent had and the child omitted was never examined, and an absent
  constraint means "no limit" to every enforcer. `Capability.delegate/3` hid
  the hole by merging the parent's constraints into the child first. These
  paths compare a child that somebody else built, and were open:

    * `SystemAuthority.authorize_capability_mutation/3` and
      `authorize_capability_mutation_proof/3` with `:delegate`: the authority
      admits a caller-supplied, correctly signed delegated child.
    * `SystemAuthority.verify_capability_signature/1` and
      `IssuerRegistry.verify_envelope/2`: a capability signed by an enrolled
      issuer is checked against the issuer's maximum envelope.

  The same rule also has to refuse two ways of gaining authority without
  omitting anything: adding `constraints.egress`, which grants egress standing
  instead of limiting, also under a key that only becomes `"egress"` in
  storage, and shadowing a string-keyed FileGuard limit with an atom-keyed twin.

  Inbox items: `kernel-capability-envelope-subset-ignores-omitted-parent-constraints`
  (2026-10-27) and `capability-delegation-empty-child-constraints-may-shed-parent-limit`
  (2026-12-15).
  """

  use ExUnit.Case, async: false
  @moduletag :fast

  alias Arbor.Contracts.Security.{Capability, Identity, SignedRequest}
  alias Arbor.Security
  alias Arbor.Security.Capability.Signer
  alias Arbor.Security.CapabilityStore
  alias Arbor.Security.CapabilityStore.Serializer
  alias Arbor.Security.FileGuard
  alias Arbor.Security.Identity.Registry
  alias Arbor.Security.IssuerRegistry
  alias Arbor.Security.Issuers
  alias Arbor.Security.SystemAuthority
  alias Arbor.Security.TestBootstrap
  alias Arbor.Security.TestCapabilityMutation

  describe "delegation admission by the system authority" do
    setup do
      {:ok, holder} = Identity.generate(name: "constraint-shedding-holder")
      {:ok, worker} = Identity.generate(name: "constraint-shedding-worker")
      :ok = Registry.register_fixture(holder)
      :ok = Registry.register_fixture(worker)

      on_exit(fn ->
        for principal <- [holder.agent_id, worker.agent_id] do
          TestCapabilityMutation.revoke_all(principal)
          Security.deregister_identity_fixture(principal)
        end
      end)

      {:ok, authority} = open_authority(holder)

      %{holder: holder, worker: worker, authority: authority}
    end

    for {label, constraints} <- [
          {"rate_limit", %{rate_limit: 1}},
          {"requires_approval", %{requires_approval: true}},
          {"allowed_paths", %{allowed_paths: ["arbor://fs/read/constraint-shedding/public"]}},
          {"time_window", %{time_window: %{start_hour: 0, end_hour: 24}}},
          {"FileGuard exclude", %{exclude: ["*.secret"]}}
        ] do
      @tag parent_constraints: constraints
      test "security regression: a signed delegated child that omits its parent's #{label} is refused",
           ctx do
        {:ok, parent} = grant_parent(ctx.holder, ctx.parent_constraints)

        # Correct parent link, depth, granter and a delegation record really
        # signed by the holder. Only the constraints are left out.
        shed = hand_built_child(parent, ctx.holder, ctx.worker, %{})

        assert {:error, :capability_mutation_unauthorized} =
                 SystemAuthority.authorize_capability_mutation(ctx.authority, :delegate, shed)

        # The signed-request entry reaches the same admission check.
        assert {:ok, payload} =
                 SystemAuthority.capability_mutation_request_payload(:delegate, shed)

        assert {:ok, proof} =
                 SignedRequest.sign(payload, ctx.holder.agent_id, ctx.holder.private_key)

        assert {:error, :capability_mutation_unauthorized} =
                 SystemAuthority.authorize_capability_mutation_proof(proof, :delegate, shed)

        assert {:ok, []} = Security.list_capabilities(ctx.worker.agent_id)

        # Control: the same hand-built child is admitted once it carries the
        # parent's constraints, so the refusal is about the omission alone.
        kept = hand_built_child(parent, ctx.holder, ctx.worker, parent.constraints)

        assert {:ok, ^kept, receipt} =
                 SystemAuthority.authorize_capability_mutation(ctx.authority, :delegate, kept)

        assert {:ok, delegated} = CapabilityStore.put_authorized(kept, :delegate, receipt)
        assert delegated.constraints == parent.constraints
        assert delegated.parent_capability_id == parent.id
      end
    end

    test "security regression: a signed delegated child that keeps one parent constraint and omits another is refused",
         ctx do
      {:ok, parent} = grant_parent(ctx.holder, %{rate_limit: 1, requires_approval: true})

      for constraints <- [%{rate_limit: 1}, %{requires_approval: true}] do
        partial = hand_built_child(parent, ctx.holder, ctx.worker, constraints)

        assert {:error, :capability_mutation_unauthorized} =
                 SystemAuthority.authorize_capability_mutation(ctx.authority, :delegate, partial)
      end

      assert {:ok, []} = Security.list_capabilities(ctx.worker.agent_id)
    end

    test "Security.delegate/3 still hands the delegatee every parent constraint", ctx do
      {:ok, parent} =
        grant_parent(ctx.holder, %{rate_limit: 3, requires_approval: false, max_depth: 2})

      assert {:ok, delegated} =
               Security.delegate(parent.id, ctx.worker.agent_id, actor_authority: ctx.authority)

      assert delegated.constraints == parent.constraints

      assert {:ok, tighter} =
               Security.delegate(parent.id, ctx.worker.agent_id,
                 actor_authority: ctx.authority,
                 constraints: %{rate_limit: 1, requires_approval: true}
               )

      assert tighter.constraints == %{rate_limit: 1, requires_approval: true, max_depth: 2}
    end

    test "Security.delegate/3 still delegates a capability restored with string-keyed constraints",
         ctx do
      parent = restored_parent(ctx.holder, %{taint_policy: :strict, max_depth: 2})
      assert parent.constraints == %{"taint_policy" => :strict, "max_depth" => 2}

      # Capability.delegate/3 builds the child with new/1, which moves
      # taint_policy back to its atom key. The authority has to accept the atom
      # key as carrying the parent's string-keyed limit, or every delegation of
      # a restored capability with such a constraint would be refused.
      assert {:ok, delegated} =
               Security.delegate(parent.id, ctx.worker.agent_id, actor_authority: ctx.authority)

      assert delegated.constraints == %{"max_depth" => 2, taint_policy: :strict}
    end

    test "security regression: a restored capability's string-keyed limits cannot be shed or loosened",
         ctx do
      parent = restored_parent(ctx.holder, %{taint_policy: :strict, max_depth: 2})

      for constraints <- [
            %{},
            %{taint_policy: :strict},
            %{"max_depth" => 2},
            %{taint_policy: :permissive, max_depth: 2},
            %{taint_policy: :strict, max_depth: 3}
          ] do
        forged = hand_built_child(parent, ctx.holder, ctx.worker, constraints)

        assert {:error, :capability_mutation_unauthorized} =
                 SystemAuthority.authorize_capability_mutation(ctx.authority, :delegate, forged)
      end

      assert {:ok, []} = Security.list_capabilities(ctx.worker.agent_id)

      # Control: both limits carried under their atom keys are admitted.
      kept =
        hand_built_child(parent, ctx.holder, ctx.worker, %{taint_policy: :strict, max_depth: 2})

      assert {:ok, ^kept, _receipt} =
               SystemAuthority.authorize_capability_mutation(ctx.authority, :delegate, kept)
    end

    test "security regression: delegation cannot give the delegatee egress standing its parent lacks",
         ctx do
      previous = Application.get_env(:arbor_capabilities, :egress_gate_enforcing)
      Application.put_env(:arbor_capabilities, :egress_gate_enforcing, true)
      on_exit(fn -> restore_env(:egress_gate_enforcing, previous) end)

      {:ok, parent} = grant_parent(ctx.holder, %{})
      grant = %{egress: %{max_tier: :external_provider}}

      assert {:error, :widens_envelope} =
               Security.delegate(parent.id, ctx.worker.agent_id,
                 actor_authority: ctx.authority,
                 constraints: grant
               )

      forged = hand_built_child(parent, ctx.holder, ctx.worker, grant)

      assert {:error, :capability_mutation_unauthorized} =
               SystemAuthority.authorize_capability_mutation(ctx.authority, :delegate, forged)

      # The delegatee still has to ask before sending anything to a provider.
      assert {:requires_approval, :egress} =
               Security.authorize_egress(ctx.worker.agent_id, :external_provider,
                 egress_taint: :trusted
               )

      # An ordinary delegation of the same parent does not change that.
      assert {:ok, _delegated} =
               Security.delegate(parent.id, ctx.worker.agent_id, actor_authority: ctx.authority)

      assert {:requires_approval, :egress} =
               Security.authorize_egress(ctx.worker.agent_id, :external_provider,
                 egress_taint: :trusted
               )
    end

    test "security regression: delegation cannot hide an egress grant behind a key a restart rewrites",
         ctx do
      previous = Application.get_env(:arbor_capabilities, :egress_gate_enforcing)
      Application.put_env(:arbor_capabilities, :egress_gate_enforcing, true)
      on_exit(fn -> restore_env(:egress_gate_enforcing, previous) end)

      {:ok, parent} = grant_parent(ctx.holder, %{})
      hidden = %{~c"egress" => %{max_tier: :external_provider}}

      delegated =
        Security.delegate(parent.id, ctx.worker.agent_id,
          actor_authority: ctx.authority,
          constraints: hidden
        )

      # The gate reads no charlist key, but the store writes every constraint
      # key back as a string, so the delegatee gained the grant right here.
      restart_capability_store!()

      assert {:requires_approval, :egress} =
               Security.authorize_egress(ctx.worker.agent_id, :external_provider,
                 egress_taint: :trusted
               )

      assert {:error, :widens_envelope} = delegated

      forged = hand_built_child(parent, ctx.holder, ctx.worker, hidden)

      assert {:error, :capability_mutation_unauthorized} =
               SystemAuthority.authorize_capability_mutation(ctx.authority, :delegate, forged)
    end

    test "security regression: delegation cannot strip a FileGuard exclude with a second key spelling",
         ctx do
      root = "/constraint-shedding-workspace-#{System.unique_integer([:positive])}"
      secret = Path.join(root, "prod.secret")

      # String keys are what `exclude` has once the capability store's
      # serializer has restored a capability, or when a grant came from JSON.
      {:ok, parent} =
        Security.grant_fixture(
          principal: ctx.holder.agent_id,
          resource: FileGuard.resource_uri(:read, root),
          delegation_depth: 3,
          constraints: %{"exclude" => ["*.secret"]}
        )

      assert {:error, :excluded_pattern} = FileGuard.authorize(ctx.holder.agent_id, secret, :read)

      # FileGuard reads the atom key first, and `[]` is truthy.
      assert {:error, :widens_envelope} =
               Security.delegate(parent.id, ctx.worker.agent_id,
                 actor_authority: ctx.authority,
                 constraints: %{exclude: []}
               )

      shadowed =
        hand_built_child(parent, ctx.holder, ctx.worker, %{
          "exclude" => ["*.secret"],
          exclude: []
        })

      assert {:error, :capability_mutation_unauthorized} =
               SystemAuthority.authorize_capability_mutation(ctx.authority, :delegate, shadowed)

      assert {:error, :no_capability} = FileGuard.authorize(ctx.worker.agent_id, secret, :read)

      # The honest copy keeps the exclusion.
      assert {:ok, _delegated} =
               Security.delegate(parent.id, ctx.worker.agent_id, actor_authority: ctx.authority)

      assert {:error, :excluded_pattern} = FileGuard.authorize(ctx.worker.agent_id, secret, :read)

      assert {:ok, _path} =
               FileGuard.authorize(ctx.worker.agent_id, Path.join(root, "notes.md"), :read)
    end
  end

  describe "capabilities signed by an enrolled issuer" do
    setup do
      {:ok, issuer} = Identity.generate(name: "constraint-shedding-issuer")
      {:ok, runner} = Identity.generate(name: "constraint-shedding-runner")
      :ok = Registry.register_fixture(Identity.public_only(issuer))
      :ok = Registry.register_fixture(runner)

      tag = System.unique_integer([:positive])

      {:ok, limited} =
        Capability.new(
          resource_uri: "arbor://fs/read/constraint-shedding-issuer-#{tag}/**",
          principal_id: issuer.agent_id,
          constraints: %{rate_limit: 5}
        )

      {:ok, gated} =
        Capability.new(
          resource_uri: "arbor://fs/write/constraint-shedding-issuer-#{tag}/**",
          principal_id: issuer.agent_id,
          constraints: %{requires_approval: true}
        )

      :ok = IssuerRegistry.register_fixture(issuer.agent_id, [limited, gated])

      on_exit(fn ->
        IssuerRegistry.revoke_fixture(issuer.agent_id, "test cleanup")
        TestCapabilityMutation.revoke_all(runner.agent_id)
        Security.deregister_identity_fixture(runner.agent_id)
      end)

      issue = fn uri, constraints ->
        {:ok, cap} =
          Capability.new(
            resource_uri: uri,
            principal_id: runner.agent_id,
            issuer_id: issuer.agent_id,
            constraints: constraints
          )

        Signer.sign(cap, issuer.private_key)
      end

      %{
        issuer: issuer,
        runner: runner,
        issue: issue,
        read_uri: "arbor://fs/read/constraint-shedding-issuer-#{tag}/report.txt",
        kept_uri: "arbor://fs/read/constraint-shedding-issuer-#{tag}/kept.txt",
        write_uri: "arbor://fs/write/constraint-shedding-issuer-#{tag}/report.txt",
        outside_uri: "arbor://fs/read/constraint-shedding-elsewhere-#{tag}/report.txt"
      }
    end

    test "security regression: an issuer-signed capability that omits an envelope constraint is refused",
         ctx do
      for shed <- [ctx.issue.(ctx.read_uri, %{}), ctx.issue.(ctx.write_uri, %{})] do
        assert {:error, :invalid_capability_signature} =
                 SystemAuthority.verify_capability_signature(shed)

        assert {:ok, []} = SystemAuthority.verify_capability_signatures([shed])

        assert {:error, :exceeds_envelope} =
                 IssuerRegistry.verify_envelope(ctx.issuer.agent_id, shed)

        assert {:error, :exceeds_envelope} = Issuers.verify_envelope(ctx.issuer.agent_id, shed)
      end

      # It is the refusal a capability outside the envelope's URI already gets.
      outside = ctx.issue.(ctx.outside_uri, %{rate_limit: 5})

      assert {:error, :invalid_capability_signature} =
               SystemAuthority.verify_capability_signature(outside)

      assert {:error, :exceeds_envelope} =
               IssuerRegistry.verify_envelope(ctx.issuer.agent_id, outside)

      # Control: the same issuer and URIs verify once the limits are carried.
      for kept <- [
            ctx.issue.(ctx.read_uri, %{rate_limit: 5}),
            ctx.issue.(ctx.read_uri, %{rate_limit: 1, max_depth: 2}),
            ctx.issue.(ctx.write_uri, %{requires_approval: true})
          ] do
        assert :ok = SystemAuthority.verify_capability_signature(kept)
        assert :ok = IssuerRegistry.verify_envelope(ctx.issuer.agent_id, kept)
      end
    end

    test "security regression: an issuer-signed capability that omits an envelope constraint does not authorize",
         ctx do
      shed = ctx.issue.(ctx.read_uri, %{})
      assert {:ok, :stored} = CapabilityStore.put_fixture(shed)

      assert {:error, :unauthorized} =
               Security.authorize(ctx.runner.agent_id, ctx.read_uri, :read,
                 identity_verified: true
               )

      # Control: a sibling capability that carries the envelope's rate_limit
      # authorizes through the same call.
      kept = ctx.issue.(ctx.kept_uri, %{rate_limit: 5})
      assert {:ok, :stored} = CapabilityStore.put_fixture(kept)

      assert {:ok, :authorized} =
               Security.authorize(ctx.runner.agent_id, ctx.kept_uri, :read,
                 identity_verified: true
               )
    end

    test "security regression: an issuer-signed capability cannot add an egress grant its envelope lacks",
         ctx do
      widened =
        ctx.issue.(ctx.read_uri, %{rate_limit: 5, egress: %{max_tier: :external_provider}})

      assert {:error, :invalid_capability_signature} =
               SystemAuthority.verify_capability_signature(widened)

      assert {:error, :exceeds_envelope} =
               IssuerRegistry.verify_envelope(ctx.issuer.agent_id, widened)
    end
  end

  # A delegated child assembled by hand, the way a caller that skips
  # Capability.delegate/3 would do it.
  defp hand_built_child(parent, holder, worker, constraints) do
    {:ok, child} =
      Capability.new(
        resource_uri: parent.resource_uri,
        principal_id: worker.agent_id,
        parent_capability_id: parent.id,
        delegation_depth: parent.delegation_depth - 1,
        constraints: constraints,
        metadata: %{"granter_id" => holder.agent_id}
      )

    link = Signer.sign_delegation(parent, child, holder.private_key)
    %{child | delegation_chain: parent.delegation_chain ++ [link]}
  end

  defp grant_parent(holder, constraints) do
    Security.grant_fixture(
      principal: holder.agent_id,
      resource: "arbor://fs/read/constraint-shedding-#{System.unique_integer([:positive])}",
      delegation_depth: 3,
      constraints: constraints
    )
  end

  # A stored capability as it is after a restart: read back through the
  # store's serializer, which leaves the constraint keys it does not know
  # (`taint_policy`, `max_depth`, `exclude`, ...) as strings.
  defp restored_parent(holder, constraints) do
    {:ok, granted} =
      Capability.new(
        resource_uri:
          "arbor://fs/read/constraint-shedding-restored-#{System.unique_integer([:positive])}",
        principal_id: holder.agent_id,
        delegation_depth: 3,
        constraints: constraints
      )

    {:ok, restored} = granted |> Serializer.serialize() |> Serializer.deserialize()
    {:ok, parent} = SystemAuthority.sign_capability_for_test(restored)
    {:ok, :stored} = CapabilityStore.put_fixture(parent)
    parent
  end

  # Restarts the store process alone, as after a crash: the authority store
  # below it keeps the serialized records.
  defp restart_capability_store! do
    on_exit(&TestBootstrap.restore_supervised_tree!/0)
    supervisor = Process.whereis(Arbor.Security.Supervisor)

    :ok = Supervisor.terminate_child(supervisor, CapabilityStore)
    {:ok, _pid} = Supervisor.restart_child(supervisor, CapabilityStore)
    :ok = CapabilityStore.complete_startup(supervisor)
  end

  defp open_authority(identity) do
    with {:ok, proof} <-
           Security.build_signing_authority_acquisition_proof(
             identity.agent_id,
             identity.private_key,
             purpose: :constraint_shedding_security_regression
           ) do
      Security.open_ephemeral_signing_authority(proof, identity.private_key)
    end
  end

  defp restore_env(key, nil), do: Application.delete_env(:arbor_capabilities, key)
  defp restore_env(key, value), do: Application.put_env(:arbor_capabilities, key, value)
end
