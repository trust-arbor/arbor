defmodule Arbor.Security.ExtractionBoundaryTest do
  use ExUnit.Case, async: true

  @moduletag :fast

  @root Path.expand("../../..", __DIR__)

  @forbidden_kernel_modules [
    [:Arbor, :Trust],
    [:Arbor, :Actions],
    [:Arbor, :Agent],
    [:Arbor, :AI],
    [:Arbor, :Commands],
    [:Arbor, :Comms],
    [:Arbor, :Consensus],
    [:Arbor, :Dashboard],
    [:Arbor, :Gateway],
    [:Arbor, :Historian],
    [:Arbor, :LLM],
    [:Arbor, :Memory],
    [:Arbor, :Monitor],
    [:Arbor, :Orchestrator],
    [:Arbor, :Sandbox],
    [:Arbor, :Scheduler],
    [:Arbor, :Shell],
    [:Arbor, :Security, :ApprovalGuard],
    [:Arbor, :Security, :PolicyEnforcer]
  ]

  test "B9 security regression: security kernel has no policy or upper-ring module references" do
    violations =
      security_lib_files()
      |> Enum.flat_map(fn path ->
        path
        |> module_references()
        |> Enum.filter(&forbidden_policy_reference?/1)
        |> Enum.map(fn parts -> "#{relative(path)} references #{format_module(parts)}" end)
      end)

    assert violations == []
  end

  test "B9 security regression: security kernel does not depend on arbor_trust" do
    refute mix_exs() =~ ":arbor_trust"
  end

  test "B9 security regression: standalone Core has no Signals references" do
    refs =
      security_lib_files()
      |> Enum.flat_map(fn path ->
        path
        |> module_references()
        |> Enum.filter(&starts_with?(&1, [:Arbor, :Signals]))
        |> Enum.map(fn parts -> {relative(path), parts} end)
      end)

    assert refs == []
  end

  test "shared security fixtures compile from the package's test support" do
    for {module, file} <- [
          {Arbor.Security.TestBootstrap, "test_bootstrap.ex"},
          {Arbor.Security.TestAuditConsumer, "test_audit_consumer.ex"}
        ] do
      assert Application.get_application(module) == :arbor_capabilities

      source = module.module_info(:compile)[:source] |> List.to_string()
      assert relative(source) == Path.join("test/support/arbor/security", file)
    end
  end

  test "OIDC JWKS fixtures are exposed only through package test support" do
    module = Arbor.Security.TestOIDC

    assert Code.ensure_loaded?(module)
    assert Application.get_application(module) == :arbor_capabilities

    source = module.module_info(:compile)[:source] |> List.to_string()
    assert relative(source) == "test/support/arbor/security/test_oidc.ex"

    assert function_exported?(module, :put_jwks, 2)
    assert function_exported?(module, :put_jwks, 3)
    assert function_exported?(module, :delete_jwks, 1)

    assert Code.ensure_loaded?(Arbor.Security)
    refute function_exported?(Arbor.Security, :put_oidc_jwks_fixture, 2)
    refute function_exported?(Arbor.Security, :put_oidc_jwks_fixture, 3)
    refute function_exported?(Arbor.Security, :delete_oidc_jwks_fixture, 1)
  end

  test "signing key fixtures are owned and exported only by package test support" do
    [test_exports, production_exports] = security_boundary_exports()
    module = Arbor.Security.TestSigningKeys

    assert "TestSigningKeys" in test_exports
    refute "TestSigningKeys" in production_exports

    assert Code.ensure_loaded?(module)
    assert Application.get_application(module) == :arbor_capabilities

    source = module.module_info(:compile)[:source] |> List.to_string()
    assert relative(source) == "test/support/arbor/security/test_signing_keys.ex"
    assert function_exported?(module, :put_keypair, 3)
    assert function_exported?(module, :store, 2)
    assert function_exported?(module, :delete, 1)

    assert Code.ensure_loaded?(Arbor.Security)
    refute function_exported?(Arbor.Security, :store_signing_keypair_fixture, 3)
    refute function_exported?(Arbor.Security, :store_signing_key_fixture, 2)
    refute function_exported?(Arbor.Security, :delete_signing_key_fixture, 1)
  end

  test "conversation proof fixture is owned and exported only by package test support" do
    [test_exports, production_exports] = security_boundary_exports()
    module = Arbor.Security.TestConversationSession

    assert "TestConversationSession" in test_exports
    refute "TestConversationSession" in production_exports

    assert Code.ensure_loaded?(module)
    assert Application.get_application(module) == :arbor_capabilities

    source = module.module_info(:compile)[:source] |> List.to_string()
    assert relative(source) == "test/support/arbor/security/test_conversation_session.ex"

    assert {:ok, modules} = :application.get_key(:arbor_capabilities, :modules)
    assert module in modules
    assert function_exported?(module, :issue, 2)

    assert Code.ensure_loaded?(Arbor.Security)
    refute function_exported?(Arbor.Security, :issue_conversation_session_fixture, 2)
  end

  test "disclosure capability fixture stays off the root facade" do
    assert Code.ensure_loaded?(Arbor.Security)
    assert Code.ensure_loaded?(Arbor.Security.DisclosureCapability)
    assert function_exported?(Arbor.Security.DisclosureCapability, :issue_fixture, 1)

    refute function_exported?(Arbor.Security, :issue_disclosure_capability_fixture, 1)
  end

  test "local genesis reset fixture stays off the root facade" do
    assert Code.ensure_loaded?(Arbor.Security)
    assert Code.ensure_loaded?(Arbor.Security.CapabilityStore)

    assert function_exported?(
             Arbor.Security.CapabilityStore,
             :revoke_local_genesis_blockers_fixture,
             0
           )

    refute function_exported?(Arbor.Security, :reopen_local_genesis_fixture, 0)
  end

  test "endorsement verification has one public entry point" do
    assert Code.ensure_loaded?(Arbor.Security)
    assert Code.ensure_loaded?(Arbor.Security.SystemAuthority)
    assert function_exported?(Arbor.Security.SystemAuthority, :verify_agent_endorsement, 1)
    refute function_exported?(Arbor.Security, :verify_agent_endorsement, 1)
  end

  test "delegation mutation fixture is owned by package test support" do
    module = Arbor.Security.TestCapabilityMutation

    assert Code.ensure_loaded?(module)
    assert Application.get_application(module) == :arbor_capabilities

    source = module.module_info(:compile)[:source] |> List.to_string()
    assert relative(source) == "test/support/arbor/security/test_capability_mutation.ex"

    assert function_exported?(module, :delegate, 2)
    assert function_exported?(module, :delegate, 3)

    assert Code.ensure_loaded?(Arbor.Security)
    refute function_exported?(Arbor.Security, :delegate_fixture, 2)
    refute function_exported?(Arbor.Security, :delegate_fixture, 3)
  end

  test "scope revocation fixtures are owned by package test support" do
    [test_exports, production_exports] = security_boundary_exports()
    module = Arbor.Security.TestCapabilityMutation

    assert "TestCapabilityMutation" in test_exports
    refute "TestCapabilityMutation" in production_exports

    assert Code.ensure_loaded?(module)
    assert Application.get_application(module) == :arbor_capabilities

    source = module.module_info(:compile)[:source] |> List.to_string()
    assert relative(source) == "test/support/arbor/security/test_capability_mutation.ex"

    assert function_exported?(module, :revoke_by_session, 1)
    assert function_exported?(module, :revoke_by_task, 1)

    assert Code.ensure_loaded?(Arbor.Security)
    refute function_exported?(Arbor.Security, :revoke_by_session_fixture, 1)
    refute function_exported?(Arbor.Security, :revoke_by_task_fixture, 1)
  end

  test "principal revocation fixture is owned by package test support" do
    [test_exports, production_exports] = security_boundary_exports()
    module = Arbor.Security.TestCapabilityMutation

    assert "TestCapabilityMutation" in test_exports
    refute "TestCapabilityMutation" in production_exports

    assert Code.ensure_loaded?(module)
    assert Application.get_application(module) == :arbor_capabilities

    source = module.module_info(:compile)[:source] |> List.to_string()
    assert relative(source) == "test/support/arbor/security/test_capability_mutation.ex"

    assert function_exported?(module, :revoke_all, 1)

    assert Code.ensure_loaded?(Arbor.Security)
    refute function_exported?(Arbor.Security, :revoke_all_fixture, 1)
  end

  test "role assignment fixture is owned by package test support" do
    [test_exports, production_exports] = security_boundary_exports()
    module = Arbor.Security.TestCapabilityMutation

    assert "TestCapabilityMutation" in test_exports
    refute "TestCapabilityMutation" in production_exports

    assert Code.ensure_loaded?(module)
    assert Application.get_application(module) == :arbor_capabilities

    source = module.module_info(:compile)[:source] |> List.to_string()
    assert relative(source) == "test/support/arbor/security/test_capability_mutation.ex"

    assert function_exported?(module, :assign_role, 2)
    assert function_exported?(module, :assign_role, 3)

    assert Code.ensure_loaded?(Arbor.Security)
    refute function_exported?(Arbor.Security, :assign_role_fixture, 2)
    refute function_exported?(Arbor.Security, :assign_role_fixture, 3)
  end

  test "capability lookup fixture is owned by package test support" do
    [test_exports, production_exports] = security_boundary_exports()
    module = Arbor.Security.TestCapabilityMutation

    assert "TestCapabilityMutation" in test_exports
    refute "TestCapabilityMutation" in production_exports
    assert Code.ensure_loaded?(module)
    assert Application.get_application(module) == :arbor_capabilities
    assert function_exported?(module, :get_capability, 1)

    assert Code.ensure_loaded?(Arbor.Security)
    refute function_exported?(Arbor.Security, :get_capability_fixture, 1)
  end

  test "identity status fixtures are owned by package test support" do
    [test_exports, production_exports] = security_boundary_exports()
    module = Arbor.Security.TestIdentityMutation

    assert "TestIdentityMutation" in test_exports
    refute "TestIdentityMutation" in production_exports
    assert Code.ensure_loaded?(module)
    assert Application.get_application(module) == :arbor_capabilities

    source = module.module_info(:compile)[:source] |> List.to_string()
    assert relative(source) == "test/support/arbor/security/test_identity_mutation.ex"

    for {name, arity} <- [suspend: 1, suspend: 2, resume: 1, revoke: 1, revoke: 2] do
      assert function_exported?(module, name, arity)
    end

    assert Code.ensure_loaded?(Arbor.Security)

    for {name, arity} <- [
          suspend_identity_fixture: 1,
          suspend_identity_fixture: 2,
          resume_identity_fixture: 1,
          revoke_identity_fixture: 1,
          revoke_identity_fixture: 2
        ] do
      refute function_exported?(Arbor.Security, name, arity)
    end
  end

  test "capability write fixture is owned by package test support" do
    [test_exports, production_exports] = security_boundary_exports()
    module = Arbor.Security.TestCapabilityMutation

    assert "TestCapabilityMutation" in test_exports
    refute "TestCapabilityMutation" in production_exports
    assert Code.ensure_loaded?(module)
    assert Application.get_application(module) == :arbor_capabilities
    assert function_exported?(module, :put_capability, 1)

    assert Code.ensure_loaded?(Arbor.Security)
    refute function_exported?(Arbor.Security, :put_capability_fixture, 1)
  end

  test "capability-store outage fixture stays off the root facade" do
    assert Code.ensure_loaded?(Arbor.Security)
    refute function_exported?(Arbor.Security, :with_capability_store_unregistered_fixture, 1)
  end

  test "acknowledged revocation fixture is owned by package test support" do
    [test_exports, production_exports] = security_boundary_exports()
    module = Arbor.Security.TestCapabilityMutation

    assert "TestCapabilityMutation" in test_exports
    refute "TestCapabilityMutation" in production_exports
    assert Code.ensure_loaded?(module)
    assert Application.get_application(module) == :arbor_capabilities

    source = module.module_info(:compile)[:source] |> List.to_string()
    assert relative(source) == "test/support/arbor/security/test_capability_mutation.ex"

    assert function_exported?(module, :acknowledged_revoke, 1)
    assert function_exported?(module, :acknowledged_revoke, 2)

    assert Code.ensure_loaded?(Arbor.Security)
    refute function_exported?(Arbor.Security, :acknowledged_revoke_fixture, 1)
    refute function_exported?(Arbor.Security, :acknowledged_revoke_fixture, 2)
  end

  test "cascade revocation fixture stays off the root facade" do
    assert Code.ensure_loaded?(Arbor.Security)
    refute function_exported?(Arbor.Security, :cascade_revoke_fixture, 1)
  end

  test "distributed security-sync descriptor is exposed only through package test support" do
    module = Arbor.Security.TestSecuritySync

    assert Code.ensure_loaded?(module)
    assert Application.get_application(module) == :arbor_capabilities

    source = module.module_info(:compile)[:source] |> List.to_string()
    assert relative(source) == "test/support/arbor/security/test_security_sync.ex"

    assert function_exported?(module, :identity_registry_subscriber, 0)

    assert apply(module, :identity_registry_subscriber, []) == %{
             owner: Arbor.Security.Identity.Registry,
             supervisor: {:application, :arbor_capabilities},
             child_id: Arbor.Security.Identity.Registry,
             events: [
               :identity_registered,
               :identity_deregistered,
               :identity_suspended,
               :identity_resumed,
               :identity_revoked
             ]
           }

    refute function_exported?(Arbor.Security, :identity_security_sync_subscriber_fixture, 0)
  end

  test "identity registration proof uses the exported registry without a root test alias" do
    assert Code.ensure_loaded?(Arbor.Security)
    assert Code.ensure_loaded?(Arbor.Security.Identity.Registry)
    assert function_exported?(Arbor.Security.Identity.Registry, :registration_proof, 1)

    refute function_exported?(Arbor.Security, :build_identity_registration_proof_fixture, 1)
  end

  test "test signing uses Crypto without a root facade fixture alias" do
    [test_exports, production_exports] = security_boundary_exports()

    assert "Crypto" in test_exports
    refute "Crypto" in production_exports

    assert Code.ensure_loaded?(Arbor.Security)
    assert Code.ensure_loaded?(Arbor.Security.Crypto)
    assert function_exported?(Arbor.Security.Crypto, :sign, 2)

    refute function_exported?(Arbor.Security, :sign_ed25519_fixture, 2)
  end

  test "OIDC browser operations belong to the OIDC facade" do
    assert Code.ensure_loaded?(Arbor.Security.OIDC)
    assert Code.ensure_loaded?(Arbor.Security)

    for {name, arity} <- [
          {:enabled?, 0},
          {:authenticate_device_flow, 0},
          {:authenticate_device_flow, 1},
          {:providers, 0},
          {:generate_state, 0},
          {:generate_nonce, 0},
          {:build_authorize_url, 3},
          {:build_authorize_url, 4},
          {:exchange_code, 4},
          {:verify_token, 2}
        ] do
      assert function_exported?(Arbor.Security.OIDC, name, arity)
    end

    for {name, arity} <- [
          {:oidc_enabled?, 0},
          {:authenticate_oidc, 0},
          {:authenticate_oidc, 1},
          {:oidc_providers, 0},
          {:generate_oidc_state, 0},
          {:generate_oidc_nonce, 0},
          {:build_oidc_authorize_url, 3},
          {:build_oidc_authorize_url, 4},
          {:exchange_oidc_code, 4},
          {:verify_oidc_token, 2}
        ] do
      refute function_exported?(Arbor.Security, name, arity)
    end
  end

  test "human identity prefix checks stay inside session-token admission" do
    assert Code.ensure_loaded?(Arbor.Security)
    refute function_exported?(Arbor.Security, :human_identity?, 1)
  end

  test "OIDC identity derivation is public while its store is private in production" do
    [test_exports, production_exports] = security_boundary_exports()

    assert "OIDC.IdentityStore" in test_exports
    refute "OIDC.IdentityStore" in production_exports
    assert "OIDC" in production_exports

    claims = %{iss: "https://issuer.example", sub: "subject-1"}

    assert Arbor.Security.OIDC.derive_agent_id(claims) ==
             Arbor.Security.OIDC.IdentityStore.derive_agent_id(claims)

    assert Arbor.Security.OIDC.derive_agent_id(%{"iss" => claims.iss, "sub" => claims.sub}) ==
             Arbor.Security.OIDC.derive_agent_id(claims)
  end

  test "package-owned security children are private at the production boundary" do
    [test_exports, production_exports] = security_boundary_exports()

    for child <- ~w(Crypto EgressGate SupervisedOwner) do
      refute child in production_exports
    end

    assert "Audit" in production_exports
    assert "Audit" in test_exports
    refute "Events" in production_exports

    for child <- ~w(Crypto Events) do
      assert child in test_exports
    end

    for child <- ~w(EgressGate SupervisedOwner) do
      refute child in test_exports
    end
  end

  test "audit reads are exposed through a four-operation facade" do
    assert Code.ensure_loaded?(Arbor.Security.Audit)

    for {name, arity} <- [
          {:get_history, 0},
          {:get_history, 1},
          {:get_by_type, 1},
          {:get_by_type, 2},
          {:get_for_principal, 1},
          {:get_for_principal, 2},
          {:get_recent, 0},
          {:get_recent, 1}
        ] do
      assert function_exported?(Arbor.Security.Audit, name, arity)
    end
  end

  test "native notice operations have one small public facade" do
    [test_exports, production_exports] = security_boundary_exports()

    assert "Notices" in test_exports
    assert "Notices" in production_exports
    refute "NativeConversationNotices" in production_exports
    refute "NativeNoticeBroker" in production_exports

    assert Code.ensure_loaded?(Arbor.Security.Notices)

    for {old_name, new_name, arity} <- [
          {:begin_native_notice_profile_mutation, :begin_profile_mutation, 1},
          {:finish_native_notice_profile_mutation, :finish_profile_mutation, 1},
          {:open_native_notice_source, :open_source, 1},
          {:delegate_native_notice_worker, :delegate_worker, 2},
          {:claim_native_notice_worker, :claim_worker, 1},
          {:native_notice_action_resource, :resource, 1},
          {:prepare_native_notice_publication, :prepare, 2},
          {:activate_native_notice_publication, :activate, 1},
          {:native_notice_publication_value, :value, 1},
          {:consume_native_notice_commit, :authorize_commit, 2},
          {:reconcile_native_notice_commit, :mark_reconciled, 2},
          {:finish_native_notice_publication, :finish, 2},
          {:close_native_notice_worker, :close_worker, 0},
          {:discard_native_notice_publication, :discard, 0}
        ] do
      assert function_exported?(Arbor.Security.Notices, new_name, arity)
      refute function_exported?(Arbor.Security, old_name, arity)
    end
  end

  test "MCP server approval URI has one public facade" do
    [test_exports, production_exports] = security_boundary_exports()

    assert "McpServerApproval" in test_exports
    assert "McpServerApproval" in production_exports
    refute "McpServerApprovalCore" in production_exports
    refute "McpServerAdmissionCore" in production_exports

    facade = Arbor.Security.McpServerApproval
    assert Code.ensure_loaded?(facade)
    assert Application.get_application(facade) == :arbor_capabilities
    assert function_exported?(facade, :resource_uri, 2)
    assert function_exported?(facade, :prefix, 0)
    assert function_exported?(facade, :admit, 1)
    assert function_exported?(facade, :admit_env, 1)
    refute function_exported?(Arbor.Security, :mcp_server_approval_uri, 2)
    refute function_exported?(Arbor.Security, :mcp_server_approval_prefix, 0)

    config = %{transport: :stdio, command: ["mcp-server"]}
    assert {:ok, uri} = apply(facade, :resource_uri, ["example", config])
    assert {:ok, ^uri} = Arbor.Security.McpServerApprovalCore.resource_uri("example", config)
    assert apply(facade, :prefix, []) == Arbor.Security.McpServerApprovalCore.prefix()
  end

  test "issuer operations have one public facade and a private production registry" do
    [test_exports, production_exports] = security_boundary_exports()

    assert "Issuers" in test_exports
    assert "Issuers" in production_exports
    assert "IssuerRegistry" in test_exports
    refute "IssuerRegistry" in production_exports

    facade = Arbor.Security.Issuers
    assert Code.ensure_loaded?(facade)
    assert Application.get_application(facade) == :arbor_capabilities

    for {old_name, new_name, arity} <- [
          {:lookup_issuer, :lookup, 1},
          {:register_issuer, :register, 2},
          {:register_issuer, :register, 3},
          {:update_issuer_envelopes, :update_envelopes, 2},
          {:update_issuer_envelopes, :update_envelopes, 3},
          {:revoke_issuer, :revoke, 1},
          {:revoke_issuer, :revoke, 2},
          {:revoke_issuer, :revoke, 3},
          {:issuer_mutation_payload_digest, :mutation_payload_digest, 3},
          {:issuer_mutation_payload_digest, :mutation_payload_digest, 4},
          {:prepare_key_file_issuer_mutation, :prepare_key_file_mutation, 3}
        ] do
      assert function_exported?(facade, new_name, arity)
      refute function_exported?(Arbor.Security, old_name, arity)
    end

    assert function_exported?(facade, :verify_envelope, 2)
  end

  test "authority audit delivery has one public facade" do
    [test_exports, production_exports] = security_boundary_exports()

    assert "AuthorityAuditDelivery" in test_exports
    assert "AuthorityAuditDelivery" in production_exports

    facade = Arbor.Security.AuthorityAuditDelivery
    assert Code.ensure_loaded?(facade)
    assert Application.get_application(facade) == :arbor_capabilities
    assert Code.ensure_loaded?(Arbor.Security)

    for {old_name, new_name, arity} <- [
          {:authority_audit_delivery_batch, :batch, 0},
          {:reconcile_authority_audit, :reconcile, 0},
          {:acknowledge_authority_audit, :acknowledge, 2}
        ] do
      assert function_exported?(facade, new_name, arity)
      refute function_exported?(Arbor.Security, old_name, arity)
    end
  end

  test "approval receipts have one public facade and a private broker" do
    [test_exports, production_exports] = security_boundary_exports()

    assert "ApprovalReceipts" in test_exports
    assert "ApprovalReceipts" in production_exports
    refute "ApprovalReceiptBroker" in production_exports
    refute "ApprovedInvocation" in production_exports

    facade = Arbor.Security.ApprovalReceipts
    assert Code.ensure_loaded?(facade)
    assert Application.get_application(facade) == :arbor_capabilities
    assert Code.ensure_loaded?(Arbor.Security)
    assert function_exported?(facade, :run_approved, 6)
    assert function_exported?(facade, :run_unapproved, 1)
    assert function_exported?(facade, :running_approved?, 2)

    for {old_name, new_name, arity} <- [
          {:approval_argument_digest, :argument_digest, 1},
          {:issue_approval_receipt, :issue, 5},
          {:issue_approval_receipt, :issue, 6},
          {:claim_approval_receipt_issuer, :claim_issuer, 0},
          {:claim_approval_receipt_issuer, :claim_issuer, 1},
          {:confirm_consumed_approval_receipt, :confirm_consumed, 5}
        ] do
      assert function_exported?(facade, new_name, arity)
      refute function_exported?(Arbor.Security, old_name, arity)
    end
  end

  test "approval receipt fixtures are owned by package test support" do
    [test_exports, production_exports] = security_boundary_exports()
    module = Arbor.Security.TestApprovalReceipts

    assert "TestApprovalReceipts" in test_exports
    refute "TestApprovalReceipts" in production_exports

    assert Code.ensure_loaded?(module)
    assert Application.get_application(module) == :arbor_capabilities

    source = module.module_info(:compile)[:source] |> List.to_string()
    assert relative(source) == "test/support/arbor/security/test_approval_receipts.ex"

    assert function_exported?(module, :issue, 5)
    assert function_exported?(module, :consume, 5)

    assert Code.ensure_loaded?(Arbor.Security)
    refute function_exported?(Arbor.Security, :issue_approval_receipt_fixture, 5)
    refute function_exported?(Arbor.Security, :consume_approval_receipt_fixture, 5)

    {:ok, digest} =
      Arbor.Security.ApprovalReceipts.argument_digest(%{command: "echo fixture"})

    principal = "agent_receipt_#{System.unique_integer([:positive])}"
    resource = "arbor://shell/exec/echo"
    request_id = "irq_receipt_#{System.unique_integer([:positive])}"

    assert {:ok, receipt} = module.issue(principal, resource, :execute, digest, request_id)
    assert :ok = module.consume(receipt, principal, resource, :execute, digest)

    assert {:error, :invalid_approval_receipt} =
             module.consume(receipt, principal, resource, :execute, digest)
  end

  test "invocation provenance has one narrow public facade and a private implementation" do
    [test_exports, production_exports] = security_boundary_exports()

    assert "InvocationProvenance" in test_exports
    assert "InvocationProvenance" in production_exports
    refute "InvocationAudit" in production_exports

    facade = Arbor.Security.InvocationProvenance
    assert Code.ensure_loaded?(facade)
    assert Application.get_application(facade) == :arbor_capabilities
    assert Code.ensure_loaded?(Arbor.Security)

    for {old_name, new_name, arity} <- [
          {:with_invocation_audit, :run, 2},
          {:current_invocation_id, :current_id, 0},
          {:admit_invocation_effect, :admit_effect, 0}
        ] do
      assert function_exported?(facade, new_name, arity)
      refute function_exported?(Arbor.Security, old_name, arity)
    end
  end

  test "authority audit status has one narrow public facade" do
    [test_exports, production_exports] = security_boundary_exports()

    assert "AuthorityAuditStatus" in test_exports
    assert "AuthorityAuditStatus" in production_exports

    facade = Arbor.Security.AuthorityAuditStatus
    assert Code.ensure_loaded?(facade)
    assert Application.get_application(facade) == :arbor_capabilities
    assert Code.ensure_loaded?(Arbor.Security)

    for {old_name, new_name, arity} <- [
          {:audit_journal_status, :journal_status, 0},
          {:audit_journal_pending_operations, :pending_operations, 0},
          {:capability_mutation_audit_status, :mutation_status, 0}
        ] do
      assert function_exported?(facade, new_name, arity)
      refute function_exported?(Arbor.Security, old_name, arity)
    end
  end

  test "channel authority operations have one narrow public facade" do
    [test_exports, production_exports] = security_boundary_exports()

    assert "Channel" in test_exports
    assert "Channel" in production_exports
    assert "ChannelAuthorityBroker" in production_exports
    assert Code.ensure_loaded?(Arbor.Security.Channel)

    for {old_name, new_name, arity} <- [
          {:issue_channel_authority, :issue, 2},
          {:close_channel_authority, :close, 1},
          {:channel_authority_principal, :principal, 2},
          {:sign_channel_message, :sign, 3},
          {:seal_channel_message, :seal, 3},
          {:unseal_channel_message, :unseal, 3},
          {:verify_channel_message_signature, :verify, 4}
        ] do
      assert function_exported?(Arbor.Security.Channel, new_name, arity)
      refute function_exported?(Arbor.Security, old_name, arity)
    end
  end

  test "raw key material stays private behind the channel authority facade" do
    [test_exports, production_exports] = security_boundary_exports()

    for exports <- [test_exports, production_exports] do
      assert "Channel" in exports
      refute "Keychain" in exports
    end

    assert Code.ensure_loaded?(Arbor.Security)

    for {name, arity} <- [
          {:new_keychain, 1},
          {:keychain_seal_for_peer, 3},
          {:keychain_unseal_from_peer, 3}
        ] do
      refute function_exported?(Arbor.Security, name, arity)
    end
  end

  test "approval escalation is reached through the Security facade" do
    [test_exports, production_exports] = security_boundary_exports()

    assert "Escalation" in test_exports
    refute "Escalation" in production_exports

    assert Code.ensure_loaded?(Arbor.Security)
    assert function_exported?(Arbor.Security, :maybe_escalate, 3)
    assert function_exported?(Arbor.Security, :maybe_escalate, 4)
  end

  test "URI prefix catalog has one narrow public facade" do
    [test_exports, production_exports] = security_boundary_exports()

    assert "UriCatalog" in test_exports
    assert "UriCatalog" in production_exports
    refute "UriRegistry" in production_exports
    assert Code.ensure_loaded?(Arbor.Security.UriCatalog)
    assert Code.ensure_loaded?(Arbor.Security)

    for {old_name, new_name, arity} <- [
          {:canonical_uri_prefixes, :canonical_prefixes, 0},
          {:registered_uri_prefixes, :registered_prefixes, 0},
          {:register_uri_provider, :register_provider, 1}
        ] do
      assert function_exported?(Arbor.Security.UriCatalog, new_name, arity)
      refute function_exported?(Arbor.Security, old_name, arity)
    end

    assert function_exported?(Arbor.Security, :uri_registered?, 1)

    assert Arbor.Security.register_uri_prefix("arbor://untrusted") ==
             {:error, :uri_mutation_unauthorized}
  end

  test "identity alias resolution has one public facade" do
    [test_exports, production_exports] = security_boundary_exports()

    assert "IdentityAlias" in test_exports
    assert "IdentityAlias" in production_exports
    assert Code.ensure_loaded?(Arbor.Security.IdentityAlias)
    assert function_exported?(Arbor.Security.IdentityAlias, :resolve, 1)
    assert function_exported?(Arbor.Security.IdentityAlias, :same_principal?, 2)

    assert Code.ensure_loaded?(Arbor.Security)
    refute function_exported?(Arbor.Security, :resolve_identity_alias, 1)
    refute function_exported?(Arbor.Security, :same_principal?, 2)
  end

  test "production boundary exposes only the supported security surface" do
    [test_exports, production_exports] = security_boundary_exports()

    assert production_exports ==
             ~w(
               Audit
               ApprovalReceipts
               AuthorityAuditDelivery
               AuthorityAuditStatus
               AuthDecision
               Channel
               ChannelAuthorityBroker
               Configuration
               Contracts.EventLogAdapter
               Contracts.NativeNoticeSourceAuthorizer
               Contracts.OperatorResolver
               Contracts.RuntimeHost
               Contracts.SignalTransport
               Contracts.UriPrefixProvider
               FileGuard
               Identity.Registry
               Identity.ReplayPeers
               IdentityAlias
               InvocationProvenance
               Issuers
               McpServerApproval
               MemoryAccess
               Notices
               OIDC
               OperatorKeyFile
               SigningAuthorityBroker
               Store.JSONFile
               SystemAuthority
               UriCatalog
             )

    assert "Config" in test_exports
    assert "Configuration" in test_exports
    refute "Config" in production_exports

    for child <- ~w(SigningAuthorityBroker ChannelAuthorityBroker Store.JSONFile UriRegistry) do
      assert child in test_exports
    end

    for module <- [
          Arbor.Security.SigningAuthorityBroker,
          Arbor.Security.ChannelAuthorityBroker,
          Arbor.Security.Store.JSONFile,
          Arbor.Security.UriRegistry
        ] do
      assert Code.ensure_loaded?(module)
      assert Application.get_application(module) == :arbor_capabilities
    end

    assert Code.ensure_loaded?(Arbor.Security)

    assert function_exported?(Arbor.Security, :uri_registered?, 1)
  end

  defp security_boundary_exports do
    ast =
      @root
      |> Path.join("lib/arbor/security.ex")
      |> File.read!()
      |> Code.string_to_quoted!()

    {_ast, exports} =
      Macro.prewalk(ast, [], fn
        {:use, _, [{:__aliases__, _, [:Boundary]}, opts]} = node, acc ->
          names = opts |> Keyword.fetch!(:exports) |> Enum.map(&Macro.to_string/1)
          {node, [names | acc]}

        node, acc ->
          {node, acc}
      end)

    Enum.reverse(exports)
  end

  defp security_lib_files do
    @root
    |> Path.join("lib/**/*.ex")
    |> Path.wildcard()
    |> Enum.sort()
  end

  defp module_references(path) do
    {:ok, ast} =
      path
      |> File.read!()
      |> Code.string_to_quoted(file: path)

    {_ast, refs} =
      Macro.prewalk(ast, MapSet.new(), fn
        {:__aliases__, _meta, parts} = node, refs ->
          {node, MapSet.put(refs, parts)}

        node, refs ->
          {node, refs}
      end)

    MapSet.to_list(refs)
  end

  defp forbidden_policy_reference?(parts) do
    Enum.any?(@forbidden_kernel_modules, &starts_with?(parts, &1))
  end

  defp starts_with?(parts, prefix), do: Enum.take(parts, length(prefix)) == prefix

  defp mix_exs, do: File.read!(Path.join(@root, "mix.exs"))
  defp relative(path), do: Path.relative_to(path, @root)
  defp format_module(parts), do: Enum.join(parts, ".")
end
