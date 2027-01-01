import Config

# Load .env file if present (dev/prod — test config disables channels)
# M2: In production, use fixed trusted path to prevent CWD-based .env injection.
# In dev/test, CWD .env is still allowed for convenience.
dotenv_path =
  if config_env() == :prod do
    System.get_env("ARBOR_ENV_PATH") ||
      Path.expand("~/.arbor/.env")
  else
    Path.join(File.cwd!(), ".env")
  end

# Keep synchronized with Mix.Tasks.Arbor.Helpers.dotenv_key_allowed?/1. Runtime
# config executes before applications start, so the admission policy stays
# self-contained here rather than calling application code.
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
  if config_env() != :prod and dotenv_path == Path.join(File.cwd!(), ".env") do
    IO.puts("[arbor] Loading .env from CWD: #{dotenv_path} (dev/test only)")
  end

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

if session_token_secret = System.get_env("ARBOR_SESSION_TOKEN_SECRET") do
  if session_token_secret != "" do
    config :arbor_capabilities, session_token_secret: session_token_secret
  end
end

# These service principals must have stored signing keys and their exact
# mutation capabilities provisioned by the operator before they are used.
if config_env() != :test do
  for {env, app, key} <- [
        {"ARBOR_ACTIVATION_FAILURE_PRINCIPAL_ID", :arbor_agent, :activation_failure_principal_id},
        {"ARBOR_LEASE_GRANT_PRINCIPAL_ID", :arbor_agent, :lease_grant_principal_id},
        {"ARBOR_VOICE_EGRESS_GRANT_PRINCIPAL_ID", :arbor_voice, :egress_grant_principal_id}
      ] do
    case System.get_env(env) do
      nil ->
        :ok

      principal when is_binary(principal) ->
        if Regex.match?(~r/\Aagent_[0-9a-f]{64}\z/, principal) do
          config app, key, principal
        else
          raise "#{env} must be a canonical agent ID"
        end
    end
  end
end

# Native audio is an explicit host opt-in while physical qualification is pending.
# Selecting the driver never enumerates devices or asks for microphone access.
# Tests use their own injected drivers and ignore ambient host preferences.
if config_env() != :test do
  case System.get_env("ARBOR_AUDIO_DRIVER") do
    nil ->
      :ok

    "unavailable" ->
      config :arbor_multimedia, :driver, Arbor.Multimedia.Driver.Unavailable

    "native" ->
      config :arbor_multimedia, :driver, Arbor.Multimedia.Driver.Native
      config :arbor_dashboard, :local_voice_controls, true

      # A real voice turn needs durable allowance accounting as well as device
      # access. This adapter uses the canonical Repo for either supported SQL
      # database; it attests linearizable CAS and node-restart durability.
      config :arbor_voice,
        budget_backend: Arbor.Persistence.QueryableStore.Postgres,
        budget_backend_opts: [repo: Arbor.Persistence.Repo]

    _ ->
      raise "ARBOR_AUDIO_DRIVER must be native or unavailable"
  end
end

# Host-selected evidence is deployment policy. An invalid present setting must
# never silently restore exploratory execution. Tests ignore ambient policy.
if config_env() != :test do
  case System.get_env("ARBOR_SECURITY_QUALIFICATION_PROFILES") do
    nil ->
      :ok

    encoded ->
      valid_source = fn {source, value} ->
        source in ["turn", "heartbeat"] and is_map(value) and
          Map.keys(value) == ["run_id"] and is_binary(value["run_id"]) and
          byte_size(value["run_id"]) in 1..256 and
          Regex.match?(~r/\A[A-Za-z0-9_-]+\z/, value["run_id"])
      end

      with true <- byte_size(encoded) in 1..65_536,
           {:ok, profiles} when is_map(profiles) <- JSON.decode(encoded),
           true <- map_size(profiles) <= 128,
           true <-
             Enum.all?(profiles, fn {principal, sources} ->
               Regex.match?(~r/\Aagent_[0-9a-f]{64}\z/, principal) and is_map(sources) and
                 map_size(sources) <= 2 and Enum.all?(sources, valid_source)
             end) do
        selected =
          Map.new(profiles, fn {principal, sources} ->
            {principal,
             Map.new(sources, fn
               {"turn", %{"run_id" => id}} -> {:turn, %{run_id: id}}
               {"heartbeat", %{"run_id" => id}} -> {:heartbeat, %{run_id: id}}
             end)}
          end)

        config :arbor_orchestrator, :security_qualification_profiles, selected
      else
        _ -> raise ArgumentError, "invalid ARBOR_SECURITY_QUALIFICATION_PROFILES"
      end
  end
end

# ============================================================================
# Private conversation memory (explicit operator opt-in, dev/prod only)
# ============================================================================
# The Session still admits the exact endpoint, loopback transport, model shape
# and stock embedding pipeline. This bridge does not confer endpoint trust.
# Tests ignore this surface, including values loaded by the existing dotenv
# loader. An unset flag emits no setting, preserving application configuration.
if config_env() != :test do
  case System.get_env("ARBOR_PRIVATE_MEMORY_ENABLED") do
    nil ->
      :ok

    "false" ->
      config :arbor_orchestrator, :private_conversation_memory, false

    "true" ->
      private_memory_provider =
        case System.get_env("ARBOR_PRIVATE_MEMORY_PROVIDER") do
          "ollama" -> :ollama
          "lm_studio" -> :lm_studio
          _ -> raise "ARBOR_PRIVATE_MEMORY_PROVIDER must be ollama or lm_studio"
        end

      private_memory_label = fn name, max_bytes ->
        value = System.get_env(name)

        if is_binary(value) and byte_size(value) in 1..max_bytes and String.valid?(value) and
             String.trim(value) == value do
          value
        else
          raise "#{name} must be a nonempty UTF-8 value without surrounding whitespace (at most #{max_bytes} bytes)"
        end
      end

      private_memory_model = private_memory_label.("ARBOR_PRIVATE_MEMORY_MODEL", 256)
      private_memory_base_url = private_memory_label.("ARBOR_PRIVATE_MEMORY_BASE_URL", 4_096)

      private_memory_timeout =
        case Integer.parse(System.get_env("ARBOR_PRIVATE_MEMORY_TIMEOUT_MS") || "10000") do
          {timeout, ""} when timeout in 1..30_000 -> timeout
          _ -> raise "ARBOR_PRIVATE_MEMORY_TIMEOUT_MS must be an integer between 1 and 30000"
        end

      config :arbor_orchestrator, :private_conversation_memory,
        enabled: true,
        provider: private_memory_provider,
        model: private_memory_model,
        base_url: private_memory_base_url,
        timeout_ms: private_memory_timeout

    _ ->
      raise "ARBOR_PRIVATE_MEMORY_ENABLED must be true or false"
  end
end

# ============================================================================
# Experimental hybrid memory search (explicit operator opt-in, dev/prod only)
# ============================================================================
# Persistent environment activation requires the strict selector. Programmatic
# application configuration remains unchanged when the flag is unset. Runtime
# Memory/LLM owners still validate endpoint trust, loopback, current capability,
# selector response and live composition; this loader confers none of them.
if config_env() != :test do
  case System.get_env("ARBOR_HYBRID_MEMORY_ENABLED") do
    nil ->
      :ok

    "false" ->
      config :arbor_memory, :hybrid_knowledge_search, false

    "true" ->
      hybrid_memory_provider =
        case System.get_env("ARBOR_HYBRID_MEMORY_PROVIDER") do
          provider when provider in ["ollama", "lm_studio"] -> provider
          _ -> raise "ARBOR_HYBRID_MEMORY_PROVIDER must be ollama or lm_studio"
        end

      hybrid_selector_provider =
        case System.get_env("ARBOR_HYBRID_MEMORY_SELECTOR_PROVIDER") do
          "lm_studio" -> "lm_studio"
          _ -> raise "ARBOR_HYBRID_MEMORY_SELECTOR_PROVIDER must be lm_studio"
        end

      hybrid_memory_label = fn name, max_bytes ->
        value = System.get_env(name)

        if is_binary(value) and byte_size(value) in 1..max_bytes and String.valid?(value) and
             String.trim(value) == value do
          value
        else
          raise "#{name} must be a nonempty UTF-8 value without surrounding whitespace (at most #{max_bytes} bytes)"
        end
      end

      hybrid_memory_integer = fn name, default, maximum ->
        value = System.get_env(name) || Integer.to_string(default)

        parsed = if byte_size(value) <= 12, do: Integer.parse(value), else: :error

        case parsed do
          {integer, ""} when integer >= 1 and integer <= maximum -> integer
          _ -> raise "#{name} must be an integer between 1 and #{maximum}"
        end
      end

      hybrid_memory_unit = fn name, default ->
        value = System.get_env(name) || default

        parsed =
          if byte_size(value) <= 64 do
            try do
              Float.parse(value)
            rescue
              ArgumentError -> :error
            end
          else
            :error
          end

        case parsed do
          {number, ""} when number >= 0 and number <= 1 -> number
          _ -> raise "#{name} must be a finite number between 0 and 1"
        end
      end

      config :arbor_memory, :hybrid_knowledge_search,
        enabled: true,
        provider: hybrid_memory_provider,
        model: hybrid_memory_label.("ARBOR_HYBRID_MEMORY_MODEL", 256),
        base_url: hybrid_memory_label.("ARBOR_HYBRID_MEMORY_BASE_URL", 4_096),
        timeout_ms: hybrid_memory_integer.("ARBOR_HYBRID_MEMORY_TIMEOUT_MS", 10_000, 30_000),
        min_cosine: hybrid_memory_unit.("ARBOR_HYBRID_MEMORY_MIN_COSINE", "0.7"),
        min_score: hybrid_memory_unit.("ARBOR_HYBRID_MEMORY_MIN_SCORE", "0.6"),
        semantic_weight: hybrid_memory_unit.("ARBOR_HYBRID_MEMORY_SEMANTIC_WEIGHT", "0.7"),
        selector: [
          provider: hybrid_selector_provider,
          model: hybrid_memory_label.("ARBOR_HYBRID_MEMORY_SELECTOR_MODEL", 256),
          base_url: hybrid_memory_label.("ARBOR_HYBRID_MEMORY_SELECTOR_BASE_URL", 4_096),
          timeout_ms:
            hybrid_memory_integer.("ARBOR_HYBRID_MEMORY_SELECTOR_TIMEOUT_MS", 20_000, 20_000),
          candidate_limit: hybrid_memory_integer.("ARBOR_HYBRID_MEMORY_CANDIDATE_LIMIT", 8, 8)
        ]

    _ ->
      raise "ARBOR_HYBRID_MEMORY_ENABLED must be true or false"
  end
end

# An explicit provider endpoint is separate from the hybrid route: selecting a
# search URL must not silently add it to the provider's trusted endpoints.
if config_env() != :test do
  case System.get_env("ARBOR_LM_STUDIO_BASE_URL") do
    nil ->
      :ok

    url when is_binary(url) and byte_size(url) in 1..4_096 ->
      if String.valid?(url) and String.trim(url) == url do
        config :arbor_llm, :lm_studio, base_url: url
      else
        raise "ARBOR_LM_STUDIO_BASE_URL must be a nonempty UTF-8 URL without surrounding whitespace (at most 4096 bytes)"
      end

    _ ->
      raise "ARBOR_LM_STUDIO_BASE_URL must be a nonempty UTF-8 URL without surrounding whitespace (at most 4096 bytes)"
  end
end

# ============================================================================
# Explicit security authority state root (dev/prod)
# ============================================================================
# Explicit absolute path only. Production durable boots require a configured
# root; development preserves its existing default when this is absent. Test
# VMs ignore the ambient setting. Never derive an override from cwd, ~, or
# ARBOR_DATA_DIR: worktree previews must name the existing authority directory,
# not silently select a second root. Migration remains a separate operator action.
if config_env() != :test do
  # Preserve the original runtime-user key and independent revocation ledger
  # defaults. Never capture the release builder's home in compiled config.
  config :arbor_capabilities,
    master_key_path: Path.join(System.user_home!(), ".arbor/security/master.key"),
    revocation_ledger_path:
      Path.join(System.user_home!(), ".arbor/security/capability_revocations.v1.json")

  case System.get_env("ARBOR_SECURITY_STATE_DIR") do
    dir when is_binary(dir) and dir != "" ->
      unless Path.type(dir) == :absolute do
        raise "ARBOR_SECURITY_STATE_DIR must be an absolute path"
      end

      config :arbor_capabilities, authority_state_root: dir

    _unset ->
      :ok
  end

  case System.get_env("ARBOR_SECURITY_REVOCATION_LEDGER_PATH") do
    path when is_binary(path) and path != "" ->
      unless Path.type(path) == :absolute do
        raise "ARBOR_SECURITY_REVOCATION_LEDGER_PATH must be an absolute path"
      end

      config :arbor_capabilities, revocation_ledger_path: path

    _unset ->
      :ok
  end
end

# ============================================================================
# Production persistence
# ============================================================================

if config_env() == :prod do
  database_backend = System.get_env("ARBOR_DB", "sqlite")

  runtime_adapter =
    case database_backend do
      "sqlite" -> Ecto.Adapters.SQLite3
      "postgres" -> Ecto.Adapters.Postgres
      other -> raise "unsupported production ARBOR_DB value: #{inspect(other)}"
    end

  compiled_adapter =
    Application.get_env(:arbor_persistence_host, :repo_adapter, Ecto.Adapters.SQLite3)

  if compiled_adapter != runtime_adapter do
    raise """
    ARBOR_DB=#{database_backend} does not match the compiled persistence adapter.
    Rebuild with ARBOR_DB=#{database_backend}.
    """
  end

  positive_integer = fn env_name, default ->
    value = System.get_env(env_name, Integer.to_string(default))

    case Integer.parse(value) do
      {integer, ""} when integer > 0 -> integer
      _ -> raise "#{env_name} must be a positive integer"
    end
  end

  pool_size = positive_integer.("ARBOR_DB_POOL_SIZE", 5)

  repo_config =
    case runtime_adapter do
      Ecto.Adapters.SQLite3 ->
        data_dir =
          System.get_env("ARBOR_DATA_DIR") ||
            Path.join(System.user_home!(), ".arbor")

        database =
          System.get_env("ARBOR_SQLITE_PATH") ||
            Path.join(data_dir, "arbor_prod.sqlite3")

        database = Path.expand(database)
        File.mkdir_p!(Path.dirname(database))

        [
          database: database,
          pool_size: pool_size,
          busy_timeout: positive_integer.("ARBOR_SQLITE_BUSY_TIMEOUT_MS", 5_000),
          journal_mode: :wal,
          cache_size: -64_000,
          temp_store: :memory
        ]

      Ecto.Adapters.Postgres ->
        connection =
          case System.get_env("DATABASE_URL") do
            url when is_binary(url) and url != "" ->
              [url: url]

            _ ->
              [
                database: System.fetch_env!("ARBOR_DB_NAME"),
                username: System.fetch_env!("DB_USER"),
                password: System.fetch_env!("DB_PASS"),
                hostname: System.get_env("DB_HOST", "localhost"),
                port: positive_integer.("DB_PORT", 5432)
              ]
          end

        connection ++
          [
            pool_size: pool_size,
            types: Arbor.Persistence.PostgrexTypes,
            ssl: System.get_env("DB_SSL", "true") != "false"
          ]
    end

  config :arbor_persistence_host, Arbor.Persistence.Repo, repo_config
end

# Optional operator surface for the Apple Container runtime. Test VMs must not
# inherit the live operator journal through an ambient parent-process env.
#
# Resolve once at host boot (decision 13):
# 1. ARBOR_VALIDATION_RUNTIME_CONFIG_PATH (operator-owned, then root-owned)
# 2. else ARBOR_APPLE_CONTAINER_CONFIG_PATH (root-owned Apple document)
# 3. else $ARBOR_HOME/validation-runtime.json when that regular file exists
#    (ARBOR_HOME defaults to ~/.arbor; operator-owned). Absent default stays
#    unavailable. An invalid present file still raises.
# Config itself performs no HOME IO.
if config_env() != :test do
  # Store locator + pin family only. Kind is re-admitted from the document at
  # owner start via RuntimeConfigLoader.admit_kind/0 — never a bare atom key.
  apply_validation_runtime = fn path, pin_family, values ->
    shared = [
      validation_runtime_config_path: path,
      validation_runtime_pin_family: pin_family,
      linux_dependency_baseline: values.linux_dependency_baseline,
      apple_container_unit_journal_path: values.apple_container_unit_journal_path
    ]

    case values do
      %{kind: :oci, oci_image_policy: policy} ->
        config :arbor_shell, [oci_image_policy: policy] ++ shared

      %{kind: :apple, apple_container: apple, apple_container_image_policy: policy} ->
        config :arbor_shell,
               [apple_container: apple, apple_container_image_policy: policy] ++ shared

      _other ->
        raise "invalid validation-runtime configuration"
    end
  end

  validation_path = System.get_env("ARBOR_VALIDATION_RUNTIME_CONFIG_PATH")
  apple_path = System.get_env("ARBOR_APPLE_CONTAINER_CONFIG_PATH")

  cond do
    is_binary(validation_path) and validation_path != "" ->
      case Arbor.Shell.RuntimeConfigLoader.load_operator_owned(validation_path) do
        {:ok, values} ->
          apply_validation_runtime.(validation_path, :operator_owned, values)

        {:error, :config_file_untrusted} ->
          case Arbor.Shell.RuntimeConfigLoader.load(validation_path) do
            {:ok, values} ->
              apply_validation_runtime.(validation_path, :root_owned, values)

            {:error, reason} ->
              raise "invalid ARBOR_VALIDATION_RUNTIME_CONFIG_PATH configuration path=#{inspect(validation_path)} reason=#{inspect(reason)}"
          end

        {:error, reason} ->
          raise "invalid ARBOR_VALIDATION_RUNTIME_CONFIG_PATH configuration path=#{inspect(validation_path)} reason=#{inspect(reason)}"
      end

    is_binary(apple_path) and apple_path != "" ->
      case Arbor.Shell.RuntimeConfigLoader.load(apple_path) do
        {:ok, values} ->
          apply_validation_runtime.(apple_path, :root_owned, values)

        {:error, reason} ->
          raise "invalid ARBOR_APPLE_CONTAINER_CONFIG_PATH configuration path=#{inspect(apple_path)} reason=#{inspect(reason)}"
      end

    true ->
      arbor_home = System.get_env("ARBOR_HOME") || Path.expand("~/.arbor")
      default_path = Path.join(Path.expand(arbor_home), "validation-runtime.json")

      case File.lstat(default_path) do
        {:ok, %File.Stat{type: :regular}} ->
          case Arbor.Shell.RuntimeConfigLoader.load_operator_owned(default_path) do
            {:ok, values} ->
              apply_validation_runtime.(default_path, :operator_owned, values)

            {:error, reason} ->
              raise "invalid validation-runtime configuration path=#{inspect(default_path)} reason=#{inspect(reason)}"
          end

        {:error, :enoent} ->
          :ok

        {:ok, _stat} ->
          raise "invalid validation-runtime configuration path=#{inspect(default_path)} reason=:not_regular"

        {:error, reason} ->
          raise "invalid validation-runtime configuration path=#{inspect(default_path)} reason=#{inspect(reason)}"
      end
  end
end

# Development creates a project-scoped temporary root so generated worktrees
# stay outside the source checkout. Production has no workspace-scope default:
# absent or invalid settings are rejected by CodingTaskExecutor before it starts
# a coding pipeline.
if config_env() == :dev do
  dev_coding_worktree_root = Path.join(System.tmp_dir!(), "arbor-coding-worktrees")
  File.mkdir_p!(dev_coding_worktree_root)

  config :arbor_orchestrator, coding_worktree_roots: [dev_coding_worktree_root]
end

# A comma-separated value is intentionally kept as a list so Config can reject
# empty, relative, and filesystem-root entries consistently in every environment.
parse_coding_roots = fn env_name ->
  case System.get_env(env_name) do
    nil -> nil
    value -> value |> String.split(",", trim: true) |> Enum.map(&String.trim/1)
  end
end

if roots = parse_coding_roots.("ARBOR_CODING_REPO_ROOTS") do
  config :arbor_orchestrator, coding_repo_roots: roots
end

if roots = parse_coding_roots.("ARBOR_CODING_WORKTREE_ROOTS") do
  config :arbor_orchestrator, coding_worktree_roots: roots
end

# ============================================================================
# Dashboard secret key base (production)
# ============================================================================

# ---------------------------------------------------------------------------
# Listen ports (any environment)
# ---------------------------------------------------------------------------
#
# Both were effectively fixed: the gateway defaulted to 4000 with no env
# override, and dev.exs hard-coded the dashboard to 4001. Two Arbor instances on
# one machine therefore could not coexist — the second failed to bind, and
# `arbor.start` hung holding its lifecycle lock rather than reporting the
# conflict, so every retry said "already in progress".
#
# `DASHBOARD_PORT` already existed but only inside the prod block, and only to
# build `check_origin` — it never set the listen port. It is honoured as a
# fallback so existing prod setups keep working.
parse_port = fn name, raw, default ->
  case Integer.parse(raw || default) do
    {port, ""} when port > 0 and port < 65_536 -> port
    _ -> raise "#{name} must be an integer between 1 and 65535, got: #{inspect(raw)}"
  end
end

arbor_gateway_port =
  parse_port.("ARBOR_GATEWAY_PORT", System.get_env("ARBOR_GATEWAY_PORT"), "4000")

arbor_dashboard_port =
  parse_port.(
    "ARBOR_DASHBOARD_PORT",
    System.get_env("ARBOR_DASHBOARD_PORT") || System.get_env("DASHBOARD_PORT"),
    "4001"
  )

config :arbor_gateway, port: arbor_gateway_port

# Keyword lists deep-merge in config, so this sets the port without discarding
# the endpoint's other options (secret_key_base, check_origin, server, ...).
#
# Bind address: loopback unless ARBOR_DASHBOARD_BIND_IP names an interface
# (e.g. "0.0.0.0" or "10.42.42.6"). The dashboard has no authentication in the
# dev profile, so LAN exposure is an explicit operator decision, never the
# default (2026-10-11 cross-library review F-001). Opening it by host name
# rather than by address also takes ARBOR_DEV_ALLOWED_HOSTS, below.
arbor_dashboard_bind_ip =
  case System.get_env("ARBOR_DASHBOARD_BIND_IP") do
    nil ->
      {127, 0, 0, 1}

    raw ->
      case :inet.parse_address(String.to_charlist(String.trim(raw))) do
        {:ok, ip} -> ip
        {:error, _} -> raise "ARBOR_DASHBOARD_BIND_IP must be an IP address, got: #{inspect(raw)}"
      end
  end

config :arbor_dashboard, Arbor.Dashboard.Endpoint,
  http: [ip: arbor_dashboard_bind_ip, port: arbor_dashboard_port]

if config_env() == :prod do
  secret_key_base =
    System.get_env("SECRET_KEY_BASE") ||
      raise """
      environment variable SECRET_KEY_BASE is missing.
      You can generate one by calling: mix phx.gen.secret
      """

  config :arbor_dashboard, Arbor.Dashboard.Endpoint, secret_key_base: secret_key_base

  # M2: production defaults to strict taint enforcement. Externally influenced
  # action parameters (LLM output, persisted records, external HTTP) carry
  # taint metadata; in :audit_only mode violations log but execute anyway,
  # which means the audit trail tells you what already happened rather than
  # blocking it. config.exs keeps :audit_only as the dev default for
  # observability during migration; runtime.exs flips prod to :strict so the
  # enforcement actually fires.
  config :arbor_actions, default_taint_policy: :strict

  # M14: Enforce check_origin in production
  dashboard_host = System.get_env("DASHBOARD_HOST") || "localhost"
  dashboard_port = to_string(arbor_dashboard_port)

  config :arbor_dashboard, Arbor.Dashboard.Endpoint,
    check_origin: [
      "https://#{dashboard_host}",
      "http://#{dashboard_host}:#{dashboard_port}"
    ]

  # H5: Require dashboard auth in production
  config :arbor_dashboard, require_auth: true
else
  # No login is required here, so whoever reaches the dashboard is its operator,
  # and a web page can reach a loopback listener by pointing its own host name at
  # 127.0.0.1 (DNS rebinding). Arbor.Web.LoopbackHost therefore serves only
  # localhost, IP addresses and the names listed in ARBOR_DEV_ALLOWED_HOSTS, and
  # `:conn` accepts a LiveView socket only from a page of the scheme, host and
  # port it connects to. ARBOR_DEV_ALLOW_ANY_HOST=1 turns both off; a dev
  # dashboard behind an HTTPS proxy needs that, because the schemes differ.
  dev_allow_any_host = System.get_env("ARBOR_DEV_ALLOW_ANY_HOST") in ["1", "true"]

  dev_allowed_hosts =
    (System.get_env("ARBOR_DEV_ALLOWED_HOSTS") || "")
    |> String.split(",")
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))

  config :arbor_web,
    dev_allow_any_host: dev_allow_any_host,
    dev_allowed_hosts: dev_allowed_hosts

  config :arbor_dashboard, Arbor.Dashboard.Endpoint,
    check_origin: if(dev_allow_any_host, do: false, else: :conn)
end

# The dashboard cannot see a proxy that ends TLS in front of it, so behind HTTPS
# ARBOR_DASHBOARD_SECURE_COOKIE=1 has to say that the session cookie must never
# travel over plain HTTP. Plain-HTTP deployments are supported and a browser
# drops such a cookie there, which makes a login impossible: off unless set.
if System.get_env("ARBOR_DASHBOARD_SECURE_COOKIE") in ["1", "true"] do
  config :arbor_dashboard, Arbor.Dashboard.Endpoint, session_options: [secure: true]
end

# Dashboard auth credentials (any environment). A password alone is enough:
# Arbor.Dashboard.Auth then uses its default user name, "arbor".
dashboard_user = System.get_env("DASHBOARD_USER")
dashboard_pass = System.get_env("DASHBOARD_PASS")

if dashboard_pass do
  config :arbor_dashboard, auth_user: dashboard_user, auth_pass: dashboard_pass
end

# A comma-separated variable as a list, empty if it is unset.
env_list = fn name ->
  (System.get_env(name) || "")
  |> String.split(",", trim: true)
  |> Enum.map(&String.trim/1)
  |> Enum.reject(&(&1 == ""))
end

# Who may read the memory of every agent in the dashboard, by Arbor id
# ("human_..."). Without the list it takes a permission.
config :arbor_dashboard, :memory_readers, env_list.("ARBOR_DASHBOARD_MEMORY_READERS")

# ============================================================================
# OIDC — Human identity authentication
# ============================================================================
# Activate by setting both OIDC_ISSUER and OIDC_CLIENT_ID.
# Works with any OIDC provider (Zitadel, Google, GitHub, Keycloak, etc.)
# For self-hosted Zitadel see docker/zitadel/README.md

oidc_issuer = System.get_env("OIDC_ISSUER")
oidc_client_id = System.get_env("OIDC_CLIENT_ID")

if oidc_issuer && oidc_client_id do
  oidc_client_secret = System.get_env("OIDC_CLIENT_SECRET")

  oidc_scopes =
    case System.get_env("OIDC_SCOPES") do
      nil -> ["openid", "email", "profile"]
      scopes -> String.split(scopes, ",", trim: true) |> Enum.map(&String.trim/1)
    end

  # Provider entry for auth code + PKCE flow (dashboard)
  # `allow_http` is intentionally omitted here. runtime.exs is evaluated for
  # every umbrella app, including apps that do not compile arbor_security.
  # Arbor.Security.OIDC.Config materializes the fail-closed policy when the
  # provider is read.
  #
  # Who may log in, by the provider's `sub` or by the domain of a verified e-mail
  # address. The device flow is held to the same lists, which are looked up by
  # issuer. With both empty every login is refused.
  provider = %{
    issuer: oidc_issuer,
    client_id: oidc_client_id,
    scopes: oidc_scopes,
    allowed_subjects: env_list.("OIDC_ALLOWED_SUBJECTS"),
    allowed_email_domains: env_list.("OIDC_ALLOWED_EMAIL_DOMAINS")
  }

  provider =
    if oidc_client_secret,
      do: Map.put(provider, :client_secret, oidc_client_secret),
      else: provider

  # Device flow enabled by default (for CLI auth). Disable with OIDC_DEVICE_FLOW=false
  device_flow_enabled =
    case System.get_env("OIDC_DEVICE_FLOW") do
      val when val in ["false", "0", "no"] -> false
      _ -> true
    end

  oidc_config = [providers: [provider]]

  # Device flow can use a separate client ID (e.g. Zitadel Native app)
  device_client_id = System.get_env("OIDC_DEVICE_CLIENT_ID") || oidc_client_id

  oidc_config =
    if device_flow_enabled do
      Keyword.put(oidc_config, :device_flow, %{
        issuer: oidc_issuer,
        client_id: device_client_id,
        scopes: oidc_scopes
      })
    else
      oidc_config
    end

  config :arbor_capabilities, :oidc, oidc_config
end

# ============================================================================
# Signal channel
# ============================================================================

signal_account = System.get_env("SIGNAL_FROM") || System.get_env("SIGNAL_ACCOUNT")
signal_cli_path = System.get_env("SIGNAL_CLI_PATH")
signal_to = System.get_env("SIGNAL_TO")

if signal_account do
  signal_config =
    Application.get_env(:arbor_comms, :signal, [])
    |> Keyword.put(:enabled, true)
    |> Keyword.put(:account, signal_account)
    |> then(fn cfg ->
      if signal_cli_path, do: Keyword.put(cfg, :signal_cli_path, signal_cli_path), else: cfg
    end)
    # HITL router Phase 2 (2026-06-06): if SIGNAL_TO is set, also use
    # it as the interaction-routing recipient so approval requests
    # delivered to this user route to their phone. The user is the one
    # in ARBOR_USER_ID below, "operator" without it.
    |> then(fn cfg ->
      if signal_to, do: Keyword.put(cfg, :interaction_recipient, signal_to), else: cfg
    end)
    |> Keyword.put_new(:interaction_user_id, "operator")

  config :arbor_comms, :signal, signal_config
end

# The person who is asked when an agent needs approval. This does not take a Signal
# account: the question then waits for `mix arbor.approve`. With neither, nobody can
# be asked, and Arbor refuses what needs approval.
case String.trim(System.get_env("ARBOR_USER_ID", "")) do
  "" -> :ok
  user_id -> config :arbor_comms, :signal, interaction_user_id: user_id
end

# Owner phone number — used for authorized_senders, response routing, and contact aliases
if signal_to do
  handler_config =
    Application.get_env(:arbor_comms, :handler, [])
    |> Keyword.put(:authorized_senders, [signal_to])
    |> Keyword.put(:contact_aliases, %{signal_to => ["pendant"]})

  config :arbor_comms, :handler, handler_config

  limitless_config =
    Application.get_env(:arbor_comms, :limitless, [])
    |> Keyword.put(:response_recipient, signal_to)

  config :arbor_comms, :limitless, limitless_config
end

# ============================================================================
# Limitless channel
# ============================================================================

limitless_api_key = System.get_env("LIMITLESS_API_KEY")

if limitless_api_key do
  limitless_config =
    Application.get_env(:arbor_comms, :limitless, [])
    |> Keyword.put(:enabled, true)
    |> Keyword.put(:api_key, limitless_api_key)

  config :arbor_comms, :limitless, limitless_config
end

# ============================================================================
# Email channel
# ============================================================================

smtp_user = System.get_env("SMTP_USER")
smtp_pass = System.get_env("SMTP_PASS")
smtp_host = System.get_env("SMTP_HOST")
smtp_port = System.get_env("SMTP_PORT")
email_to = System.get_env("EMAIL_TO")

if smtp_user do
  email_config =
    Application.get_env(:arbor_comms, :email, [])
    |> Keyword.put(:from, smtp_user)
    |> Keyword.put(:smtp_user, smtp_user)
    |> then(fn cfg -> if smtp_pass, do: Keyword.put(cfg, :smtp_pass, smtp_pass), else: cfg end)
    |> then(fn cfg -> if smtp_host, do: Keyword.put(cfg, :smtp_host, smtp_host), else: cfg end)
    |> then(fn cfg -> if smtp_port, do: Keyword.put(cfg, :smtp_port, smtp_port), else: cfg end)
    |> then(fn cfg -> if email_to, do: Keyword.put(cfg, :to, email_to), else: cfg end)

  config :arbor_comms, :email, email_config
end

# ============================================================================
# Contacts - bidirectional contact resolution for friendly name → identifier
# ============================================================================
#
# Build contacts map from environment. Each contact can have:
#   - email: their email address
#   - signal: their phone number (Signal)
#   - aliases: list of alternative names that resolve to this contact
#
# Environment format: CONTACT_<NAME>_<CHANNEL>=value, CONTACT_<NAME>_ALIASES=alias1,alias2
# Example:
#   CONTACT_OWNER_EMAIL=hysun@example.com
#   CONTACT_OWNER_SIGNAL=+15551234567
#   CONTACT_OWNER_ALIASES=me,pendant,hysun
#
contacts =
  System.get_env()
  |> Enum.filter(fn {k, _v} -> String.starts_with?(k, "CONTACT_") end)
  |> Enum.reduce(%{}, fn {key, value}, acc ->
    case String.split(key, "_", parts: 3) do
      ["CONTACT", name, channel] ->
        name = String.downcase(name)
        channel_key = String.downcase(channel)

        contact = Map.get(acc, name, %{})

        updated =
          case channel_key do
            "email" -> Map.put(contact, :email, value)
            "signal" -> Map.put(contact, :signal, value)
            "aliases" -> Map.put(contact, :aliases, String.split(value, ",", trim: true))
            _ -> contact
          end

        Map.put(acc, name, updated)

      _ ->
        acc
    end
  end)

# Fallback: if no contacts defined via CONTACT_* vars, create owner from existing vars
contacts =
  if map_size(contacts) == 0 and (signal_to || email_to) do
    owner =
      %{}
      |> then(fn c -> if signal_to, do: Map.put(c, :signal, signal_to), else: c end)
      |> then(fn c -> if email_to, do: Map.put(c, :email, email_to), else: c end)
      |> Map.put(:aliases, ["me", "pendant"])

    %{"owner" => owner}
  else
    contacts
  end

if map_size(contacts) > 0 do
  config :arbor_comms, :contacts, contacts
end

# ============================================================================
# Skill hybrid-search seams (injected into arbor_kernel :common; nil by default)
# ============================================================================
# arbor_common never hardcodes these modules. Wire the public persistence facade
# and embedding provider at runtime when the apps are available.
# Keep both seams nil in :test so hermetic suites inject fakes explicitly.
if config_env() != :test do
  if Code.ensure_loaded?(Arbor.Persistence) do
    config :arbor_kernel,
      common: [
        skill_persistence_module: Arbor.Persistence,
        telemetry_persistence_module: Arbor.Persistence
      ]
  end

  if Code.ensure_loaded?(Arbor.AI) do
    config :arbor_kernel, common: [skill_embedding_module: Arbor.AI]
  end

  if Code.ensure_loaded?(Arbor.Actions) do
    config :arbor_kernel, common: [action_capability_uri_module: Arbor.Actions]
  end

  if Code.ensure_loaded?(Arbor.Security) do
    config :arbor_kernel,
      common: [
        skill_import_security_module: Arbor.Security.Host.SkillSecurity,
        skill_security_module: Arbor.Security
      ]
  end
end

# ============================================================================
# Monitor operational bridges (injected into arbor_kernel :monitor; nil by default in lib)
# ============================================================================
if config_env() != :test do
  if Code.ensure_loaded?(Arbor.Comms) do
    config :arbor_kernel, monitor: [channel_bridge_module: Arbor.Comms]
  end

  if Code.ensure_loaded?(Arbor.Agent) do
    config :arbor_kernel, monitor: [agent_directory_module: Arbor.Agent]
  end
end

# ============================================================================
# Signals durable sink (injected into arbor_signals; nil by default in lib)
# ============================================================================
if config_env() != :test do
  config :arbor_capabilities_signals, provider_module: Arbor.Security

  config :arbor_signals,
    durable_sink_module: Arbor.Historian.Host.DurableSink,
    restricted_sink_module: Arbor.Historian.Host.RestrictedSink,
    security_module: Arbor.Capabilities.Signals,
    crypto_module: Arbor.Capabilities.Signals,
    identity_registry_module: Arbor.Capabilities.Signals
end

# ============================================================================
# Security event log adapter (injected into arbor_security; nil by default in lib)
# ============================================================================
if config_env() != :test do
  config :arbor_capabilities, event_log_adapter: Arbor.Historian.Adapters.SecurityEventLog
end

# ============================================================================
# Ollama base URL (local-LM provider)
# ============================================================================
# Shared default controlling where BOTH the embedding path and the
# text-generation path reach Ollama. Defaults to localhost so dev/test
# without the var behaves exactly as before; CI sets it to the homelab
# Ollama (e.g. ARBOR_OLLAMA_BASE_URL=http://10.42.42.100:11434).
#
# Two configs are set because the two paths read different keys with a
# different /v1 convention:
#   - Embedding path (Arbor.AI.Backends.OllamaEmbedding) hits the native
#     /api/embed endpoint → wants the bare base URL (NO /v1).
#   - Text-gen path (Arbor.AI.generate_text → arbor_llm → ProviderRegistry)
#     routes through req_llm's OpenAI-compatible adapter → wants the
#     /v1-suffixed base URL.
ollama_base_url = System.get_env("ARBOR_OLLAMA_BASE_URL") || "http://localhost:11434"

# Embedding path: arbor_ai reads `config :arbor_ai, :ollama, base_url`
# and calls "#{base_url}/api/embed" — bare URL, no /v1.
config :arbor_ai, :ollama, base_url: ollama_base_url

# Text-gen path: ProviderRegistry reads `config :arbor_llm, :ollama,
# base_url` for the OpenAI-compatible endpoint — needs the /v1 suffix.
# A cloud council must not silently move the embedding path off-host.
ollama_chat_base_url =
  case System.get_env("ARBOR_OLLAMA_CHAT_BASE_URL") do
    unset when unset in [nil, ""] -> ollama_base_url
    url -> url
  end

ollama_v1_base_url =
  if String.ends_with?(ollama_chat_base_url, "/v1"),
    do: ollama_chat_base_url,
    else: ollama_chat_base_url <> "/v1"

# OLLAMA_API_KEY is only needed when the text-generation URL points at a hosted
# endpoint (https://ollama.com); a local daemon ignores the bearer entirely.
config :arbor_llm, :ollama,
  base_url: ollama_v1_base_url,
  api_key: System.get_env("OLLAMA_API_KEY")

# ============================================================================
# LLM Model & Provider Configuration
# ============================================================================
# These override the defaults in config.exs. All are optional.

# Safe provider string → atom mapping. Only known providers are accepted.
# This avoids String.to_atom/1 on user input (DoS via atom table exhaustion).
known_providers = %{
  "openrouter" => :openrouter,
  "anthropic" => :anthropic,
  "openai" => :openai,
  "gemini" => :gemini,
  "xai" => :xai,
  "zai" => :zai,
  "zai_coding_plan" => :zai_coding_plan,
  "ollama" => :ollama,
  "lmstudio" => :lmstudio,
  "opencode" => :opencode,
  "opencode_zen" => :opencode_zen,
  "qwen" => :qwen,
  # `mix arbor.doctor --configure` ranks ACP (Claude Code / Codex / Gemini CLI)
  # above OpenCode Zen and writes `ARBOR_DEFAULT_PROVIDER=acp`. Until 2026-08-25
  # this map did not know "acp", so the value was silently dropped, the agent fell
  # back to :openrouter, and the first chat failed with a missing
  # OPENROUTER_API_KEY — the doctor's own top recommendation was unusable.
  "acp" => :acp
}

parse_provider = fn str ->
  Map.get(known_providers, String.trim(str))
end

# --- Default model for general API calls ---
if default_model = System.get_env("ARBOR_DEFAULT_MODEL") do
  config :arbor_ai, default_model: default_model
end

if provider = System.get_env("ARBOR_DEFAULT_PROVIDER") |> then(&(&1 && parse_provider.(&1))) do
  config :arbor_ai, default_provider: provider
end

# --- Heartbeat model (agent periodic thinking cycle) ---
if heartbeat_model = System.get_env("ARBOR_HEARTBEAT_MODEL") do
  config :arbor_agent, heartbeat_model: heartbeat_model

  # Use the same model for idle heartbeats unless explicitly overridden
  unless System.get_env("ARBOR_IDLE_HEARTBEAT_MODEL") do
    config :arbor_agent, idle_heartbeat_model: heartbeat_model
  end
end

if idle_heartbeat_model = System.get_env("ARBOR_IDLE_HEARTBEAT_MODEL") do
  config :arbor_agent, idle_heartbeat_model: idle_heartbeat_model
end

if provider =
     System.get_env("ARBOR_HEARTBEAT_PROVIDER") |> then(&(&1 && parse_provider.(&1))) do
  config :arbor_agent, heartbeat_provider: provider
end

# --- Summarizer model (context window compression) ---
if summarizer_model = System.get_env("ARBOR_SUMMARIZER_MODEL") do
  config :arbor_agent, summarizer_model: summarizer_model
end

if provider =
     System.get_env("ARBOR_SUMMARIZER_PROVIDER") |> then(&(&1 && parse_provider.(&1))) do
  config :arbor_agent, summarizer_provider: provider
end

# --- Spawned worker model (bounded sub-tasks) ---
# Unset: workers use the system default above. Both must be set to pin one;
# SpawnWorker ignores a model without a provider.
worker_model = System.get_env("ARBOR_WORKER_MODEL")
worker_provider_raw = System.get_env("ARBOR_WORKER_PROVIDER")

if worker_model || worker_provider_raw do
  worker_provider = worker_provider_raw && parse_provider.(worker_provider_raw)

  unless is_binary(worker_model) and worker_model != "" and worker_provider do
    raise "ARBOR_WORKER_MODEL and ARBOR_WORKER_PROVIDER must be set together, " <>
            "and ARBOR_WORKER_PROVIDER must be a known provider, got: " <>
            inspect(%{model: worker_model, provider: worker_provider_raw})
  end

  config :arbor_actions,
    worker_default_provider: worker_provider,
    worker_default_model: worker_model
end

# --- Claude Code over ACP: model pin ---
# Unset: the built-in claude entry in Arbor.AI.AcpSession.Config (sonnet).
# An :acp_providers entry REPLACES the built-in one, so restate the adapter and
# keep the reviewed permission_mode :default (the CLI asks Arbor before tools).
case System.get_env("ARBOR_ACP_CLAUDE_MODEL") do
  unset when unset in [nil, ""] ->
    :ok

  acp_claude_model ->
    unless Regex.match?(~r/\A[A-Za-z0-9][A-Za-z0-9._:\[\]-]{0,127}\z/, acp_claude_model) do
      raise "ARBOR_ACP_CLAUDE_MODEL must be a Claude Code model alias or id, " <>
              "got: #{inspect(acp_claude_model)}"
    end

    config :arbor_ai,
           :acp_providers,
           Map.put(Application.get_env(:arbor_ai, :acp_providers, %{}), :claude, %{
             transport_mod: ExMCP.ACP.AdapterTransport,
             adapter: ExMCP.ACP.Adapters.ClaudeSDK,
             adapter_opts: [model: acp_claude_model, permission_mode: :default]
           })
end

# --- Advisory council models (13 perspectives) ---
# Keep these values inert in runtime config. AdvisoryLLM owns the closed
# perspective table and validates the JSON when the consensus app uses it;
# lower-level app-specific Mix tasks must not need arbor_consensus on their path.
if council_model = System.get_env("ARBOR_COUNCIL_MODEL") do
  config :arbor_consensus, council_model: council_model
end

if perspective_models_json = System.get_env("ARBOR_COUNCIL_PERSPECTIVE_MODELS") do
  config :arbor_consensus, perspective_models_json: perspective_models_json
end

# --- Memory / reflection model ---
if memory_model = System.get_env("ARBOR_MEMORY_MODEL") do
  config :arbor_memory, default_model: memory_model
end

# --- CLI coding agents fallback chain ---
# Comma-separated list of providers to try in order.
# Example: ARBOR_CLI_CHAIN=anthropic,openai,gemini,lmstudio
if cli_chain = System.get_env("ARBOR_CLI_CHAIN") do
  chain =
    cli_chain
    |> String.split(",", trim: true)
    |> Enum.map(parse_provider)
    |> Enum.reject(&is_nil/1)

  if chain != [], do: config(:arbor_ai, cli_fallback_chain: chain)
end

# --- Daily API budget (USD) ---
if daily_budget = System.get_env("ARBOR_DAILY_BUDGET") do
  case Float.parse(daily_budget) do
    {amount, _} -> config :arbor_ai, daily_api_budget_usd: amount
    :error -> :skip
  end
end

# Durable provider usage ledger target for ordinary runtime (dev/prod).
# Tests leave this unset and inject an explicit ETS target per call/process.
if config_env() != :test do
  config :arbor_ai,
    provider_usage_ledger_target: [
      name: :arbor_ai_provider_usage,
      backend: Arbor.Persistence.EventLog.Ecto,
      opts: []
    ]
end

# ============================================================================
# Brave Search API (jido_browser)
# ============================================================================

# Map BRAVE_API_KEY to the key jido_browser expects
brave_key = System.get_env("BRAVE_SEARCH_API_KEY") || System.get_env("BRAVE_API_KEY")

if brave_key do
  config :jido_browser, brave_api_key: brave_key
end

# ============================================================================
# Isolated owner-bound morning digest (explicit operator opt-in, dev/prod only)
# ============================================================================
# This selects existing consumers only. The signed manifest owns the workdir;
# issuer enrollment, owner grants, signed enqueue and cancellation stay separate.
# Unset/false emits no settings and does not cancel jobs or revoke prior policy.
if config_env() != :test do
  case System.get_env("ARBOR_OWNED_DIGEST_ENABLED") do
    disabled when disabled in [nil, "false"] ->
      :ok

    "true" ->
      digest_root = System.get_env("ARBOR_OWNED_DIGEST_ROOT")

      unless is_binary(digest_root) and byte_size(digest_root) in 2..2_048 and
               Regex.match?(~r/\A\/[A-Za-z0-9_.\/-]+\z/, digest_root) and
               Path.expand(digest_root) == digest_root do
        raise "ARBOR_OWNED_DIGEST_ROOT must be a bounded canonical absolute ASCII directory path"
      end

      # lstat every component: checking only the leaf misses symlink ancestors.
      digest_directory? = fn directory ->
        directory
        |> Path.split()
        |> Enum.reduce_while("", fn segment, parent ->
          current = if parent == "", do: segment, else: Path.join(parent, segment)

          case File.lstat(current) do
            {:ok, %{type: :directory}} -> {:cont, current}
            _ -> {:halt, false}
          end
        end)
        |> is_binary()
      end

      digest_directories = [
        digest_root,
        Path.join(digest_root, "pipelines"),
        Path.join(digest_root, "logs"),
        Path.join(digest_root, "reports/upstream-deps"),
        Path.join(digest_root, "reports/upstream-deps-summary"),
        Path.join(digest_root, "reports/morning-digest")
      ]

      unless Enum.all?(digest_directories, digest_directory?) do
        raise "ARBOR_OWNED_DIGEST_ROOT requires existing directories without symlink components"
      end

      digest_pipeline_root = Path.join(digest_root, "pipelines")
      digest_pipeline = Path.join(digest_pipeline_root, "morning_digest.v2.dot")
      digest_manifest = Path.join(digest_pipeline_root, "morning_digest.v2.caps.json")

      unless Enum.all?([digest_pipeline, digest_manifest], fn file ->
               match?({:ok, %{type: :regular}}, File.lstat(file))
             end) do
        raise "ARBOR_OWNED_DIGEST_ROOT requires regular nonsymlink graph and manifest files"
      end

      # Config merges maps by replacement. Extend the already-evaluated reader
      # map, falling back to application config when this reader has no setting.
      digest_current_config = fn app, key ->
        case Keyword.fetch(read_config(app) || [], key) do
          {:ok, value} -> value
          :error -> Application.get_env(app, key, %{})
        end
      end

      digest_extend_map = fn existing, key, value ->
        unless is_map(existing) and not is_struct(existing) and
                 (not Map.has_key?(existing, key) or Map.get(existing, key) == value) do
          raise "ARBOR_OWNED_DIGEST_ENABLED conflicts with existing roots or ceiling configuration"
        end

        Map.put(existing, key, value)
      end

      digest_roots =
        digest_extend_map.(
          digest_current_config.(:arbor_scheduler, :pipeline_roots),
          "laptop_digest_verification",
          digest_pipeline_root
        )

      digest_ceilings =
        digest_extend_map.(
          digest_current_config.(:arbor_trust, :security_ceilings),
          "arbor://fs/write" <> Path.join(digest_root, "reports/morning-digest"),
          :allow
        )

      digest_routine_paths =
        case digest_current_config.(:arbor_scheduler, :routine_pipeline_paths) do
          nil -> %{"morning_digest" => digest_pipeline}
          paths when is_map(paths) -> Map.put(paths, "morning_digest", digest_pipeline)
          _ -> raise "Scheduler routine_pipeline_paths must be a map"
        end

      config :arbor_scheduler,
        routine_pipeline_paths: digest_routine_paths,
        routine_logs_root: Path.join(digest_root, "logs"),
        pipeline_roots: digest_roots

      config :arbor_trust, :security_ceilings, digest_ceilings

    _ ->
      raise "ARBOR_OWNED_DIGEST_ENABLED must be true or false"
  end
end
