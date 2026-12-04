import Config

# App-local tests own private authority state; they never load product config.
config :arbor_capabilities,
  runtime_host: nil,
  runtime: [start_profile: :full],
  start_children: false,
  storage_backend: nil,
  audit_journal_mode: :ephemeral,
  distributed_signals: false,
  capability_signing_required: false,
  identity_verification: false,
  strict_identity_mode: false,
  reflex_checking_enabled: false,
  policy_enforcer_enabled: false,
  approval_guard_enabled: false,
  uri_registry_enforcement: false,
  egress_gate_enforcing: false,
  system_authority_mode: :ephemeral,
  session_token_secret: "arbor-test-session-token-secret-32-bytes-minimum",
  oidc_registration_mode: :allow,
  master_key_path:
    Path.join([
      System.tmp_dir!(),
      "arbor-capabilities-test-#{System.pid()}",
      "master.key"
    ]),
  # The broker requires a closed issuer descriptor at startup. This dormant
  # test-only name grants no claim until an exact supervised owner exists.
  approval_receipt_issuer_owner: %{
    application: :arbor_trust,
    path: [Arbor.Trust.Supervisor, Arbor.Trust.ConfirmationTracker],
    registered_name: Arbor.Trust.ConfirmationTracker
  },
  signing_key_owner_roles: %{
    system_authority: %{
      application: :arbor_capabilities,
      path: [Arbor.Security.SystemAuthority],
      registered_name: Arbor.Security.SystemAuthority,
      purposes: []
    },
    signing_broker: %{
      application: :arbor_capabilities,
      path: [Arbor.Security.SigningAuthorityBroker],
      registered_name: Arbor.Security.SigningAuthorityBroker,
      purposes: []
    },
    channel_broker: %{
      application: :arbor_capabilities,
      path: [Arbor.Security.ChannelAuthorityBroker],
      registered_name: Arbor.Security.ChannelAuthorityBroker,
      purposes: []
    },
    # Registry startup admits a complete closed role vocabulary. These test-only
    # names are unoccupied, so owner matching denies until a focused test owns one.
    scheduler_owner: %{
      application: :arbor_capabilities,
      path: [Arbor.Security.TestSupport.UnoccupiedSchedulerOwner],
      registered_name: Arbor.Security.TestSupport.UnoccupiedSchedulerOwner,
      purposes: [:scheduler]
    },
    trust_grant_owner: %{
      application: :arbor_trust,
      path: [Arbor.Trust.Supervisor, Arbor.Trust.CapabilityGrantOwner],
      registered_name: Arbor.Trust.CapabilityGrantOwner,
      purposes: [:trust_capability_grant]
    },
    system_lifecycle_owner: %{
      application: :arbor_capabilities,
      path: [Arbor.Security.TestSupport.UnoccupiedSystemLifecycleOwner],
      registered_name: Arbor.Security.TestSupport.UnoccupiedSystemLifecycleOwner,
      purposes: [:system_lifecycle]
    }
  }

config :arbor_trust,
  runtime_host: nil,
  runtime: [start_profile: :full],
  start_children: false,
  # Test composition supplies the historical canonical ownership catalogue;
  # the library itself has no embedded product-domain owner table.
  canonical_domain_owners: %{
    "egress" => :arbor_capabilities,
    "voice" => :arbor_voice,
    "shell" => :arbor_shell,
    "historian" => :arbor_historian,
    "persistence" => :arbor_persistence_host,
    "sandbox" => :arbor_sandbox,
    "agent" => :arbor_agent,
    "chat" => :arbor_gateway,
    "memory" => :arbor_memory,
    "consensus" => :arbor_consensus,
    "comms" => :arbor_comms,
    "signals" => :arbor_kernel_runtime,
    "mcp" => :arbor_gateway,
    "mcp_server" => :arbor_gateway,
    "tool" => :arbor_gateway,
    "status" => :arbor_gateway,
    "fs" => :arbor_capabilities,
    "code" => :arbor_actions,
    "forge" => :arbor_actions,
    "action" => :arbor_actions,
    "ai" => :arbor_ai,
    "net" => :arbor_actions,
    "eval" => :arbor_actions,
    "identity" => :arbor_agent,
    "monitor" => :arbor_kernel_runtime,
    "skill" => :arbor_kernel_runtime,
    "trust" => :arbor_trust,
    "governance" => :arbor_trust,
    "acp" => :arbor_gateway,
    "orchestrator" => :arbor_orchestrator,
    "pipeline" => :arbor_orchestrator,
    "handler" => :arbor_orchestrator
  },
  profile_store: [mode: :memory],
  profile_sync_transport: nil,
  observation: nil,
  pubsub: nil,
  policy_enforcer_enabled: false,
  approval_guard_enabled: false
