import Config

# Registry mechanisms receive the product policy reader through their validated port.
config :arbor_registry, config_provider: Arbor.Common.Config

# Workflow owns event coercion; the product owns stream identities and sinks.
config :arbor_orchestrator,
  observation_provider: Arbor.Orchestrator.Host.Observation,
  observation_actor_key: "session.agent_id"

# Only the host composition may register adapters with real effect admission.
# A request or an adapter's own callbacks cannot confer destination authority.
config :arbor_llm,
  tool_invocation_auditor: Arbor.Security.InvocationProvenance,
  tool_invocation_audit_policy: Arbor.Security,
  tool_executor: Arbor.LLM.ArborActionsExecutor,
  sensitivity_policy: Arbor.AI,
  llm_dispatcher: Arbor.AI.Runtime.Dispatch,
  preprocessor_provider: Arbor.Orchestrator.Config,
  external_provider_adapters: %{"acp" => Arbor.AI.LLM.Adapter.Acp},
  signal_module: Arbor.Signals,
  steering_taint_provider: Arbor.Signals.Taint,
  telemetry_store: Arbor.LLM.Host.Telemetry,
  disclosure_prompt: Arbor.Commands.LLM.DisclosurePrompt,
  opencode_zen_probe_authorizer: Arbor.Agent.Eval.OpenCodeZenProbeAuthorizer,
  sensitivity_guarded_adapters: [
    Arbor.LLM.Adapter.ReqLLM,
    Arbor.LLM.Adapter.OAuthResponses,
    Arbor.LLM.Adapter.LmStudio,
    Arbor.AI.LLM.Adapter.Acp,
    Arbor.Orchestrator.LlmRouting.SensitivityAdapter
  ]

# Product-owned tool discovery keeps both historical definition lookup and formatting.
config :arbor_action_runtime,
  host_applications: [:arbor_actions],
  topics: %{action: :action, security: :security},
  providers: %{
    authority: Arbor.Security,
    verified_context: Arbor.Contracts.Security.AuthContext,
    uri_comparison: Arbor.Contracts.Security.CapabilityUri,
    trust: Arbor.Trust,
    policy: Arbor.Actions.Host.Policy,
    invocation_audit: Arbor.Security.InvocationProvenance,
    approval_receipts: Arbor.Security.ApprovalReceipts,
    registry: Arbor.Actions.Host.Registry,
    taint: Arbor.Signals.Taint,
    catalogue: Arbor.Actions.Host.Catalogue,
    resources: Arbor.Actions.Host.Resources,
    memory_write: Arbor.Actions.MemoryWritePolicy,
    special_admission: Arbor.Actions.Host.SpecialAdmission,
    observation_payload: Arbor.Actions.Host.ObservationPayload,
    durable_signals: Arbor.Signals,
    signals: Arbor.Signals
  }

config :arbor_actions, llm_tool_adapter: Arbor.LLM.ArborActionsExecutor

# Live OpenCode Zen evaluation opens a fresh, nonrenewing session for each
# candidate tier. Three default heartbeat waits allow up to 36 minutes.
config :arbor_agent, opencode_zen_probe_session_ttl_ms: 3_600_000

config :arbor_cartographer, signal_module: Arbor.Signals

# VP-07B0: Hex checksums do not attest Bundlex's secondary native archives.
# Use the separately admitted system PortAudio library via pkg-config only.
config :bundlex, :disable_precompiled_os_deps, apps: [:membrane_portaudio_plugin]

# Common configuration for all Arbor apps
config :arbor_capabilities,
  runtime_host: Arbor.Security.Host.Runtime,
  consensus_module: Arbor.Consensus,
  interaction_router: Arbor.Comms.InteractionRouter,
  invocation_audit_sink: Arbor.Historian,
  operator_resolver: Arbor.Comms.Adapters.SecurityOperatorResolver,
  signal_transport: Arbor.Security.Adapters.SignalsTransport,
  native_notice_source_authorizer: Arbor.Agent.NoticeSourceAuthority,
  authority_audit_consumer_name: Arbor.Historian.AuthorityAuditPuller,
  authority_audit_consumer_application: :arbor_historian,
  approval_receipt_issuer_owner: %{
    application: :arbor_trust,
    path: [Arbor.Trust.Supervisor, Arbor.Trust.ConfirmationTracker],
    registered_name: Arbor.Trust.ConfirmationTracker
  },
  uri_registration_providers: [Arbor.Actions, Arbor.Orchestrator.CodingUriCatalog],
  uri_bootstrap_providers: [Arbor.Orchestrator.CodingUriCatalog],
  signing_key_owner_roles: %{
    profile_owner: %{
      application: :arbor_agent,
      path: [Arbor.Agent.ProfileAuthorityOwner],
      registered_name: Arbor.Agent.ProfileAuthorityOwner,
      # Coding handoffs are issued by this same supervised owner. The key
      # store admits a stored-key bootstrap only when the purpose is listed
      # here; session, heartbeat, and action-cycle were already admitted.
      purposes: [
        :session,
        :heartbeat,
        :action_cycle,
        :exact_activation_failure,
        :coding_task_executor,
        :coding_task_recovery,
        :coding_candidate_operator
      ]
    },
    orchestration_lease_grant_owner: %{
      application: :arbor_agent,
      path: [Arbor.Agent.Orchestration.LeaseGrantOwner],
      registered_name: Arbor.Agent.Orchestration.LeaseGrantOwner,
      purposes: [:orchestration_lease_grant]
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
    # D4 (2026-10-08): the system lifecycle principal that starts auto_start
    # agents for Bootstrap and the Reconciler. Bound to one principal; holds
    # only per-agent rights a human delegated by enabling auto_start.
    system_lifecycle_owner: %{
      application: :arbor_agent,
      path: [Arbor.Agent.SystemLifecycleAuthority],
      registered_name: Arbor.Agent.SystemLifecycleAuthority,
      purposes: [:system_lifecycle]
    },
    gateway_lifecycle_owner: %{
      application: :arbor_gateway,
      path: [Arbor.Gateway.Chat.LifecycleAuthority],
      registered_name: Arbor.Gateway.Chat.LifecycleAuthority,
      purposes: [:gateway_agent_lifecycle]
    },
    voice_egress_grant_owner: %{
      application: :arbor_voice,
      path: [Arbor.Voice.EgressGrantOwner],
      registered_name: Arbor.Voice.EgressGrantOwner,
      purposes: [:voice_egress_grant]
    },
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
    }
  }

config :logger,
  level: :info

# Allow all custom metadata keys in Logger output.
# Arbor libraries use structured logging with keys like :agent_id, :tool, etc.
config :logger, :default_formatter, metadata: :all

# M7: API key redaction filter installed at runtime by Arbor.Common.Application
# See Arbor.Common.LogRedactor for the filter implementation.

# Comms channels — secrets loaded from .env via runtime.exs
config :arbor_comms, :signal,
  # Off until SIGNAL_FROM / SIGNAL_ACCOUNT is set (see runtime.exs). A fresh
  # install used to spawn `signal-cli -u ''` every 10s, log a warning each
  # time, and journal every failure into SQLite — enough write contention to
  # produce "database is locked" and a Trust.Store timeout during the first
  # `mix arbor.agent start`.
  enabled: false,
  poll_interval_ms: 10_000,
  log_dir: "~/.arbor/logs/signal_chat"

# Limitless pendant channel (inbound only)
config :arbor_comms, :limitless,
  # Off until LIMITLESS_API_KEY is set (see runtime.exs). Unconfigured, the
  # poller raised "LIMITLESS_API_KEY not configured" and crash-looped once a
  # minute on every fresh install.
  enabled: false,
  base_url: "https://api.limitless.ai/v1",
  poll_interval_ms: 60_000,
  log_dir: "~/.arbor/logs/limitless_chat",
  log_retention_days: 30,
  checkpoint_file: "~/.arbor/state/limitless_checkpoint"

# Swoosh: we use SMTP adapter directly, disable the API client
config :swoosh, :api_client, false

# Email channel (outbound only)
config :arbor_comms, :email,
  enabled: true,
  log_dir: "~/.arbor/logs/email_chat",
  log_retention_days: 30

# Comms message handler
# Note: authorized_senders, contact_aliases, and response_recipient
# are set in runtime.exs from SIGNAL_TO env var.
config :arbor_comms, :handler,
  enabled: true,
  response_generator: Arbor.AI.CommsResponder,
  conversation_window: 20,
  dedup_window_seconds: 300

# InteractionRouter: which channel maps to which adapter module.
# Dashboard (Phase 1, 2026-06-04) and Signal (Phase 2, 2026-06-06)
# wired today; Telegram/Discord/voice are additive future entries.
config :arbor_comms, :interaction_adapters, %{
  dashboard: Arbor.Dashboard.InteractionAdapter,
  signal: Arbor.Comms.Channels.Signal.InteractionAdapter
}

# Mandatory engine middleware is enabled by default in every environment. Keep
# this explicit so runtime config drift is visible; set false only as a local
# emergency override while debugging a broken middleware rollout.
config :arbor_orchestrator, mandatory_middleware: true

# Pre-turn preprocessor pipeline. DISABLED by default; fails open when enabled.
# Attaches enrichment to turn context under "session.preprocessor.*".
# See docs/arbor/PREPROCESSOR.md. To enable: set preprocessor_enabled: true (per
# environment) and ensure the configured provider (LM Studio) is reachable with the
# model loaded.
#
# The per-stage model/provider config lives in ONE place — the consolidated defaults
# in `Arbor.Orchestrator.Config.@default_preprocessor` (LM Studio + gemma-4-e4b-it-qat
# for the whole pipeline). Do NOT restate the full config here: a second copy drifts
# from the module default (it did — the old copy pinned Ollama/granite and silently
# shadowed the 2026-06-25 consolidation). Override only specific keys when an
# environment genuinely needs to differ.
config :arbor_orchestrator, preprocessor_enabled: false

# P0-1: Default taint enforcement policy for authorize_and_execute.
# :audit_only logs violations without blocking. Use :strict to block.
config :arbor_actions,
  default_taint_policy: :audit_only,
  coding_default_acp_agent: "codex",
  # Production default: node-restart durable retained-workspace journal is on.
  # config/test.exs must disable this so MIX_ENV=test never opens ~/.arbor.
  workspace_retention_journal_enabled: true

# The umbrella owns this upward runtime composition: Shell stays independent
# of Actions while every generic agent call uses the real Security/Trust-aware
# command and filesystem authorizer. Missing/invalid library config still
# fails closed; a standalone Shell consumer must supply its own reviewed owner.
config :arbor_shell, agent_authorizer: Arbor.Actions.Shell

# Channel senders for arbor_actions (runtime resolution, no compile-time dep)
config :arbor_actions, :channel_senders, %{
  signal: Arbor.Comms.Channels.Signal,
  email: Arbor.Comms.Channels.Email
}

# Channel receivers for arbor_actions (runtime resolution, no compile-time dep)
config :arbor_actions, :channel_receivers, %{
  signal: Arbor.Comms.Channels.Signal,
  limitless: Arbor.Comms.Channels.Limitless
}

# Common owner-scoped config lives under :arbor_kernel, :common. Elixir's
# Config reader deep-merges keyword values from imported environment files.
# Runtime injects the optional provider modules. See Arbor.Common.Config.
config :arbor_kernel,
  common: [
    # The tool catalog (a prompt listing of tool names) is OFF: since disclosure
    # became floor ∪ held (2026-08-25) the tool array carries everything callable,
    # and tool_find_tools is a self-describing semantic search over exactly the
    # tools discovery can deliver. The catalog cost ~8 KB of every cached prefix
    # for a section most turns never use. Enable per agent (`tools: :enabled`)
    # or here if a model proves unable to discover by describing the task.
    tool_catalog_enabled: false,
    # Skills follow the Agent Skills pattern: the catalog (name + one-line
    # purpose, ~2.7k tokens for 66 skills) is always in the stable system
    # prompt; bodies (~850 KB total) load on activation. Was dev-only until
    # 2026-08-25, which left every non-dev agent searching a hidden catalog.
    skill_catalog_enabled: true,
    hands: [
      config_dir: "~/.claude-hands",
      sandbox_image: "claude-sandbox",
      sandbox_credentials_volume: "claude-sandbox-credentials"
    ]
  ]

# P0-4: Default workspace for MCP file operations (FileGuard scope)
config :arbor_gateway, mcp_workspace: "~/.arbor/workspace"
config :arbor_gateway, :chat_agent_facade, Arbor.Agent

# Generic mechanisms use exact trusted host contracts and integration ports.
config :arbor_persistence,
  contract_modules: %{
    record: Arbor.Contracts.Persistence.Record,
    revision: Arbor.Contracts.Persistence.Revision,
    filter: Arbor.Contracts.Persistence.Filter,
    append_operation: Arbor.Contracts.Persistence.AppendOperation
  },
  authorization_provider: Arbor.Security,
  event_bus: Arbor.Signals

# The independent SQL adapter borrows the product Repo explicitly.
config :arbor_persistence_sql,
  repo: Arbor.Persistence.Repo,
  repo_adapter: Ecto.Adapters.SQLite3

# Persistence — Ecto repos for mix tasks (create, migrate, rollback)
# Adapter selected at compile time: SQLite3 (default) or Postgres
# Set ARBOR_DB=postgres to use PostgreSQL (recommended for production)
config :arbor_persistence_host,
  ecto_repos: [Arbor.Persistence.Repo],
  repo_adapter: Ecto.Adapters.SQLite3

# Database backup with age encryption
# To enable, set enabled: true and create a key pair:
#   age-keygen -o ~/.arbor/backup-key-private.txt
#   age-keygen -y ~/.arbor/backup-key-private.txt > ~/.arbor/backup-key.txt
config :arbor_persistence_host, :backup,
  enabled: false,
  backup_dir: "~/.arbor/backups",
  age_key_file: "~/.arbor/backup-key.txt",
  schedule: {3, 0},
  retention: [daily: 7, weekly: 4, monthly: 3]

# Signals configuration is owned by the independent :arbor_signals package.
# Uses runtime configuration to avoid compile-time dependency cycle.
# The checkpoint_store must implement Arbor.Contracts.Persistence.Store behaviour.
# See Arbor.Signals.Config.
config :arbor_signals,
  supervision_root: {:application, :arbor_kernel_runtime},
  supervision_path: [Arbor.Signals.Application],
  auth_context_module: Arbor.KernelRuntime.Adapters.SignalAuthContext,
  checkpoint_module: Arbor.Persistence.Checkpoint,
  checkpoint_store: Arbor.Persistence.Checkpoint.Store.ETS,
  # Signal bus authorization — CapabilityAuthorizer uses fast ETS capability checks
  # via Arbor.Security.can?/3 (runtime bridge, no compile-time dep on arbor_security).
  # Test env overrides to OpenAuthorizer for isolated testing.
  authorizer: Arbor.Signals.Adapters.CapabilityAuthorizer,
  restricted_topics: [:security, :identity],
  # Host-owned event classifications for remote security sync. Reducing
  # mutations and nonce observations remain portable across node-local keys;
  # adding mutations require authenticated transport and stay blocked.
  security_event_catalogue: %{
    authority_reducing: [
      :capability_revoked,
      :capabilities_revoked_all,
      :capabilities_cascade_revoked,
      :capabilities_scope_revoked,
      :identity_deregistered,
      :identity_suspended,
      :identity_revoked
    ],
    authority_adding: [:capability_granted, :identity_registered, :identity_resumed],
    portable_nonmutation: [:nonce_seen]
  },
  # Host-owned selection of Security telemetry events bridged into Signals.
  telemetry_bridge: %{
    events: [
      [:arbor, :security, :authorization_granted],
      [:arbor, :security, :authorization_denied],
      [:arbor, :security, :authorization_pending],
      [:arbor, :security, :capability_granted],
      [:arbor, :security, :capability_revoked],
      [:arbor, :security, :invocation_receipt],
      [:arbor, :security, :identity_registered],
      [:arbor, :security, :identity_verification_succeeded],
      [:arbor, :security, :identity_verification_failed],
      [:arbor, :security, :identity_suspended],
      [:arbor, :security, :identity_resumed],
      [:arbor, :security, :identity_revoked],
      [:arbor, :security, :reflex_triggered],
      [:arbor, :security, :reflex_warning],
      [:arbor, :security, :reflex_registered],
      [:arbor, :security, :reflex_unregistered],
      [:arbor, :security, :reflex_logged],
      [:arbor, :security, :delegation_created],
      [:arbor, :security, :cascade_revocation],
      [:arbor, :security, :egress_observed]
    ],
    id: "arbor-signals-security-telemetry-bridge",
    category: :security,
    durable: false,
    sample: 1.0
  },
  # Bootstrap-only subscriptions for load-bearing distributed security state.
  # Signals verifies the caller is the configured registered process and only
  # admits the fixed events listed for that role.
  security_sync_subscribers: %{
    nonce_cache: %{
      owner: Arbor.Security.Identity.NonceCache,
      supervisor: {:application, :arbor_capabilities},
      child_id: Arbor.Security.Identity.NonceCache,
      events: [:nonce_seen]
    },
    capability_store: %{
      owner: Arbor.Security.CapabilityStore,
      supervisor: {:application, :arbor_capabilities},
      child_id: Arbor.Security.CapabilityStore,
      events: [
        :capability_granted,
        :capability_revoked,
        :capabilities_revoked_all,
        :capabilities_cascade_revoked,
        :capabilities_scope_revoked
      ]
    },
    identity_registry: %{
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
  }

# ExMCP 1.0.0-rc.6+ defaults to :prefer_modern (MCP 2026-07-28 first). Arbor's
# existing HTTP MCP clients, BEAM agent endpoints, and ACP ToolServer peers
# still speak the legacy initialize handshake. Pin the era explicitly so a
# later ExMCP default change cannot flip production wire behavior.
config :ex_mcp, protocol_mode: :legacy_only

# ACP CLI agents for the multi-model review council (subscription-based, no per-token cost).
# Built-in defaults (Arbor.AI.AcpSession.Config) cover native providers, including the
# security-sensitive Grok command. Overrides REPLACE the per-provider default rather than
# deep-merging, so keep policy-owned native launch commands out of this map.
#
# claude uses the built-in default (ClaudeSDK adapter, sonnet, permission_mode
# :default), so a newcomer's Claude Code subscription is not spent on Opus. Set
# ARBOR_ACP_CLAUDE_MODEL (e.g. opus) to pin another model; runtime.exs applies it.
# prod.exs keeps its Opus pin.
#
# antigravity is a built-in native ACP provider using the dedicated
# `antigravity-acp` executable. RuntimeHome replaces HOME and GEMINI_HOME and
# projects only an Arbor-owned oauth-personal token. Do not override its
# policy-owned command here. Optionally select the source outside this map:
#
#   config :arbor_ai,
#     antigravity_acp_token_file: "/private/operator/antigravity-acp.json"
config :arbor_ai, :acp_providers, %{}

# AI routing defaults
config :arbor_ai,
  # Arbor's host explicitly supplies Memory data to AI prompt and thinking paths.
  memory_provider_module: Arbor.Memory.Host.AIProvider,
  # Default provider/model for API calls (via OpenRouter)
  # gpt-oss-120b:free chosen 2026-06-04 after the previous default
  # (trinity-large-preview:free) was retired April 22. Verified
  # available via OpenRouter's /v1/models listing on update.
  default_provider: :openrouter,
  default_model: "openai/gpt-oss-120b:free",
  timeout: 120_000,
  acp_inactivity_timeout_ms: 300_000,
  enable_task_routing: true,
  default_backend: :api,
  routing_strategy: :cost_optimized,
  tier_routing: %{
    critical: [{:anthropic, :opus}, {:anthropic, :sonnet}],
    complex: [{:anthropic, :sonnet}, {:openai, :gpt5}, {:gemini, :auto}],
    moderate: [{:gemini, :auto}, {:anthropic, :sonnet}, {:openai, :gpt5}],
    simple: [{:opencode, :grok}, {:qwen, :qwen_code}, {:gemini, :auto}],
    trivial: [{:opencode, :grok}, {:qwen, :qwen_code}]
  },
  backend_trust_levels: %{
    lmstudio: :highest,
    ollama: :highest,
    anthropic: :high,
    opencode: :high,
    openai: :medium,
    gemini: :medium,
    qwen: :low,
    openrouter: :low
  },
  # Model-granular data-visibility capabilities for sensitivity routing.
  # Nested format: %{default: [...], models: %{"pattern" => [...]}}
  # Flat list format (legacy) also supported: provider: [:public, :internal]
  backend_capabilities: %{
    ollama: %{
      default: [:public, :internal, :confidential, :restricted],
      models: %{"*:cloud" => [:public, :internal]}
    },
    lmstudio: %{default: [:public, :internal, :confidential, :restricted], models: %{}},
    anthropic: %{default: [:public, :internal, :confidential], models: %{}},
    opencode: %{default: [:public, :internal, :confidential], models: %{}},
    # Keyless free tier: its acknowledged disclosure covers prompts, file
    # contents and command output, and excludes sensitive data (BackendTrust).
    opencode_zen: %{default: [:public, :internal], models: %{}},
    openai: %{default: [:public, :internal], models: %{}},
    gemini: %{default: [:public, :internal], models: %{}},
    openrouter: %{
      default: [:public],
      models: %{
        "anthropic/*" => [:public, :internal, :confidential],
        "google/*" => [:public, :internal]
      }
    },
    qwen: %{default: [:public], models: %{}}
  },
  # Routing candidates for sensitivity-aware auto-selection.
  # Lower priority = preferred. Router picks the lowest-priority candidate
  # that can handle the data sensitivity level.
  routing_candidates: [
    %{provider: :ollama, model: "llama3.2", priority: 1},
    %{provider: :lmstudio, model: "default", priority: 2},
    %{provider: :anthropic, model: "claude-sonnet-4-5-20250514", priority: 3},
    %{provider: :openrouter, model: "anthropic/claude-sonnet-4-5-20250514", priority: 4}
  ],
  embedding_routing: %{
    preferred: :local,
    providers: [
      {:ollama, "nomic-embed-text"},
      {:lmstudio, "text-embedding"},
      {:openai, "text-embedding-3-small"}
    ],
    fallback_to_cloud: true
  },
  # Budget tracking (Phase 2)
  enable_budget_tracking: true,
  daily_api_budget_usd: 10.00,
  budget_prefer_free_threshold: 0.5,
  budget_persistence: false,
  budget_persistence_path: "~/.arbor/budget-tracker.json",
  cost_overrides: %{},
  signal_verbosity: :normal,

  # Sensitivity routing modes are now resolved via trust profiles:
  # Arbor.Trust.Policy.effective_mode(agent_id, "arbor://ai/sensitivity") → :block/:ask/:allow/:auto
  # Maps to routing modes: :block→:block, :ask→:gated, :allow→:warn, :auto→:auto
  #
  # Per-agent overrides for sensitivity routing mode.
  # Takes precedence over trust profile resolution.
  sensitivity_routing_overrides: %{},

  # Usage stats tracking (Phase 3)
  enable_stats_tracking: true,
  stats_retention_days: 7,
  stats_persistence: false,
  stats_persistence_path: "~/.arbor/usage-stats.json",
  enable_reliability_routing: false,
  reliability_alert_threshold: 0.8

# Agent autonomy: temporal awareness + cognitive modes + heartbeat loop
config :arbor_agent,
  # Structured task kinds -> TaskExecutor modules (root app wiring only; no
  # arbor_agent -> arbor_orchestrator compile dependency).
  task_executors: %{
    "coding_change" => Arbor.Orchestrator.CodingTaskExecutor
  },
  # Timing context — inject conversational timing into agent prompts
  timing_context_enabled: true,
  timing_format: :human,
  response_urgency_threshold_ms: 120_000,
  # Cognitive mode prompts — specialized framing for background tasks
  cognitive_prompts_enabled: true,
  cognitive_mode_models: %{
    consolidation: "haiku"
  },
  # Heartbeat loop — periodic autonomous processing
  heartbeat_enabled: true,
  heartbeat_interval_ms: 60_000,
  heartbeat_skip_when_busy: true,
  # Message queueing during busy heartbeats
  message_queue_max_size: 100,
  # Context window persistence
  context_persistence_enabled: true,
  context_compression_enabled: true,
  context_window_dir: "~/.arbor/context_windows",
  default_preset: :balanced,
  # Idle reflection — cognitive exploration during quiet time
  idle_reflection_enabled: true,
  idle_reflection_chance: 0.3,
  # LLM heartbeat think cycle (via OpenRouter API)
  # gpt-oss-20b:free chosen 2026-06-04 — smaller/faster than the
  # default_model since heartbeats are short single-shot calls.
  # Verified available via OpenRouter's /v1/models listing on update.
  heartbeat_model: "openai/gpt-oss-20b:free",
  idle_heartbeat_model: "openai/gpt-oss-20b:free",
  heartbeat_provider: :openrouter,
  # Checkpoint — periodic state persistence
  checkpoint_enabled: true,
  checkpoint_interval_ms: 300_000,
  checkpoint_query_threshold: 5,
  checkpoint_store: Arbor.Persistence.Checkpoint.Store.ETS,
  # Context summarization — dual-model approach (Phase 3). The summarizer model
  # follows the system default unless ARBOR_SUMMARIZER_MODEL/_PROVIDER pin one
  # (runtime.exs).
  context_summarization_enabled: true,
  context_max_tokens: 180_000,
  context_min_tokens: 20_000,
  context_recent_ratio: 0.7,
  context_min_recent_messages: 10,
  # Summary tiers
  summary_tiers_enabled: true,
  summary_tier_1_age_hours: 1,
  summary_tier_2_age_hours: 24,
  # Summary cache
  summary_cache_enabled: true,
  summary_cache_ttl_minutes: 60,
  # API agent defaults (tiered config: these are the global tier)
  api_defaults: [
    max_tokens: 16_384,
    temperature: 0.7,
    max_turns: 10
  ],
  # User-editable agent template directory. Files here (`<name>.md`) override
  # the shipped templates baked into the release. `TemplateStore.user_templates_dir/0`
  # expands the leading `~`. Tests override the dir via `set_templates_dir/1`.
  user_templates_dir: "~/.arbor/templates"

# Memory system defaults
config :arbor_memory,
  signal_source_prefixes: %{memory: "arbor://memory/", bridge: "arbor://bridge/"},
  signal_bus_provider: Arbor.Memory.Host.SignalBus,
  durable_provenance_provider: Arbor.Memory.Host.DurableProvenance,
  model_catalogue_provider: Arbor.Common.ModelProfile,
  # The product host retains its existing ordinary/private-conversation gate.
  resource_authority_provider: Arbor.Memory.Host.ResourceAuthority,
  egress_authority_provider: Arbor.Memory.Host.EgressAuthority,
  # The product host supplies the Memory library's AI port explicitly.
  ai_provider_module: Arbor.AI,
  # Private admission and provenance use the focused MemoryAccess facade only
  # when the product host explicitly binds this Memory-owned authority port.
  private_memory_security: Arbor.Security.MemoryAccess,
  # The product host supplies the trusted strict-vector Persistence facade.
  vector_persistence_provider: Arbor.Persistence,
  # The product host supplies durable legacy embedding cleanup and absence.
  legacy_embedding_cleanup_provider: Arbor.Persistence,
  # The product host supplies ordinary legacy embedding CRUD and validation.
  legacy_embedding_provider: Arbor.Persistence,
  # The product host supplies durable relationship persistence; standalone
  # Memory fails these operations closed when no provider is configured.
  relationship_provider: Arbor.Persistence,
  index_max_entries: 10_000,
  index_default_threshold: 0.3,
  kg_default_decay_rate: 0.10,
  kg_max_nodes_per_type: 500,
  default_model: "anthropic:claude-sonnet-4-5-20250514",
  # Embedding backend: :ets, :pgvector (durable store only), or :dual
  # (ETS + durable store). :dual is the product default so indexed memories
  # survive restart via VectorStore.list rehydration on SQLite or Postgres.
  embedding_backend: :dual,
  # Preconscious (Phase 7): Anticipatory retrieval during heartbeats
  preconscious_enabled: true,
  preconscious_threshold: 0.4,
  preconscious_max_per_check: 3,
  preconscious_lookback_turns: 5,
  # Embedding-based dedup: uses Ollama to catch semantic duplicates in self-knowledge
  # that word-set similarity misses (different vocabulary, same concept)
  embedding_dedup_enabled: false

# Vector store: Ecto on the application Repo. Writes and list/2 work on
# SQLite and Postgres; ANN search still requires pgvector (SQLite recall
# rehydrates ETS and scores in-process).
config :arbor_persistence_host,
  # Vector dimension: 768 for nomic-embed-text, 1536 for OpenAI
  embedding_dimension: 768,
  vector_store_backend: Arbor.Persistence.VectorStore.Ecto,
  vector_store_repo: Arbor.Persistence.Repo

# Monitor owner-scoped config lives under :arbor_kernel, :monitor.
# Elixir's Config reader deep-merges keyword values from imported
# environment files. Runtime injects the optional provider modules.
# See Arbor.Monitor.Config.
config :arbor_kernel,
  monitor: [
    signal_emission_enabled: true,
    signal_module: Arbor.Signals
  ]

# KernelRuntime owner-scoped config lives under :arbor_kernel, :kernel_runtime.
# Missing or :full starts Common, Signals, and Monitor. :activation_only
# starts none of those nested applications. See Arbor.KernelRuntime.Config.
config :arbor_kernel,
  kernel_runtime: [
    start_profile: :full
  ]

# Full-profile action-namespace projection. Atom only; activation_only must
# not invoke or load this module. arbor_trust must not depend on arbor_actions.
# Product composition supplies concrete lifecycle, diagnostics and authority-sync ports.
# Canonical Trust/Historian remain the active application and role owners.
config :arbor_trust,
  runtime_host: Arbor.Trust.Host.Runtime,
  observation: Arbor.Trust.Host.Observation,
  profile_sync_transport: Arbor.Trust.Host.ProfileSync,
  pubsub: Arbor.Core.PubSub,
  profile_store: [
    mode: :durable,
    backend: Arbor.Persistence.QueryableStore.Postgres,
    backend_opts: [repo: Arbor.Persistence.Repo],
    collection: "trust_profiles",
    buffer_provider: Arbor.Persistence.BufferedStore,
    buffered_name: :arbor_trust_profiles
  ]

config :arbor_historian,
  authorizer: Arbor.Historian.Host.Authorizer,
  authority_source: Arbor.Historian.Host.AuthoritySource,
  audit_cipher: Arbor.Historian.Host.AuditCipher,
  event_provider: Arbor.Historian.Host.Observation,
  durable_event_log_target: %{
    name: :historian_durable_event_log,
    backend: Arbor.Persistence.EventLog.Ecto,
    opts: [repo: Arbor.Persistence.Repo]
  }

config :arbor_trust, action_profile_provider: Arbor.Actions
# Product policy for unmatched infrastructure lookups, frozen by Trust at startup.
config :arbor_trust, infrastructure_auto_prefixes: ["arbor://agent/discover_tools"]
# Product-owned universal grants, frozen by Trust in its startup policy claim.
config :arbor_trust,
  base_capability_templates: [
    %{resource_uri: "arbor://code/read/self/*", constraints: %{}},
    %{resource_uri: "arbor://consensus/propose/self", constraints: %{rate_limit: 10}},
    %{resource_uri: "arbor://agent/profile/self/*", constraints: %{}},
    %{resource_uri: "arbor://comms/notify/session", constraints: %{rate_limit: 30}}
  ]

# Passive capability profile policy is host-owned and frozen by Trust at startup.
config :arbor_trust,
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
  }

# Canonical URI ownership is passive product data, admitted into the policy
# snapshot before either Trust startup profile claims the PolicyHost.
config :arbor_trust,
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
  }

# Coverage annotations only: these exact authorities are outside Trust standing
# and risk profiles. Capabilities enforces interactive disclosure; the Agent host
# revalidates the direct human grant before each OpenCode Zen probe dispatch.
config :arbor_trust,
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
  }

# Feature ownership remains a separate passive host mapping.
config :arbor_trust, feature_domain_owners: %{"coding" => :arbor_orchestrator}
config :arbor_trust, approval_evidence_provider: Arbor.Agent.ApprovalEvidence

config :arbor_web, signal_provider: {Arbor.Signals, Arbor.Signals.Bus}

# Dashboard chat model configuration
config :arbor_dashboard,
  chat_models: [
    # Anthropic models — use Claude CLI backend (agentic, tool use, thinking)
    %{id: "haiku", label: "Haiku (fast)", provider: :anthropic, backend: :cli},
    %{id: "sonnet", label: "Sonnet (balanced)", provider: :anthropic, backend: :cli},
    %{id: "opus", label: "Opus (powerful)", provider: :anthropic, backend: :cli},
    # OpenRouter models — use API backend
    %{
      id: "openai/gpt-oss-120b:free",
      label: "GPT-OSS 120B (free)",
      provider: :openrouter,
      backend: :api
    },
    %{
      id: "openai/gpt-oss-20b:free",
      label: "GPT-OSS 20B (free, fast)",
      provider: :openrouter,
      backend: :api
    },
    %{id: "openrouter/pony-alpha", label: "Pony Alpha", provider: :openrouter, backend: :api},
    # Z.AI models — use API backend
    %{id: "GLM-4.7", label: "GLM-4.7 (Z.AI)", provider: :zai_coding_plan, backend: :api}
  ],
  # Heartbeat model choices (API models only — CLI models are too slow)
  heartbeat_models: [
    %{
      id: "openai/gpt-oss-20b:free",
      label: "GPT-OSS 20B (free, fast)",
      provider: :openrouter
    },
    %{
      id: "openai/gpt-oss-120b:free",
      label: "GPT-OSS 120B (free)",
      provider: :openrouter
    },
    %{id: "openrouter/pony-alpha", label: "Pony Alpha", provider: :openrouter},
    %{id: "GLM-4.7", label: "GLM-4.7 (Z.AI)", provider: :zai_coding_plan}
  ]

# arbor_scheduler — Oban substrate. Repo lives in arbor_persistence;
# scheduler depends on persistence so this reference is safe.
#
# Nightly reference-pipeline schedule (UTC):
#   06:00 — upstream-deps check  (git fetch + diff report, pure shell)
#   06:15 — upstream-deps summary (LLM categorizes new commits)
#   06:30 — morning digest       (concatenates all overnight reports)
#   06:45 — morning digest synth (LLM produces 'three things worth caring about')
#
# Each LLM step is offset 15 minutes after its data source so slow
# models / cold caches don't race the next stage. Operators add their
# own jobs to the crontab below. Each pipeline is a DOT file under
# `apps/arbor_scheduler_host/priv/pipelines/`, executed by
# `Arbor.Scheduler.Workers.PipelineRunner` via the orchestrator.
# Legacy version 1 `.caps.json` files fail closed until an operator re-signs
# them as exact version 2 execution attestations with the matching issuer key.
import_config("scheduler_host.exs")

config :arbor_scheduler,
  pipeline_roots: %{
    "scheduler_priv" => Path.expand("../apps/arbor_scheduler_host/priv/pipelines", __DIR__)
  }

# Follow ARBOR_DB so SQLite boot does not start Oban.Notifiers.Postgres.
{oban_engine, oban_notifier} =
  case System.get_env("ARBOR_DB", "sqlite") do
    "postgres" -> {Oban.Engines.Basic, Oban.Notifiers.Postgres}
    _ -> {Oban.Engines.Lite, Oban.Notifiers.PG}
  end

config :arbor_scheduler, Oban,
  repo: Arbor.Persistence.Repo,
  engine: oban_engine,
  notifier: oban_notifier,
  queues: [default: 10, pipelines: 5, maintenance: 2],
  plugins: [
    Oban.Plugins.Pruner,
    {Oban.Plugins.Cron,
     crontab: [
       {"0 6 * * *", Arbor.Scheduler.Workers.PipelineRunner,
        args: %{
          "pipeline_path" => "apps/arbor_scheduler_host/priv/pipelines/upstream_deps_check.v2.dot"
        }},
       {"15 6 * * *", Arbor.Scheduler.Workers.PipelineRunner,
        args: %{
          "pipeline_path" => "apps/arbor_scheduler_host/priv/pipelines/upstream_deps_summary.dot"
        }},
       {"30 6 * * *", Arbor.Scheduler.Workers.PipelineRunner,
        args: %{
          "pipeline_path" => "apps/arbor_scheduler_host/priv/pipelines/morning_digest.v2.dot"
        }},
       {"45 6 * * *", Arbor.Scheduler.Workers.PipelineRunner,
        args: %{
          "pipeline_path" =>
            "apps/arbor_scheduler_host/priv/pipelines/morning_digest_synthesis.dot"
        }}
     ]}
  ]

# Dashboard endpoint
config :arbor_dashboard, Arbor.Dashboard.Endpoint,
  url: [host: "localhost"],
  pubsub_server: Arbor.Dashboard.PubSub,
  # Without an explicit render_errors view, Phoenix derives one from the
  # endpoint's top namespace -> Arbor.ErrorView, which does not exist. Any
  # request that raised (404/500) then crashed the render-errors path itself
  # with `no "500" html template defined for Arbor.ErrorView`, masking the
  # original exception. Point at real, minimal error views instead.
  render_errors: [
    formats: [html: Arbor.Dashboard.ErrorHTML, json: Arbor.Dashboard.ErrorJSON],
    layout: false
  ],
  live_view: [signing_salt: "arbor_dashboard_lv"]

# ── Egress gate (2026-06-14 URI-addressing-vs-classification decision) ───────
#
# The egress gate classifies outbound operations (LLM/web/comms/ACP) by tier
# (on_host / on_premises / external_provider / external_peer) and can gate them.
# It is DARK by default — classification + :egress_observed telemetry run, but
# nothing is blocked or asked. See `.arbor/decisions/2026-06-14-uri-addressing-
# vs-security-classification.md`.
#
# To ENABLE (do this AFTER observing real :egress_observed telemetry — see the
# runbook in the decision doc; flipping blind can halt cloud heartbeats that
# carry untrusted data):
#
#   config :arbor_capabilities, egress_gate_enforcing: true
#   # single-operator default posture so normal cloud egress isn't gated — the
#   # taint-exfil block (untrusted data -> external) + per-agent :block/:ask
#   # tightening still apply:
#   config :arbor_trust, default_egress_modes: %{external_provider: :allow}
#   # optionally gate homelab/LAN egress too (default off):
#   # config :arbor_capabilities, gate_on_premises_egress: true

# Import environment-specific config
# LLM provider fallback for reviewed graphs (council seats pin a preferred
# provider per node). When this host cannot call the preferred provider, the
# LLM handler takes the first available candidate below and the verdict names
# it. Order matters; add your own providers/models here.
# Baseline image step backends (B2a). Selected from the validation runtime's
# reported driver; paths are reviewed host config, not literals in code.
config :arbor_commands,
  baseline_image_executables: %{
    "podman" => "/usr/bin/podman",
    "apple_container" => "/usr/local/bin/container"
  }

# Advisory council: resolve each seat's preferred route against this host
# (same rule as the binding council) through the arbor_llm route probe.
config :arbor_consensus,
  provider_route_mfa: {Arbor.LLM.ProviderRoutes, :status},
  advisory_provider_fallbacks: %{}

config :arbor_orchestrator,
  llm_fallback_providers: [
    {"openai_oauth", "gpt-5.6-sol"},
    {"xai_oauth", "grok-4.6"}
  ],
  llm_provider_fallbacks: %{},
  recovery_resume_options_resolver:
    {Arbor.Orchestrator.CodingRunRecovery, :resolve_coordinator_options}

import_config "#{config_env()}.exs"
