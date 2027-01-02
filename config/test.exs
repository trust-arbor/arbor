import Config

config :arbor_kernel_runtime, expose_test_fixtures: true
config :arbor_registry, expose_test_fixtures: true
config :arbor_support, expose_test_fixtures: true
config :arbor_signals, expose_test_fixtures: true

config :arbor_capabilities,
  session_token_secret: "arbor-test-session-token-secret-32-bytes-minimum",
  # Test fixtures deliberately create arbitrary OIDC subjects. Production
  # defaults to provider subject/domain allowlists.
  oidc_registration_mode: :allow

# Load .env at compile time so ARBOR_DB is available for adapter selection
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

        if dotenv_key_allowed?.(key) and is_nil(System.get_env(key)),
          do: System.put_env(key, value)

      _ ->
        :skip
    end
  end)
end

config :logger, level: :warning

# Keep tests deterministic and offline. Jido 2.3 uses time_zone_info instead of
# tzdata; its updater otherwise downloads the IANA database. The tzdata line
# stays so a later reintroduction does not start that library's HTTP poller.
config :time_zone_info, update: :disabled
config :tzdata, :autoupdate, :disabled

# Don't start HTTP server or MCP client supervisor in tests
config :arbor_gateway, start_server: false, mcp_client_enabled: false

# Don't start Trust provider children (Store/Manager/etc.) in tests —
# tests use start_supervised! for what they need. PolicyHost is mandatory
# reference-monitor infrastructure and still starts. Keep the generated
# action-profile provider out of the default test snapshot; focused tests
# inject a mock and rebound the host.
config :arbor_trust,
  start_children: false,
  action_profile_provider: nil,
  # These policy mechanisms are Trust-owned; preserve the existing test defaults.
  policy_enforcer_enabled: false,
  approval_guard_enabled: false

config :arbor_capabilities,
  start_children: false,
  # Distributed state synchronization is exercised by its focused regression
  # suite. Other app tests start isolated security stores without a Signals bus.
  distributed_signals: false,
  # Disable file persistence in tests — everything in-memory only
  storage_backend: nil,
  # Tests that bypass Security.grant/1 create unsigned capabilities.
  capability_signing_required: false,
  # Most tests don't have crypto infrastructure.
  identity_verification: false,
  # Most tests don't register identities.
  strict_identity_mode: false,
  # Reflex infrastructure not started when start_children: false.
  reflex_checking_enabled: false,
  # URI registry enforcement needs the GenServer running.
  uri_registry_enforcement: false,
  # Egress gate stays DARK in tests — the egress gate tests toggle enforcing
  # per-test via Application.put_env. Explicit here so a future base-config
  # change can't silently enforce egress across the whole suite.
  egress_gate_enforcing: false,
  # Use ephemeral keypair in tests — no persistence side effects
  system_authority_mode: :ephemeral,
  # The Historian-owned adapter seals each event for audit tests that start the
  # live EventLog. Focused Events tests override this with a Security-owned
  # recording adapter.
  event_log_adapter: Arbor.Historian.Adapters.SecurityEventLog

config :arbor_kernel, common: [start_children: false]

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

config :arbor_kernel_runtime,
  boot_profile_clock_mfa: {Arbor.KernelRuntime.BootProfileBinding.Testing, :now, []}

config :arbor_persistence_host, start_children: false
config :arbor_ai, start_children: false

# Codex workers keep their settings in Arbor's folder. No suite may write there.
config :arbor_ai, codex_home: Path.join(System.tmp_dir!(), "arbor_test_codex_home")

# Default LLM provider and model for :llm tagged tests.
# Uses a free model to avoid costs in CI. Individual tests can override.
# Set UNIFIED_LLM_DEFAULT_PROVIDER / UNIFIED_LLM_DEFAULT_MODEL env vars to change.
config :arbor_ai,
  default_provider:
    (System.get_env("UNIFIED_LLM_DEFAULT_PROVIDER") || "openrouter") |> String.to_atom(),
  default_model: System.get_env("UNIFIED_LLM_DEFAULT_MODEL") || "openai/gpt-oss-120b:free"

# Hermetic default provider NAME for the gating lane. This is a name only —
# no api_key, no base_url — so `Arbor.LLM.Client.from_env/1` can CONSTRUCT a
# client when UNIFIED_LLM_DEFAULT_PROVIDER is unset. Tests that mock the LLM
# dispatch then run without any network. Tests that make a real call are
# tagged :llm and run in the non-gating LLM lane.
config :arbor_llm,
  default_provider: System.get_env("UNIFIED_LLM_DEFAULT_PROVIDER") || "openrouter",
  tool_invocation_auditor: :disabled

# Paid model calls wait for a budget. The suites have one: they call fakes, and a
# test tagged :llm is meant to reach a provider. Dev and prod must not have one
# here: there the operator sets it.
config :arbor_llm, Arbor.LLM.Plugs.Usage,
  default_max_cost_usd: 1_000.0,
  unidentified_max_cost_usd: 1_000.0

config :arbor_consensus, start_children: false
# The Coordinator's code default is now fail-closed (`require_authorizer: true`,
# 2026-10-11 cross-library review F-016). Tests that exercise the deny branch
# flip this explicitly; everything else keeps the historical permissive setup.
config :arbor_consensus, require_authorizer: false
config :arbor_memory, start_children: false
config :arbor_shell, start_children: false
config :arbor_sandbox, start_children: false

# ---------------------------------------------------------------------------
# Centralize path-specific LLM model config on UNIFIED_LLM_DEFAULT_MODEL.
#
# The non-gating :llm lane points UNIFIED_LLM_DEFAULT_MODEL at a local Ollama
# model (e.g. gemma4:e4b). Only :arbor_ai default_model honored that env var
# previously; these path-specific keys stayed hardcoded to OpenRouter/Anthropic
# models (and providers) and thus 404'd against the local Ollama backend.
#
# When UNIFIED_LLM_DEFAULT_MODEL is set we override each model AND its provider
# to a plain Ollama model id / :ollama. When it is unset, every fallback is the
# CURRENT config.exs value, so the gating/dev lane behavior is unchanged.
unified_llm_model = System.get_env("UNIFIED_LLM_DEFAULT_MODEL")

# arbor_agent: heartbeat + idle-heartbeat + context summarizer.
# Providers MUST also flip to :ollama — Arbor.Agent.LLMDefaults / ContextSummarizer
# resolve heartbeat_provider/summarizer_provider from these keys first, so leaving
# them at :openrouter/:anthropic would route the Ollama model id to the wrong host.
config :arbor_agent,
  start_children: false,
  profile_storage_backend: nil,
  bootstrap_enabled: false,
  heartbeat_model: unified_llm_model || "openai/gpt-oss-20b:free",
  idle_heartbeat_model: unified_llm_model || "openai/gpt-oss-20b:free",
  heartbeat_provider: if(unified_llm_model, do: :ollama, else: :openrouter),
  summarizer_model: unified_llm_model || "claude-haiku",
  summarizer_provider: if(unified_llm_model, do: :ollama, else: :anthropic)

# arbor_memory: default_model. NOTE: no code path currently reads
# :arbor_memory/:default_model (verified — it is inert today), but we override it
# from the env var for consistency so any future reader resolves to the local
# Ollama model. Fallback is the current config.exs value.
config :arbor_memory,
  default_model: unified_llm_model || "anthropic:claude-sonnet-4-5-20250514"

config :arbor_historian, start_children: false
config :arbor_dashboard, start_children: false
config :arbor_multimedia, start_children: false
config :arbor_dashboard, local_dev_operator: true
config :arbor_dashboard, auto_save_external_agent_keys: false

config :arbor_kernel,
  monitor: [
    start_children: false,
    signal_emission_enabled: false,
    suppression_window_ms: :timer.seconds(5)
  ]

# Don't start the dashboard HTTP server in tests
config :arbor_dashboard, Arbor.Dashboard.Endpoint,
  http: [port: 4002],
  server: false,
  secret_key_base: String.duplicate("test_secret_", 8)

# Disable checkpoint integration in tests (module may not be available).
# Use OpenAuthorizer — tests don't have the security kernel running.
config :arbor_signals,
  start_children: false,
  checkpoint_module: nil,
  checkpoint_store: nil,
  authorizer: Arbor.Signals.Adapters.OpenAuthorizer,
  allow_open_authorizer: true

# Database tests require a database
# Run: mix ecto.create -r Arbor.Persistence.Repo
# Run: mix ecto.migrate -r Arbor.Persistence.Repo
# Then: mix test --include database
# Don't start Signal poller or message handler in tests
config :arbor_comms, :signal, enabled: false
config :arbor_comms, :limitless, enabled: false
config :arbor_comms, :email, enabled: false
config :arbor_comms, :handler, enabled: false

# Focused durability tests inject private node-restart backends. Ordinary tests
# must never hydrate or mutate the development interaction journal.
config :arbor_comms, :durable_interaction_store, backend: nil

# Test database — adapter-aware
# Note: The Ecto SQLite3 adapter does not support async tests
# when used with Ecto.Adapters.SQL.Sandbox
if System.get_env("ARBOR_DB") == "postgres" do
  config :arbor_scheduler, Oban,
    engine: Oban.Engines.Basic,
    notifier: Oban.Notifiers.Postgres

  config :arbor_persistence_host,
    repo_adapter: Ecto.Adapters.Postgres

  config :arbor_persistence_host, Arbor.Persistence.Repo,
    database: "arbor_persistence_test",
    username: "arbor_dev",
    hostname: "localhost",
    pool: Ecto.Adapters.SQL.Sandbox,
    types: Arbor.Persistence.PostgrexTypes
else
  config :arbor_scheduler, Oban,
    engine: Oban.Engines.Lite,
    notifier: Oban.Notifiers.PG

  config :arbor_persistence_host,
    repo_adapter: Ecto.Adapters.SQLite3

  config :arbor_persistence_host, Arbor.Persistence.Repo,
    database:
      (case System.get_env("ARBOR_SQLITE_PATH") do
         path when is_binary(path) and path != "" -> Path.expand(path)
         _ -> Path.expand("~/.arbor/arbor_test.db")
       end),
    pool: Ecto.Adapters.SQL.Sandbox,
    busy_timeout: 5_000,
    journal_mode: :wal,
    custom_pragmas: [recursive_triggers: true]
end

# Memory tests use ETS by default (no database required)
config :arbor_memory,
  embedding_backend: :ets,
  persistence_backend: nil,
  auto_embed: false,
  # Don't reach the live Arbor.AI embedding backend (Ollama) in the hermetic test
  # lane (see embedding_service_available? in knowledge_graph[/graph_search] +
  # context_window/compression). Tests use synthetic embeddings via
  # Embedding.store/search; the live embed path is :llm-lane territory. Reaching
  # Ollama here caused flaky Finch pool-exhaustion timeouts (KnowledgeGraphTest).
  embedding_service_enabled: false

# pgvector tests (requires postgres + pgvector extension). Keep the vector
# store fail-closed in the hermetic suite so Index start rehydration does not
# touch the shared test database. Dual/pgvector files configure Ecto locally.
config :arbor_persistence_host,
  embedding_dimension: 768,
  vector_store_backend: Arbor.Persistence.VectorStore.Unsupported

# P0-1: Keep permissive taint in tests — existing tests don't set taint context
config :arbor_actions, default_taint_policy: :permissive

# Never open the production ~/.arbor/workspace_retention journal under tests.
# The application-owned WorkspaceLeaseRegistry starts with retention_journal:
# :disabled; restart durability suites inject private temp-backed stores only.
config :arbor_actions, workspace_retention_journal_enabled: false

# Use hash-based test embeddings when no real providers are available
config :arbor_ai, embedding_test_fallback: true

# Don't probe local LLM servers (LM Studio, Ollama) during tests by
# default. But when ARBOR_OLLAMA_BASE_URL is set (homelab / CI with a
# reachable Ollama), enable discovery so :llm-tagged tests that route at
# `provider: :ollama` actually reach the server instead of falling back
# to the non-LLM path. runtime.exs points the ollama base_url at that
# endpoint; the HTTP probe in Client.from_env then registers the adapter.
config :arbor_llm,
  discover_local_providers: System.get_env("ARBOR_OLLAMA_BASE_URL") not in [nil, ""]

# Don't run the model-availability preflight at startup during tests (it would
# poke LM Studio / Ollama). The Preflight module is still unit-tested directly.
config :arbor_orchestrator, preflight_models_on_start: false

# Keep mandatory middleware explicit in tests; Chain also defaults this on when
# the env key is absent.
config :arbor_orchestrator, mandatory_middleware: true

# arbor_scheduler — disable real Oban supervision in tests. Tests use
# Oban.Testing to assert enqueueing without touching the DB or running
# workers; tests that need a live Oban supervisor start their own.
config :arbor_scheduler, start_children: false

config :arbor_scheduler, Oban,
  repo: Arbor.Persistence.Repo,
  testing: :manual,
  queues: false,
  plugins: false

# SQL package compile-time state follows the selected host Repo adapter.
config :arbor_persistence_sql,
       :repo_adapter,
       if(System.get_env("ARBOR_DB") == "postgres",
         do: Ecto.Adapters.Postgres,
         else: Ecto.Adapters.SQLite3
       )
