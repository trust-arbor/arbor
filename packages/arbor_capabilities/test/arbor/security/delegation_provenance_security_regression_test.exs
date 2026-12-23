defmodule Arbor.Security.DelegationProvenanceSecurityRegressionTest do
  @moduledoc """
  Security regression tests: a delegator cannot mint the pre-approval marker.

  `metadata.provenance` says that a grant went through an approval, and
  `Arbor.Trust.ApprovalGuard` lets a parameter-bounded capability that carries
  it past its holder's `:gated` trust ceiling. `Security.delegate/3` took the
  child's metadata from the delegator, no check looked at it, and the system
  authority signed it. The holder of any delegable capability could therefore
  hand out a copy that skips the ask, although its own capability does not.

  The marker may only come from an authorized grant. The ceiling itself is
  tested in arbor_trust, in the test file of the same name.

  Inbox item: `kernel-capability-delegate-attenuation-advisory-and-caller-metadata-provenance`
  (2026-10-27), section 3.
  """

  use ExUnit.Case, async: false
  @moduletag :fast

  alias Arbor.Contracts.Security.{Capability, Identity, SignedRequest}
  alias Arbor.Security
  alias Arbor.Security.Capability.Signer
  alias Arbor.Security.CapabilityStore
  alias Arbor.Security.Identity.Registry
  alias Arbor.Security.SystemAuthority
  alias Arbor.Security.TestCapabilityMutation

  # The guard reads the first two. The signed payload and the capability store
  # write every key as a string, so the others name the same marker there.
  @marker_keys [:provenance, "provenance", ~c"provenance", ["prov", "enance"]]

  setup do
    [holder, worker, operator] =
      for name <- ["holder", "worker", "operator"] do
        {:ok, identity} = Identity.generate(name: "delegation-provenance-#{name}")
        :ok = Registry.register_fixture(identity)
        identity
      end

    {:ok, _} =
      Security.grant_fixture(principal: operator.agent_id, resource: "arbor://security/grant/**")

    on_exit(fn ->
      for %{agent_id: principal} <- [holder, worker, operator] do
        TestCapabilityMutation.revoke_all(principal)
        Security.deregister_identity_fixture(principal)
      end
    end)

    {:ok, authority} = open_authority(holder)
    {:ok, operator_authority} = open_authority(operator)

    %{
      holder: holder,
      worker: worker,
      authority: authority,
      operator_authority: operator_authority
    }
  end

  test "security regression: Security.delegate/3 drops a provenance marker from the delegator",
       ctx do
    for key <- @marker_keys do
      {:ok, parent} = grant(ctx, ctx.holder, %{})

      assert {:ok, child} =
               Security.delegate(parent.id, ctx.worker.agent_id,
                 actor_authority: ctx.authority,
                 metadata: %{key => %{source: :forged}, :note => "kept"}
               )

      assert {:ok, stored} = TestCapabilityMutation.get_capability(child.id)
      assert stored.metadata == %{:note => "kept", "granter_id" => ctx.holder.agent_id}
    end
  end

  test "security regression: the authority refuses a signed delegated child with a provenance marker",
       ctx do
    {:ok, parent} = grant(ctx, ctx.holder, %{})

    for key <- @marker_keys, value <- [%{"source" => "forged"}, false, nil] do
      # Correct parent link, depth, granter and a delegation record really
      # signed by the holder. Only the marker is wrong.
      forged = hand_built_child(parent, ctx.holder, ctx.worker, %{key => value})

      assert {:error, :capability_mutation_unauthorized} =
               SystemAuthority.authorize_capability_mutation(ctx.authority, :delegate, forged)

      # The signed-request entry reaches the same admission check.
      assert {:ok, payload} =
               SystemAuthority.capability_mutation_request_payload(:delegate, forged)

      assert {:ok, proof} =
               SignedRequest.sign(payload, ctx.holder.agent_id, ctx.holder.private_key)

      assert {:error, :capability_mutation_unauthorized} =
               SystemAuthority.authorize_capability_mutation_proof(proof, :delegate, forged)
    end

    assert {:ok, []} = Security.list_capabilities(ctx.worker.agent_id)

    # Control: any other metadata is admitted, so the refusal is about the
    # marker alone.
    plain = hand_built_child(parent, ctx.holder, ctx.worker, %{"note" => "provenance"})

    assert {:ok, ^plain, receipt} =
             SystemAuthority.authorize_capability_mutation(ctx.authority, :delegate, plain)

    assert {:ok, _stored} = CapabilityStore.put_authorized(plain, :delegate, receipt)
  end

  test "security regression: Capability.delegate/3 itself drops the marker", ctx do
    {:ok, parent} = grant(ctx, ctx.holder, %{})

    for key <- @marker_keys do
      assert {:ok, child} =
               Capability.delegate(parent, ctx.worker.agent_id,
                 metadata: %{key => "forged", :note => "kept"}
               )

      assert child.metadata == %{note: "kept"}
    end
  end

  test "an authorized grant keeps its provenance, and a delegated copy still does not inherit it",
       ctx do
    provenance = %{source: :caps_file}
    {:ok, granted} = grant(ctx, ctx.holder, %{provenance: provenance})
    assert granted.metadata.provenance == provenance

    assert {:ok, child} =
             Security.delegate(granted.id, ctx.worker.agent_id, actor_authority: ctx.authority)

    assert child.metadata == %{"granter_id" => ctx.holder.agent_id}
    assert {:ok, ^granted} = TestCapabilityMutation.get_capability(granted.id)
  end

  # A real grant by an operator who may grant, not a fixture write.
  defp grant(ctx, recipient, metadata) do
    Security.grant(
      principal: recipient.agent_id,
      resource:
        "arbor://code/write/delegation-provenance/#{System.unique_integer([:positive])}.ex",
      delegation_depth: 2,
      metadata: metadata,
      actor_authority: ctx.operator_authority
    )
  end

  # A delegated child assembled by hand, the way a caller that skips
  # Capability.delegate/3 would do it.
  defp hand_built_child(parent, holder, worker, metadata) do
    {:ok, child} =
      Capability.new(
        resource_uri: parent.resource_uri,
        principal_id: worker.agent_id,
        parent_capability_id: parent.id,
        delegation_depth: parent.delegation_depth - 1,
        metadata: Map.put(metadata, "granter_id", holder.agent_id)
      )

    link = Signer.sign_delegation(parent, child, holder.private_key)
    %{child | delegation_chain: parent.delegation_chain ++ [link]}
  end

  defp open_authority(identity) do
    with {:ok, proof} <-
           Security.build_signing_authority_acquisition_proof(
             identity.agent_id,
             identity.private_key,
             purpose: :delegation_provenance_security_regression
           ) do
      Security.open_ephemeral_signing_authority(proof, identity.private_key)
    end
  end
end
