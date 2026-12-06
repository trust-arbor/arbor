defmodule Arbor.Security.APIBehaviorNamesTest do
  use ExUnit.Case, async: true

  alias Arbor.Contracts.API.Identity, as: IdentityAPI
  alias Arbor.Contracts.API.Security, as: SecurityAPI

  @moduletag :fast

  @security_callbacks [
    authorize: 4,
    grant: 1,
    delegate: 3,
    revoke: 2,
    list_capabilities: 2,
    issue_signing_authority_bootstrap: 2,
    claim_signing_authority: 1,
    close_signing_authority_bootstrap: 1,
    open_ephemeral_signing_authority: 2,
    issue_platform_activation_authorization: 3,
    start_link: 1,
    healthy?: 0
  ]

  @security_optional [
    delegate: 3,
    issue_signing_authority_bootstrap: 2,
    claim_signing_authority: 1,
    close_signing_authority_bootstrap: 1,
    open_ephemeral_signing_authority: 2,
    issue_platform_activation_authorization: 3
  ]

  @identity_callbacks [
    generate_identity: 1,
    register_identity: 2,
    lookup_public_key: 1,
    lookup_identity_ids_by_display_name: 1,
    verify_request: 1
  ]

  @retired_callbacks [
    check_if_principal_has_capability_for_resource_action: 4,
    grant_capability_to_principal_for_resource: 1,
    delegate_capability_from_principal_to_principal: 3,
    revoke_capability_by_id: 2,
    list_capabilities_for_principal: 2,
    issue_signing_authority_bootstrap_from_owner_bound_possession_proof: 2,
    claim_signing_authority_from_bootstrap_for_calling_process: 1,
    close_signing_authority_bootstrap_and_active_authority: 1,
    open_ephemeral_signing_authority_from_owner_bound_proof_and_private_key: 2,
    issue_signed_platform_activation_authorization_from_live_authority_and_transaction: 3,
    generate_cryptographic_identity_keypair: 1,
    register_agent_identity_with_public_key: 1,
    lookup_public_key_for_agent: 1,
    lookup_non_authoritative_principal_ids_by_identity_display_name: 1,
    verify_signed_request_authenticity: 1
  ]

  test "owned API behaviors name exactly the public Security facade operations" do
    assert MapSet.new(SecurityAPI.behaviour_info(:callbacks)) == MapSet.new(@security_callbacks)

    assert MapSet.new(SecurityAPI.behaviour_info(:optional_callbacks)) ==
             MapSet.new(@security_optional)

    assert MapSet.new(IdentityAPI.behaviour_info(:callbacks)) == MapSet.new(@identity_callbacks)

    assert IdentityAPI.behaviour_info(:optional_callbacks) ==
             [lookup_identity_ids_by_display_name: 1]

    assert Code.ensure_loaded?(Arbor.Security)

    for {name, arity} <- @security_callbacks ++ @identity_callbacks do
      assert function_exported?(Arbor.Security, name, arity), "missing #{name}/#{arity}"
    end

    for {name, arity} <- @retired_callbacks do
      refute function_exported?(Arbor.Security, name, arity),
             "retired alias still exported: #{name}/#{arity}"
    end
  end

  test "one-argument identity registration remains fail closed" do
    assert Code.ensure_loaded?(Arbor.Security)
    assert function_exported?(Arbor.Security, :register_identity, 1)

    assert Arbor.Security.register_identity(:unproven) ==
             {:error, :identity_registration_unauthorized}
  end
end
