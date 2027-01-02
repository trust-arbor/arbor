import Config

config :logger, level: :debug

# Load .env at compile time so ARBOR_DB is available for adapter selection.
# runtime.exs also loads .env, but compile-time config runs first.
dotenv_path = Path.join(__DIR__, "../.env")

# Keep synchronized with Mix.Tasks.Arbor.Helpers.dotenv_key_allowed?/1. Config
# evaluation happens before that module is guaranteed to be compiled, so this
# boundary must remain self-contained.
dotenv_allowed_exact =
  MapSet.new(~w(
    ANTHROPIC_API_KEY ANTHROPIC_AUTH_TOKEN ANTHROPIC_BASE_URL
    OPENAI_API_KEY OPENROUTER_API_KEY GOOGLE_API_KEY GEMINI_API_KEY
    XAI_API_KEY GROK_CODE_XAI_API_KEY ZAI_API_KEY ZAI_CODING_PLAN_API_KEY
    OLLAMA_API_KEY OLLAMA_BASE_URL LM_STUDIO_BASE_URL
    BRAVE_API_KEY BRAVE_SEARCH_API_KEY EXA_API_KEY TINYFISH_API_KEY LIMITLESS_API_KEY
    CURSOR_API_KEY CURSOR_AUTH_TOKEN
    DATABASE_URL DB_HOST DB_USER DB_PASS DB_SSL
    DASHBOARD_HOST DASHBOARD_PORT DASHBOARD_USER DASHBOARD_PASS SECRET_KEY_BASE
    OIDC_ALLOW_HTTP OIDC_ISSUER OIDC_CLIENT_ID OIDC_CLIENT_SECRET OIDC_SCOPES
    OIDC_DEVICE_FLOW OIDC_DEVICE_CLIENT_ID OIDC_ALLOWED_SUBJECTS OIDC_ALLOWED_EMAIL_DOMAINS
    SIGNAL_FROM SIGNAL_ACCOUNT SIGNAL_TO SIGNAL_CLI_PATH
    SMTP_USER SMTP_PASS SMTP_HOST SMTP_PORT EMAIL_TO
    UNIFIED_LLM_DEFAULT_MODEL UNIFIED_LLM_DEFAULT_PROVIDER
  ))

dotenv_key_allowed? = fn key ->
  Regex.match?(~r/\A[A-Z][A-Z0-9_]*\z/, key) and
    (MapSet.member?(dotenv_allowed_exact, key) or
       String.starts_with?(key, ["ARBOR_", "CONTACT_"]))
end

if File.exists?(dotenv_path) do
  dotenv_path
  |> File.read!()
  |> String.split("\n", trim: true)
  |> Enum.reject(&(String.starts_with?(&1, "#") or &1 == ""))
  |> Enum.each(fn line ->
    case String.split(line, "=", parts: 2) do
      [key, value] ->
        key = key |> String.trim() |> String.replace_leading("export ", "")
        value = value |> String.trim() |> String.trim("\"") |> String.trim("'")
        # Only set if not already in environment (env vars take precedence)
        if dotenv_key_allowed?.(key) and is_nil(System.get_env(key)),
          do: System.put_env(key, value)

      _ ->
        :skip
    end
  end)
end

# Optional dev features. Tracked defaults describe a fresh single-node install
# that has one LLM provider chosen by `mix arbor.doctor`. Homelab and multi-node
# setups opt in from `.env` (loaded above); see `.env.example`.
dev_switch = fn name, default ->
  case System.get_env(name) do
    unset when unset in [nil, ""] ->
      default

    enabled when enabled in ["1", "true"] ->
      true

    disabled when disabled in ["0", "false"] ->
      false

    other ->
      raise ArgumentError,
            "#{name} must be true or false (also accepts 1 or 0), got: #{inspect(other)}"
  end
end

# Persistence — adapter selected by ARBOR_DB env var
# Default: SQLite (zero-config). Set ARBOR_DB=postgres for PostgreSQL.
# ARBOR_DB_NAME / ARBOR_SQLITE_PATH select an isolated development database.
if System.get_env("ARBOR_DB") == "postgres" do
  # PostgreSQL
  config :arbor_persistence_host, Arbor.Persistence.Repo,
    database: System.get_env("ARBOR_DB_NAME", "arbor_persistence_dev"),
    username: System.get_env("DB_USER", "arbor_dev"),
    password: System.get_env("DB_PASS", ""),
    hostname: "localhost",
    pool_size: 10,
    log: false,
    types: Arbor.Persistence.PostgrexTypes

  config :arbor_persistence_host,
    repo_adapter: Ecto.Adapters.Postgres,
    start_repo: true,
    stores: []

  config :arbor_scheduler, Oban,
    engine: Oban.Engines.Basic,
    notifier: Oban.Notifiers.Postgres

  config :arbor_memory,
    persistence_backend: Arbor.Persistence.QueryableStore.Postgres,
    embedding_dedup_enabled: true
else
  # SQLite — zero-config default
  config :arbor_persistence_host,
    repo_adapter: Ecto.Adapters.SQLite3,
    start_repo: true,
    stores: []

  config :arbor_scheduler, Oban,
    engine: Oban.Engines.Lite,
    notifier: Oban.Notifiers.PG

  config :arbor_persistence_host, Arbor.Persistence.Repo,
    database:
      System.get_env("ARBOR_SQLITE_PATH", Path.expand("~/.arbor/arbor_dev.db"))
      |> Path.expand(),
    busy_timeout: 5_000,
    # Match the Postgres branch above. Without this every query is logged at
    # :debug, which floods `~/.arbor/logs/arbor-dev.log` (15k lines in the
    # first three minutes of a fresh install) and, because `mix arbor.*` tasks
    # RPC into the server, echoes raw SQL onto the operator's terminal.
    log: false,
    journal_mode: :wal,
    cache_size: -64_000,
    temp_store: :memory,
    custom_pragmas: [recursive_triggers: true]

  config :arbor_memory,
    persistence_backend: Arbor.Persistence.QueryableStore.Postgres,
    embedding_backend: :dual,
    embedding_dedup_enabled: false
end

# Maintenance archives use a synchronously confirmed crash-durable EventLog.
# The graph outbox refuses to acknowledge against weaker or unknown targets.
config :arbor_memory,
  maintenance_archive_target: [
    name: :memory_events_durable,
    backend: Arbor.Persistence.EventLog.Ecto,
    opts: [repo: Arbor.Persistence.Repo]
  ],
  # VP-05D2C3I1A — durable mutation admission (QueryableStore Record authority)
  mutation_admission_backend: Arbor.Persistence.QueryableStore.Postgres,
  mutation_admission_backend_opts: [repo: Arbor.Persistence.Repo]

# Local-dev dashboard: no OIDC required for viewing. The stable operator
# identity is unproven; external-agent registration requires a real session.
# Auto-save private keys only here after authorized registration.
config :arbor_dashboard,
  local_dev_operator: true,
  auto_save_external_agent_keys: true

# Dashboard — local dev server on port 4001
# LiveView debug annotations for Tidewave AI integration
config :phoenix_live_view,
  debug_heex_annotations: true,
  debug_attributes: true

# Consensus: the Coordinator refuses proposals without an authorizer by
# default (fail closed; 2026-10-11 cross-library review F-016). Dev keeps the
# historical permissive behaviour explicitly — agent-facing proposal actions
# are already capability-gated at the Arbor.Actions facade
# (`arbor://consensus/propose`). Remove this line to require
# `Arbor.Consensus.Authorizers.CapabilityAuthorizer` for in-VM callers too.
config :arbor_consensus, require_authorizer: false

# Security (2026-10-11 cross-library review F-001): bind the operator UI to
# loopback. The dashboard has no authentication in the dev profile (every
# request becomes `human_dashboard`), so an unbound listener exposes every
# agent's memory, goals and proposal review to the LAN. Override with
# ARBOR_DASHBOARD_BIND_IP in runtime.exs when you really want LAN access.
# Loopback does not keep web pages out, so runtime.exs also limits the Host, and
# a LiveView socket must come from a page of the address it connects to.
config :arbor_dashboard, Arbor.Dashboard.Endpoint,
  http: [ip: {127, 0, 0, 1}, port: 4001],
  secret_key_base: String.duplicate("arbor_dashboard_dev_secret_", 4),
  debug_errors: true,
  code_reloader: false,
  check_origin: :conn,
  server: true

# Actions — use Postgres backends for durable job tracking (both adapters use the same Ecto queries)
config :arbor_actions, :persistence,
  queryable_store_backend: Arbor.Persistence.QueryableStore.Postgres,
  event_log_backend: Arbor.Persistence.EventLog.Postgres

# Durable interaction terminals use the same SQL record store. Despite the
# backend's historical name, it supports both configured Ecto adapters.
config :arbor_comms, :durable_interaction_store,
  backend: Arbor.Persistence.QueryableStore.Postgres,
  namespace: :durable_interactions,
  opts: [repo: Arbor.Persistence.Repo]

# Coding-run lifecycle and Engine checkpoints must survive the same node restart
# as durable interactions or a waiting checkpoint cannot be resumed.
config :arbor_orchestrator, :run_journal,
  backend: Arbor.Persistence.QueryableStore.Postgres,
  store_name: :arbor_pipeline_run_lifecycle,
  backend_opts: [repo: Arbor.Persistence.Repo],
  start_store: false,
  durability_class: :node_restart

config :arbor_orchestrator, :engine_checkpoints,
  store: Arbor.Persistence.QueryableStore.Postgres,
  store_name: :arbor_orchestrator_checkpoints,
  store_opts: [repo: Arbor.Persistence.Repo],
  start_store: false,
  store_child_opts: [],
  durability_class: :node_restart

# Agent — auto-start infrastructure agents on boot.
#
# DISABLED 2026-06-22: the at-boot diagnostician seed was broken — its identity
# never registered in Arbor.Agent.Registry (so `find_agent`/`stop_agent` can't
# see it), yet its orphaned BranchSupervisor heartbeat kept firing the
# `arbor://orchestrator/execute` authorization gate every ~30s. Each beat
# escalated via the InteractionRouter, flooding the operator's Signal with
# thousands of orphaned approval requests. The trust profile is NOT the lever
# (effective_mode :auto / :veteran tier did not stop it — the break is the
# bootstrap path, not trust).
#
# Re-enable only after migrating the diagnostician to the STANDARD agent
# lifecycle (Lifecycle.create/start + auto_start flag on its persisted profile)
# instead of this at-boot seed, so it gets a registered identity + a real trust
# profile like every other agent. Tracked in
# `.arbor/roadmap/0-inbox/diagnostician-bootstrap-migration.md`.
config :arbor_agent, :auto_start_agents, []

# Original seed, preserved for the migration:
#   %{
#     display_name: "diagnostician",
#     module: Arbor.Agent.APIAgent,
#     template: "diagnostician",
#     model_config: %{
#       id: "openai/gpt-oss-120b:free",
#       provider: :openrouter,
#       backend: :api
#     },
#     start_host: true
#   }

# Security — all features enabled in dev.
# Tests disable what they need; dev should match prod behavior.
config :arbor_capabilities,
  authority_state_root: Path.expand("../.arbor/security", __DIR__),
  identity_verification: true,
  capability_signing_required: true,
  # M3 review fix (2026-06-09): match prod (prod.exs already sets this).
  # Without it, identity-registry unavailability / unknown-principal fails
  # OPEN in dev — and the agent host runs dev. Verified safe before flipping:
  # on the running server, unregistered string principals (e.g. "system")
  # are already denied for lack of capabilities, and every working flow uses
  # a registered crypto agent (status :active), so strict mode changes the
  # denial *reason* for unregistered principals, not the outcome.
  strict_identity_mode: true,
  policy_enforcer_enabled: true,
  approval_guard_enabled: true,
  uri_registry_enforcement: true,
  consensus_escalation_enabled: true,
  # HITL Router Phase 1b validation: route approvals via InteractionRouter
  # rather than the legacy ConsensusManager.escalate path. The router targets
  # the dashboard interaction channel and falls back to "queued"
  # when no channel is reachable, so the agent still gets a non-blocking
  # request_id back.
  use_interaction_router_for_approval: true

# OIDC — Human identity authentication for CLI and orchestration.
# Uncomment and configure for your OIDC provider (Zitadel, Google, GitHub, etc.)
# config :arbor_capabilities, :oidc,
#   device_flow: %{
#     issuer: "https://your-provider.example.com",
#     client_id: "your-client-id",
#     scopes: ["openid", "email", "profile"]
#   },
#   providers: [
#     %{
#       issuer: "https://your-provider.example.com",
#       client_id: "your-client-id",
#       client_secret: "your-client-secret",
#       scopes: ["openid", "email", "profile"]
#     }
#   ]

# Signals — allow OpenAuthorizer in dev (production requires CapabilityAuthorizer)
config :arbor_signals, allow_open_authorizer: true

# Monitor — short suppression window for demo (30 seconds instead of 30 minutes)
config :arbor_kernel, monitor: [suppression_window_ms: :timer.seconds(30)]

# Gateway — dev API key for local MCP access. Arbor.Gateway.CommittedDevKey
# refuses this literal unless MIX_ENV is dev and the gateway binds loopback.
config :arbor_gateway, api_key: "arbor-dev-key"

# ACP Pool — allow more concurrent Claude CLI sessions in dev
config :arbor_ai, :acp_pool_config,
  default_max: 10,
  providers: %{
    claude: %{max: 10, idle_timeout_ms: 300_000},
    gemini: %{max: 3, idle_timeout_ms: 300_000}
  }

# Egress gate — ENABLED (2026-06-14, after dark observation + live validation).
# See `.arbor/decisions/2026-06-14-uri-addressing-vs-security-classification.md`.
# Live data: normal agent egress = external_provider / taint=nil; idle heartbeats
# don't egress. Default-allow posture lets normal cloud egress flow — the
# always-on taint conjunct (untrusted/hostile -> external = block) and per-agent
# egress_modes (:block/:ask) are the active protections.
config :arbor_capabilities, egress_gate_enforcing: true
config :arbor_trust, default_egress_modes: %{external_provider: :allow}

# DEV ONLY. Permits `mix arbor.user.init` to mint a human identity from local
# claims instead of an authenticated OIDC login — a deliberate carve-out from
# the `:oidc_proof_required` rule that `Identity.Registry.register/2` enforces.
# Production expects a working OIDC provider and must NEVER set this; the
# facade additionally refuses whenever any OIDC provider is configured.
config :arbor_capabilities, allow_local_human_identity: true
# DEV ONLY. Permits egress to the keyless OpenCode Zen free endpoint
# (`opencode.ai`). Production must not set this; operators who want the
# free tier there set it explicitly. Default is false — zero-config is
# not zero-policy.
config :arbor_capabilities, allow_opencode_zen_egress: true
# To also gate homelab/LAN egress: config :arbor_capabilities, gate_on_premises_egress: true

# SpawnWorker capability intersection fails CLOSED by default — if a parent's permissions
# can't be established (no trust profile / trust unavailable / error), a spawned worker is
# DENIED rather than granted everything requested (it must never exceed the parent). Accept
# the risk (e.g. profile-less dev agents) by opting into the old fail-OPEN behavior:
# config :arbor_actions, spawn_worker_fail_open: true

# Worker default model: unset, so spawned workers use the system default
# (ARBOR_DEFAULT_PROVIDER / ARBOR_DEFAULT_MODEL from `mix arbor.doctor`). Workers
# run bounded sub-tasks, so a rate-limited free tier can return empty reports;
# pin a reliable worker model with ARBOR_WORKER_PROVIDER + ARBOR_WORKER_MODEL
# (read in runtime.exs).

# Slow LOCAL coordinators orchestrating nested workers exceed the 5-min default turn timeout
# (gemma-4-31b timed out). 15 min gives agentic local turns room; still a safety net.
config :arbor_orchestrator, turn_timeout_ms: 900_000

# Structured coding tasks accept repository input only within this explicit
# root. `runtime.exs` creates a project-scoped temporary worktree root in dev,
# keeping generated worktrees outside this checkout. Prod deliberately has no
# implicit root configuration.
arbor_source_root = Path.expand("..", __DIR__)

config :arbor_orchestrator, coding_repo_roots: [arbor_source_root]

# Instruction files (AGENTS.md / CLAUDE.md / skills) are trusted only from
# configured roots plus the agent config dir. In dev, the checkout is an
# approved root so coding templates that opt into project context still load
# this repository's conventions. Prod keeps the default empty list.
config :arbor_kernel, common: [instruction_trusted_roots: [arbor_source_root]]

# Project context (AGENTS.md/CLAUDE.md) is NOT enabled globally: a blanket dev
# override put the 31 KB developer handbook into every agent's prompt,
# conversationalists included (2026-08-25). Coding-related templates opt in via
# `metadata.project_context: "enabled"`. The skill catalog is on by default
# in config.exs.

# Pre-turn preprocessor (consolidated 2026-06-25 onto LM Studio +
# gemma-4-e4b-it-qat for the whole pipeline). Requires the model loaded in LM
# Studio at localhost:1234 and fails open if unreachable. Opt in with
# ARBOR_PREPROCESSOR=true. The boot-time model preflight follows the same
# switch: it probes every configured local preprocessor model, so without LM
# Studio it only logs "unreachable" warnings. prod stays off (config.exs) until
# a deliberate enable; test stays off to keep the suite fast. Per-stage
# model/provider lives in Arbor.Orchestrator.Config.@default_preprocessor — don't
# restate it here, only override specific keys if dev needs to differ.
preprocessor_enabled = dev_switch.("ARBOR_PREPROCESSOR", false)

config :arbor_orchestrator,
  preprocessor_enabled: preprocessor_enabled,
  preflight_models_on_start: preprocessor_enabled

# Multi-node / homelab cluster. Off by default for a single machine:
# - the Signals relay only forwards to peer nodes;
# - Cartographer's Scout re-detects hardware every 5 min (shelling out to
#   sysctl, system_profiler, nvidia-smi, ...) and ClusterKeeper redials known
#   nodes every 30 s. Its passive CapabilityRegistry still starts, and
#   hardware lookups fall back to on-demand detection.
# Opt in with ARBOR_CLUSTER=true.
cluster_enabled = dev_switch.("ARBOR_CLUSTER", false)

config :arbor_signals, relay_enabled: cluster_enabled

config :arbor_cartographer,
  scout_enabled: cluster_enabled,
  cluster_keeper_enabled: cluster_enabled

# The owner's daily scheduler pipelines (upstream dependency check + morning
# digest, 06:00–06:45 UTC; crontab in config.exs). Their reviewed `.caps.json`
# manifests are signed by the owner's issuer, so on any other install they
# fail closed every morning once the scheduler is provisioned. Opt in with
# ARBOR_DAILY_PIPELINES=true; otherwise keep only the job pruner.
unless dev_switch.("ARBOR_DAILY_PIPELINES", false) do
  config :arbor_scheduler, Oban, plugins: [Oban.Plugins.Pruner]
end

# Development installer substitute for P1A-2. Production samples the clock
# and receives these bytes from installer sys.config, not from this file.
boot_profile_fixture_dir =
  Path.expand("../packages/arbor_kernel/test/fixtures/extension_envelopes/v1", __DIR__)

config :arbor_kernel,
  kernel_runtime: [
    start_profile: :full,
    boot_profile: [
      manifest_bytes:
        File.read!(Path.join(boot_profile_fixture_dir, "boot_profile_manifest.json")),
      signature_bytes:
        File.read!(Path.join(boot_profile_fixture_dir, "boot_profile_signature.json")),
      trusted_signers: [
        %{
          "signer_id" => "installer.arbor",
          "key_id" => "37eb0623867f14c690e51a9e24c55fd98ae4b353a00cd3a37ec953330ddda395",
          "public_key" => "347f4f2c0221027fb01086e2d5b8ee0264ae43ddb99aea3dacf04ce0331f89b8"
        }
      ],
      expected_release_id: "arbor.platform.release.1",
      expected_profile_id: "safe_recovery",
      expected_revocation_input_id: "revocation.platform.1",
      expected_payload_digests: [
        %{
          "id" => "payload.kernel",
          "sha256" => "1111111111111111111111111111111111111111111111111111111111111111"
        },
        %{
          "id" => "payload.kernel_runtime",
          "sha256" => "2222222222222222222222222222222222222222222222222222222222222222"
        }
      ],
      min_boot_epoch: 1,
      revoked_signer_key_ids: [],
      revoked_platform_key_ids: []
    ]
  ]

import_config "provider_route_profile.exs"

# Dev only: long-running MCP tool calls (a 13-seat council_consult takes
# minutes) may complete instead of dying at the 45 s production bound. The
# durable fix is an asynchronous council_consult (friction log, 2026-08-29).
config :arbor_gateway, mcp_handler_call_timeout_ms: 600_000

# SQL package compile-time state follows the selected host Repo adapter.
config :arbor_persistence_sql,
       :repo_adapter,
       if(System.get_env("ARBOR_DB") == "postgres",
         do: Ecto.Adapters.Postgres,
         else: Ecto.Adapters.SQLite3
       )
