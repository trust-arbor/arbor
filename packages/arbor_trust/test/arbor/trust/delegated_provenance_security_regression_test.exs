defmodule Arbor.Trust.DelegatedProvenanceSecurityRegressionTest do
  @moduledoc """
  Security regression tests: a delegated capability cannot bring its own way
  past the trust ceiling.

  A parameter-bounded capability with `metadata.provenance` skips its holder's
  `:gated` ceiling, because an approval already covered it. A delegator could
  write that marker onto the copy it handed out, so an agent whose own use of a
  capability has to ask could give another agent one that does not.

  `Arbor.Security.delegate/3` and the authority's admission check are tested in
  arbor_capabilities, in the test file of the same name. These tests run the
  real policy, the real store and the real security kernel.
  """

  use ExUnit.Case, async: false
  @moduletag :fast

  alias Arbor.Contracts.Security.Identity
  alias Arbor.Security
  alias Arbor.Security.TestCapabilityMutation
  alias Arbor.Trust
  alias Arbor.Trust.ApprovalGuard

  import Arbor.Trust.TestHelpers, only: [actor_authority!: 0, ensure_provisioned_grant_owner!: 0]

  @provenance %{source: :caps_file, issuer_id: "agent_test_issuer"}

  setup do
    :ok = ensure_provisioned_grant_owner!()

    put_env(:arbor_trust, :approval_guard_enabled, true)
    put_env(:arbor_trust, :policy_enforcer_enabled, true)
    # A gated call then ends in {:error, :escalation_disabled}.
    put_env(:arbor_capabilities, :consensus_escalation_enabled, false)

    holder = trusted_agent!("holder")
    worker = trusted_agent!("worker")
    {_operator, operator_authority} = actor_authority!()

    {:ok, proof} =
      Security.build_signing_authority_acquisition_proof(holder.agent_id, holder.private_key,
        purpose: :delegated_provenance_security_regression
      )

    {:ok, holder_authority} =
      Security.open_ephemeral_signing_authority(proof, holder.private_key)

    %{
      holder: holder.agent_id,
      worker: worker.agent_id,
      holder_authority: holder_authority,
      operator_authority: operator_authority,
      uri: "arbor://code/write/lib/delegated_#{System.unique_integer([:positive])}.ex"
    }
  end

  for {label, key} <- [{"an atom", :provenance}, {"a string", "provenance"}] do
    @tag marker: %{key => @provenance}
    test "security regression: a delegated copy with #{label} provenance key still has to ask",
         ctx do
      {:ok, held} = grant(ctx, ctx.holder, %{})
      assert_gated(held, ctx.holder, ctx.uri)

      {:ok, copy} =
        Security.delegate(held.id, ctx.worker,
          actor_authority: ctx.holder_authority,
          metadata: ctx.marker
        )

      assert {:ok, ^copy} = TestCapabilityMutation.get_capability(copy.id)
      assert_gated(copy, ctx.worker, ctx.uri)
    end
  end

  test "an approved grant still skips the ceiling, but not on behalf of whoever it is delegated to",
       ctx do
    {:ok, approved} = grant(ctx, ctx.holder, %{provenance: @provenance})

    assert {:ok, :authorized} = Trust.authorize(ctx.holder, ctx.uri, :execute)
    assert :ok = ApprovalGuard.check(approved, ctx.holder, ctx.uri)

    {:ok, copy} =
      Security.delegate(approved.id, ctx.worker, actor_authority: ctx.holder_authority)

    assert_gated(copy, ctx.worker, ctx.uri)
  end

  # The use is held at the ceiling, by the full authorization path and by the
  # guard that decides it.
  defp assert_gated(capability, principal_id, uri) do
    assert {:error, :escalation_disabled} = Trust.authorize(principal_id, uri, :execute)
    assert {:error, :escalation_disabled} = ApprovalGuard.check(capability, principal_id, uri)
  end

  # A real grant by an operator who may grant, not a fixture write.
  defp grant(ctx, principal_id, metadata) do
    Security.grant(
      principal: principal_id,
      resource: ctx.uri,
      delegation_depth: 1,
      metadata: metadata,
      actor_authority: ctx.operator_authority
    )
  end

  # The most permissive profile there is: `code/write` is gated by the security
  # ceiling alone.
  defp trusted_agent!(name) do
    {:ok, identity} = Identity.generate(name: "delegated-provenance-#{name}")
    :ok = Security.register_identity_fixture(identity)

    on_exit(fn ->
      TestCapabilityMutation.revoke_all(identity.agent_id)
      Security.deregister_identity_fixture(identity.agent_id)
    end)

    {:ok, _profile} = Trust.create_trust_profile(identity.agent_id)
    {baseline, rules} = Trust.Authority.preset_rules(:hands_off)

    {:ok, _profile} =
      Trust.Store.update_profile(identity.agent_id, &%{&1 | baseline: baseline, rules: rules})

    identity
  end

  defp put_env(app, key, value) do
    previous = Application.fetch_env(app, key)
    Application.put_env(app, key, value)

    on_exit(fn ->
      case previous do
        {:ok, old} -> Application.put_env(app, key, old)
        :error -> Application.delete_env(app, key)
      end
    end)
  end
end
