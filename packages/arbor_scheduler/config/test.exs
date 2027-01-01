# No lower-package config imports and no upward application startup.
import Config

config :logger, level: :warning

config :arbor_capabilities,
  runtime_host: nil,
  runtime: [start_profile: :full],
  start_children: false,
  storage_backend: nil,
  audit_journal_mode: :ephemeral,
  distributed_signals: false,
  system_authority_mode: :ephemeral,
  session_token_secret: "arbor-scheduler-core-test-only-session-token-secret",
  master_key_path:
    Path.join(System.tmp_dir!(), "arbor-scheduler-core-test-#{System.pid()}/master.key"),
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
    scheduler_owner: %{
      application: :arbor_scheduler,
      path: [Arbor.Scheduler.RuntimeSupervisor, Arbor.Scheduler.Identity],
      registered_name: Arbor.Scheduler.Identity,
      purposes: [:scheduler]
    },
    trust_grant_owner: %{
      application: :arbor_trust,
      path: [Arbor.Trust.Supervisor, Arbor.Trust.CapabilityGrantOwner],
      registered_name: Arbor.Trust.CapabilityGrantOwner,
      purposes: [:trust_capability_grant]
    },
    # Same deny-until-occupied pattern used by the owning package's tests.
    # This absent role name is data; it creates no process or authority.
    system_lifecycle_owner: %{
      application: :arbor_capabilities,
      path: [Arbor.Security.TestSupport.UnoccupiedSystemLifecycleOwner],
      registered_name: Arbor.Security.TestSupport.UnoccupiedSystemLifecycleOwner,
      purposes: [:system_lifecycle]
    }
  }

# Preserve the existing umbrella/package test posture for unsigned fixture
# capabilities and direct fixture identities. These are test-only values from
# the retained baseline, not proposed product defaults or guard changes.
config :arbor_capabilities,
  capability_signing_required: false,
  identity_verification: false,
  strict_identity_mode: false,
  reflex_checking_enabled: false,
  uri_registry_enforcement: false,
  egress_gate_enforcing: false

config :arbor_trust,
  runtime_host: nil,
  runtime: [start_profile: :full],
  start_children: false,
  profile_store: [mode: :memory],
  profile_sync_transport: nil,
  observation: nil,
  pubsub: nil,
  event_log: nil,
  action_profile_provider: nil,
  infrastructure_auto_prefixes: [],
  # The schema requires one owner, template and passive profile. This closed
  # fixture-only domain avoids importing the product ownership/risk catalogue.
  canonical_domain_owners: %{"scheduler" => :arbor_scheduler},
  base_capability_templates: [
    %{resource_uri: "arbor://scheduler/fixture/self/*", constraints: %{}}
  ],
  passive_profile_specs: %{
    high_risk: [],
    low_friction: [
      {"arbor://scheduler/fixture", :arbor_scheduler, :low, :read_only, :read, :internal, false,
       :require_human, false, :cheap}
    ]
  },
  policy_enforcer_enabled: false,
  approval_guard_enabled: false

config :arbor_scheduler,
  start_children: false,
  orchestrator_module: Arbor.Scheduler.Test.Execution,
  host_spec: %{
    # Exact data from the frozen approved literal is copied explicitly for this
    # test-only fixture. No dev/prod default catalogue is installed.
    identity: %{
      name: "scheduler",
      legacy_signing_locator: "system_scheduler",
      authority_purpose: :scheduler,
      required_capabilities: [
        "arbor://orchestrator/execute/**",
        "arbor://security/identity/register",
        "arbor://security/grant/**",
        "arbor://security/revoke/**",
        "arbor://security/identity/deregister/**"
      ],
      trust_rule_prefix: "arbor://orchestrator/execute"
    },
    resources: %{
      scheme: "arbor",
      invocation: "arbor://orchestrator/execute",
      file_operations: %{read: "arbor://fs/read", write: "arbor://fs/write"}
    },
    run_identity: %{name_prefix: "scheduler-run", runtime_id_default: "ephemeral"},
    owned_run_id_prefix: "scheduler-owned",
    routines: %{
      "morning_digest" => %{
        graph_hash: "f4f85d816d26befcd5ab2140ed6bfcf443e19cb650d0fa91c9075918c8b6b605",
        action_resource: "arbor://action/reports/build_morning_digest",
        initial_args: %{
          "reports_directory" => "reports",
          "topics" => ["upstream-deps", "upstream-deps-summary"]
        },
        resource_directories: [
          {:read, ["reports", "upstream-deps"]},
          {:read, ["reports", "upstream-deps-summary"]},
          {:write, ["reports", "morning-digest"]}
        ],
        effect_paths: [
          {:read, ["reports", "upstream-deps"], {:utc_date, ".md"}},
          {:read, ["reports", "upstream-deps-summary"], {:utc_date, ".md"}},
          {:write, ["reports", "morning-digest"], {:utc_date, ".md"}},
          {:write, ["reports", "morning-digest"], {:hex_token, ".arbor-digest-", 32, ".tmp"}}
        ]
      }
    }
  }

# The retained Runtime test inspects child specs only. No Repo or Oban process
# should be started by this composition. This opaque name is not PersistenceHost.
config :arbor_scheduler, Oban,
  repo: Arbor.Scheduler.Test.NoDatabaseRepo,
  testing: :manual,
  queues: false,
  plugins: false
