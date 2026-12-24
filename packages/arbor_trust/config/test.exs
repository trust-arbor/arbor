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
  infrastructure_auto_prefixes: ["arbor://agent/discover_tools"],
  base_capability_templates: [
    %{resource_uri: "arbor://code/read/self/*", constraints: %{}},
    %{resource_uri: "arbor://consensus/propose/self", constraints: %{rate_limit: 10}},
    %{resource_uri: "arbor://agent/profile/self/*", constraints: %{}},
    %{resource_uri: "arbor://comms/notify/session", constraints: %{rate_limit: 30}}
  ],
  # Test composition pins the historical passive profile policy.
  passive_profile_specs: %{
    high_risk: [
      {"arbor://shell", :arbor_shell, :critical, :irreversible, :process_spawn, :restricted, true,
       :require_human, false, :cheap},
      {"arbor://governance", :arbor_trust, :critical, :irreversible, :governance, :restricted,
       false, :require_human, false, :cheap},
      {"arbor://trust/write", :arbor_trust, :critical, :irreversible, :trust_mutating,
       :restricted, false, :require_human, false, :cheap},
      {"arbor://trust/auto_promote", :arbor_trust, :critical, :irreversible, :trust_mutating,
       :restricted, true, :require_human, false, :cheap},
      {"arbor://agent/create", :arbor_agent, :high, :irreversible, :identity_mutating,
       :restricted, false, :require_human, false, :cheap},
      {"arbor://agent/destroy", :arbor_agent, :critical, :irreversible, :identity_mutating,
       :restricted, true, :require_human, false, :cheap},
      {"arbor://agent/spawn", :arbor_agent, :high, :reversible, :identity_mutating, :restricted,
       true, :require_human, false, :cheap},
      {"arbor://agent/spawn_worker", :arbor_agent, :high, :reversible, :identity_mutating,
       :restricted, true, :require_human, false, :cheap},
      # Dispatch starts autonomous agent work. The dispatched agent still runs
      # through its own trust/capability gates, but this is control-plane
      # authority and may spend model/tool budget, so it is explicitly granted.
      {"arbor://agent/dispatch", :arbor_agent, :high, :reversible, :process_spawn, :restricted,
       true, :require_human, false, :metered},
      {"arbor://agent/task/adopt", :arbor_agent, :high, :reversible, :local_write, :confidential,
       true, :require_human, true, :cheap},
      {"arbor://consensus/admin", :arbor_consensus, :critical, :irreversible, :governance,
       :restricted, false, :require_human, false, :cheap},
      # The authority to approve/deny agent operations. Holding it lets the caller
      # release any gated op it is scoped for (up to shell/governance), so it is a
      # critical, irreversible, governance-class capability that is never auto-minted
      # and never graduation-earned — it is explicitly granted (facade/dashboard).
      {"arbor://approval/answer", :arbor_agent, :critical, :irreversible, :governance,
       :restricted, false, :require_human, false, :cheap},
      {"arbor://monitor/remediate", :arbor_kernel_runtime, :high, :reversible, :process_spawn,
       :restricted, true, :require_human, false, :cheap},
      {"arbor://code/write", :arbor_actions, :high, :reversible, :local_write, :confidential,
       true, :require_human, true, :cheap},
      {"arbor://code/compile", :arbor_actions, :high, :reversible, :process_spawn, :confidential,
       true, :require_human, true, :cheap},
      {"arbor://code/reload", :arbor_actions, :critical, :reversible, :process_spawn, :restricted,
       true, :require_human, false, :cheap},
      {"arbor://code/hot_load", :arbor_actions, :critical, :irreversible, :process_spawn,
       :restricted, true, :require_human, false, :cheap},
      {"arbor://fs/write", :arbor_capabilities, :high, :reversible, :local_write, :confidential,
       true, :require_human, true, :cheap},
      {"arbor://action/git/commit", :arbor_actions, :high, :reversible, :local_write,
       :confidential, true, :require_human, true, :cheap},
      {"arbor://action/git/branch", :arbor_actions, :high, :reversible, :local_write,
       :confidential, true, :require_human, true, :cheap},
      {"arbor://action/git/pr", :arbor_actions, :high, :reversible, :network_egress,
       :confidential, true, :require_human, true, :metered},
      {"arbor://action/github/pr", :arbor_actions, :high, :reversible, :network_egress,
       :confidential, true, :require_human, true, :metered},
      {"arbor://action/mix/format", :arbor_actions, :high, :reversible, :local_write,
       :confidential, true, :require_human, true, :cheap},
      {"arbor://action/code_review/apply_changes", :arbor_actions, :high, :reversible,
       :local_write, :confidential, true, :require_human, true, :cheap},
      # Opens/configures the persistent xAI Realtime connection (api.x.ai, provider
      # xai, model grok-voice-latest — Arbor.Voice.EgressAuthority). Registered
      # 2026-08-04 without a profile, which the coverage guard caught once CI could
      # fail again. Rated alongside the other :network_egress capabilities
      # (action/git/pr, action/github/pr): opening a live bidirectional channel to
      # an external provider is not something an agent should do unattended.
      # Session-scoped with a ~24h ceiling, so :reversible — the route capability
      # covers connect/configure only; user-derived content on that channel needs a
      # separate per-turn arbor://egress/disclose authority.
      {"arbor://voice/realtime/xai", :arbor_voice, :high, :reversible, :network_egress,
       :confidential, true, :require_human, true, :metered}
    ],
    low_friction: [
      {"arbor://fs/read", :arbor_capabilities, :low, :read_only, :read, :confidential, true,
       :auto, true, :cheap, %{rate_limit: 300}},
      {"arbor://fs/list", :arbor_capabilities, :low, :read_only, :read, :confidential, true,
       :auto, true, :cheap, %{rate_limit: 300}},
      {"arbor://code/read", :arbor_actions, :low, :read_only, :read, :confidential, true, :auto,
       true, :cheap, %{rate_limit: 300}},
      {"arbor://historian/query", :arbor_historian, :low, :read_only, :read, :internal, true,
       :auto, true, :cheap, %{rate_limit: 300}},
      {"arbor://memory/read", :arbor_memory, :low, :read_only, :read, :confidential, true, :auto,
       true, :cheap, %{rate_limit: 300}},
      {"arbor://memory/search", :arbor_memory, :low, :read_only, :read, :confidential, true,
       :auto, true, :cheap, %{rate_limit: 300}},
      {"arbor://memory/recall", :arbor_memory, :low, :read_only, :read, :confidential, true,
       :auto, true, :cheap, %{rate_limit: 300}},
      # Recording a memory is the complement of recalling one, and it is the only
      # way an agent can deliberately remember something it was told. It writes
      # ONLY the agent's own knowledge graph — `Arbor.Memory` gates the write on
      # `arbor://memory/write/<agent_id>` — so the blast radius is the agent's own
      # future behaviour, not the operator's filesystem (which is why the other
      # :local_write rows are :high and this one is not). Auto is also the
      # coherent setting: the agent already writes memory autonomously during
      # heartbeat consolidation, so gating INTENTIONAL recording behind :ask while
      # automatic consolidation runs unattended would be backwards.
      {"arbor://memory/add_knowledge", :arbor_memory, :low, :reversible, :local_write,
       :confidential, true, :auto, true, :cheap, %{rate_limit: 300}},
      # Read-only view of the pending-approval queue (carries enriched context, so
      # :confidential). Low-risk read, auto-grantable with a rate limit.
      {"arbor://approval/read", :arbor_agent, :low, :read_only, :read, :confidential, true, :auto,
       true, :cheap, %{rate_limit: 300}},
      # Read-only task status/result view. Results can include diffs and reports,
      # so the data is confidential even though the operation is non-mutating.
      {"arbor://agent/task/read", :arbor_agent, :low, :read_only, :read, :confidential, true,
       :auto, true, :cheap, %{rate_limit: 300}},
      # tool_find_tools. Disclosure is floor ∪ HELD (2026-08-25), so discovery is
      # the only route to a mintable-but-unheld tool — and an unprofiled URI can
      # never be minted, however permissive the mode. Found live: onboard4 called
      # find_tools correctly and was refused with :unprofiled, then the turn failed.
      {"arbor://agent/discover_tools", :arbor_agent, :low, :read_only, :read, :internal, false,
       :auto, true, :cheap, %{rate_limit: 300}}
    ]
  },
  # Test composition supplies the historical canonical ownership catalogue;
  # the library itself has no embedded product-domain owner table.
  canonical_domain_owners: %{
    "egress" => :arbor_capabilities,
    "security" => :arbor_capabilities,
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
    "llm" => :arbor_llm,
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
  not_profileable_reasons: %{
    "arbor://security/grant" =>
      "owned by arbor_capabilities; the right to grant capabilities comes only from an " <>
        "operator's signed grant. It has no risk profile, so trust policy can never " <>
        "mint it",
    "arbor://egress/disclose" =>
      "owned by arbor_security; deliberately outside trust-profile governance — an " <>
        "exact interactive-disclosure authority bound to agent/session/turn/human " <>
        "principal and revalidated before every external effect. Trust standing " <>
        "cannot perform this override by design; see " <>
        ".arbor/decisions/2026-08-03-interactive-egress-disclosure-capability.md",
    "arbor://llm/opencode_zen/probe" =>
      "owned by arbor_llm; the exact OpenCode Zen probe URI requires an explicit " <>
        "direct human :execute grant, with no Trust standing profile or automatic " <>
        "grant; the Agent host revalidates the human key and grant before each " <>
        "model dispatch"
  },
  profile_store: [mode: :memory],
  profile_sync_transport: nil,
  observation: nil,
  pubsub: nil,
  policy_enforcer_enabled: false,
  approval_guard_enabled: false
