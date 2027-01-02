defmodule Arbor.Orchestrator.Config do
  @moduledoc """
  Configuration accessors for `arbor_orchestrator`, following the per-library
  `Config` module convention (read from `Application.get_env/3` with safe defaults).

  ## Preprocessor pipeline

  The preprocessor runs before a turn's LLM call and attaches enrichment to the
  turn context under `session.preprocessor.*`. It is **disabled by default** and
  **fails open** (any stage error → the turn proceeds without preprocessing).

  See `docs/arbor/PREPROCESSOR.md` for the full feature description.

  ### Flags & config (all under `config :arbor_orchestrator`)

      config :arbor_orchestrator,
        preprocessor_enabled: false,
        preprocessor: [
          # Per-stage model + provider (provider is :ollama | :lm_studio) and a
          # uniform `enabled:` toggle. Consolidated onto LM Studio + one model.
          needs_tools: [provider: :lm_studio, model: "gemma-4-e4b-it-qat",
                        base_url: "http://localhost:1234/v1", max_tokens: 200],
          complexity:  [provider: :lm_studio, model: "gemma-4-e4b-it-qat",
                        base_url: "http://localhost:1234/v1", max_tokens: 1024],
          intent:      [provider: :lm_studio, model: "gemma-4-e4b-it-qat", enabled: false],
          decompose:   [provider: :lm_studio, model: "gemma-4-e4b-it-qat", enabled: false],
          retrieval:   [provider: :lm_studio, embed_model: "mxbai-embed-large-v1",
                        base_url: "http://localhost:1234/v1", enabled: false,
                        index_path: nil, top_k: 8],
          # prompt_classifier is a declared lower-level arbor_common dependency;
          # intent_extractor remains a runtime-resolved gateway module (avoids a
          # compile-time cross-library dep for the still-gateway-owned stage)
          prompt_classifier: Arbor.Common.SensitivityClassifier,
          intent_extractor: Arbor.Gateway.IntentExtractor,
          timeout_ms: 30_000
        ]

  Every stage honors `enabled:` (under the master `preprocessor_enabled?`).
  Defaults preserve historical behavior: sensitivity/needs_tools/complexity on,
  intent/retrieval off.
  """

  @app :arbor_orchestrator

  @doc "Host-owned sensitivity policy facade; a missing or failed provider refuses sensitive model calls."
  def sensitivity_routing_module,
    do: Application.get_env(@app, :sensitivity_routing_module, Arbor.AI)

  @doc "Host-owned qualification requirement by agent and turn/heartbeat source. Unconfigured agents are exploratory and unqualified."
  def security_qualification(agent_id, source) do
    case Application.get_env(@app, :security_qualification_profiles, %{}) do
      profiles when is_map(profiles) ->
        case Map.fetch(profiles, agent_id) do
          :error -> :unqualified
          {:ok, sources} when is_map(sources) -> Map.get(sources, source, :invalid)
          _ -> :invalid
        end

      _ ->
        :invalid
    end
  end

  @doc "Runtime-only upward seam to the deployed Agent eval producer's identity."
  def security_qualification_producer,
    do:
      Application.get_env(
        @app,
        :security_qualification_producer,
        Module.concat(["Arbor", "Agent"])
      )

  @doc "Source-owned private conversation memory route; unset means explicitly disabled."
  def private_conversation_memory,
    do: Application.get_env(@app, :private_conversation_memory, false)

  # Consolidated onto LM Studio (one provider, one model) for accessibility — users
  # without multi-model VRAM run the whole preprocessor on a single ~4.2GB model.
  # `gemma-4-e4b-it-qat` won the 2026-06-25 sweep: lowest false-negatives on the
  # needs_tools gate (4 vs granite's 18-20) AND clears complexity MULTI_STEP recall.
  @default_preprocessor [
    needs_tools: [
      provider: :lm_studio,
      model: "gemma-4-e4b-it-qat",
      base_url: "http://localhost:1234/v1",
      max_tokens: 200
    ],
    # Same model; generous token budget (the 3-way judgment reasons more than the
    # binary gate — too tight a budget truncates mid-reasoning → empty output).
    complexity: [
      provider: :lm_studio,
      model: "gemma-4-e4b-it-qat",
      base_url: "http://localhost:1234/v1",
      max_tokens: 1024
    ],
    # intent (goal/risk_level) is the slowest stage and currently unconsumed —
    # gated off by default. Enable once a downstream consumer reads it.
    intent: [provider: :lm_studio, model: "gemma-4-e4b-it-qat", enabled: false],
    decompose: [provider: :lm_studio, model: "gemma-4-e4b-it-qat", enabled: false],
    retrieval: [
      provider: :lm_studio,
      embed_model: "mxbai-embed-large-v1",
      base_url: "http://localhost:1234/v1",
      enabled: false,
      index_path: nil,
      # NOTE before enabling: the committed action index was embedded with the
      # Ollama mxbai model; rebuild it with this LM Studio embed model (same
      # embedding space) or cosine scores are meaningless.
      # Recall-oriented for injection: take the top-K *modules*, inject all their
      # actions. Order/p@1 doesn't matter (we inject the whole set), so a wider K
      # raises the chance the right tool is present (mxbai recall@5 ≈ 66%).
      top_k: 8
    ],
    # Declared lower-level arbor_common dependency for content-sensitivity
    # classification (VP-06A) — no longer resolved through the HTTP gateway.
    prompt_classifier: Arbor.Common.SensitivityClassifier,
    intent_extractor: Arbor.Gateway.IntentExtractor,
    # Engine consumption: when tier == DIRECT, empty the tool list (no-tools fast
    # lane). Set false to keep DIRECT advisory-only as insurance against the
    # classifier's residual false-negatives.
    direct_skips_tools: true,
    timeout_ms: 30_000
  ]

  @doc "Whether the pre-turn preprocessor pipeline runs. Default: false (off)."
  @spec preprocessor_enabled?() :: boolean()
  def preprocessor_enabled? do
    Application.get_env(@app, :preprocessor_enabled, false)
  end

  @doc "A Session can opt out of preprocessing; it cannot override the host's disabled master switch."
  def preprocessor_enabled_for?(config) when is_map(config) do
    enabled = Map.get(config, "preprocessor_enabled", Map.get(config, :preprocessor_enabled))
    preprocessor_enabled?() and enabled != false
  end

  @doc """
  Full preprocessor config (keyword list), merged over defaults so partial
  overrides in `config.exs` work without restating every key.
  """
  @spec preprocessor() :: keyword()
  def preprocessor do
    user = Application.get_env(@app, :preprocessor, [])
    deep_merge(@default_preprocessor, user)
  end

  @doc "Config for a single preprocessor stage (`:needs_tools`, `:complexity`, etc.)."
  @spec preprocessor_stage(atom()) :: keyword()
  def preprocessor_stage(stage) do
    Keyword.get(preprocessor(), stage, [])
  end

  # Shallow-deep merge: top-level keys merged; keyword-list values merged one level.
  defp deep_merge(defaults, overrides) do
    Keyword.merge(defaults, overrides, fn _k, d, o ->
      if Keyword.keyword?(d) and Keyword.keyword?(o), do: Keyword.merge(d, o), else: o
    end)
  end

  # ===========================================================================
  # Security / Authorization policy (fail-closed by default)
  # ===========================================================================

  @doc """
  Whether the orchestrator requires the security subsystem to be available for
  `arbor://orchestrator/execute` gate checks (once-per-turn and per-node).

  When true (default): if Arbor.Security or CapabilityStore is unavailable,
  authorization gates return `{:error, :security_unavailable}` (fail-closed).

  Set to false ONLY for intentional standalone deployments without
  arbor_security. Not recommended for production agents.
  """
  @spec security_required?() :: boolean()
  def security_required? do
    Application.get_env(@app, :security_required, true)
  end

  @doc """
  Test-only override for security availability detection.

  When set to a boolean, bypasses the real Code.ensure_loaded?/whereis check.
  Used by security regression tests to simulate CapabilityStore or security
  app being down, without mutating global processes/ETS.

  Default: nil (use real detection).
  """
  @spec security_available_override() :: boolean() | nil
  def security_available_override do
    Application.get_env(@app, :security_available_override, nil)
  end

  @doc """
  Runtime check: is the capability authorization service available
  right now? Respects `security_available_override/0` for tests.

  arbor_security is a hard dependency, and its facade owns the implementation
  detail of how availability is determined.
  """
  @spec security_available?() :: boolean()
  def security_available? do
    case security_available_override() do
      nil ->
        Arbor.Security.capability_authorization_available?()

      bool when is_boolean(bool) ->
        bool
    end
  end

  @doc """
  The security module used for capability authorization (must expose
  `authorize/4`). Defaults to `Arbor.Security`; overridable via the
  `:security_module` app env for testing / dependency injection. Production
  should leave it unset.
  """
  @spec security_module() :: module()
  def security_module do
    Application.get_env(@app, :security_module, Arbor.Security)
  end

  @doc "Runtime provider that issues agent-owned opaque signing-authority bootstraps."
  @spec coding_authority_provider() :: module()
  def coding_authority_provider do
    Application.get_env(
      @app,
      :coding_authority_provider,
      Module.concat(["Arbor", "Agent"])
    )
  end

  # ===========================================================================
  # Distributed placement peer policy (deny-by-default)
  # ===========================================================================

  @doc """
  Remote BEAM nodes that a DOT node's `placement` attribute may dispatch
  handler execution to (`Arbor.Orchestrator.Engine.Placement`).

  Remote placement RPCs the handler, node, context and graph to another node,
  which changes where code runs and where the run's context goes. It is
  therefore deny-by-default: the default `[]` admits only `Node.self()`.
  Entries are node names, as atoms (`:"worker@host"`) or strings
  (`"worker@host"`). Any value other than a list denies every remote peer.

  This is an outbound policy only. It does not make connected peers
  trustworthy (Erlang distribution grants cookie holders cluster-root
  authority), and authorized runs still refuse remote placement independently.
  """
  @spec placement_peers() :: [node() | String.t()]
  def placement_peers do
    case Application.get_env(@app, :placement_peers, []) do
      peers when is_list(peers) -> peers
      _ -> []
    end
  end

  # ===========================================================================
  # Timeouts (prevent indefinite hangs)
  # ===========================================================================

  @default_turn_timeout_ms 300_000

  @doc """
  Timeout (ms) for the GenServer.call inside Session.send_message/2 and
  related entry points.

  Replaces previous :infinity (which allowed callers to hang forever if the
  engine or LLM stalled). Default 5 minutes is generous for LLM+tool turns;
  configure higher only for specialized long-running workloads.

  On timeout the caller receives a timeout exit from GenServer.call, but
  Session monitors the caller and clears in-flight state so subsequent turns
  are not blocked.
  """
  @spec turn_timeout_ms() :: pos_integer()
  def turn_timeout_ms do
    Application.get_env(@app, :turn_timeout_ms, @default_turn_timeout_ms)
  end

  # ===========================================================================
  # Context size budgets (runaway protection, not workload limits)
  # ===========================================================================

  @default_context_budgets %{
    # Max distinct keys in a single pipeline's Context. A real pipeline has
    # dozens to hundreds. This bound catches runaway accumulation (e.g., an
    # exec action that JSON-spreads a 100k-key result into context).
    max_keys: 100_000,
    # Max bytes of a single value (via :erlang.external_size/1).
    # 10MB covers oversized LLM responses, attached files, large log blobs.
    max_value_bytes: 10_000_000,
    # Max total bytes across all context values.
    max_total_bytes: 100_000_000
  }

  @doc """
  Context-size budgets enforced by `Arbor.Orchestrator.Engine.Context`.

  Returns a map with `:max_keys`, `:max_value_bytes`, `:max_total_bytes`.
  Defaults are runaway-protection bounds, not workload limits — no
  legitimate pipeline should approach them. Override per-env via
  `config :arbor_orchestrator, :context_budgets, %{...}`.
  """
  @spec context_budgets() :: %{
          max_keys: pos_integer(),
          max_value_bytes: pos_integer(),
          max_total_bytes: pos_integer()
        }
  def context_budgets do
    user = Application.get_env(@app, :context_budgets, %{})
    Map.merge(@default_context_budgets, user)
  end

  @doc """
  How to react when a budget is exceeded: `:warn` (Logger.warning, proceed)
  or `:error` (return error, fail the write). Default `:warn` — the
  observability-first phase. Flip to `:error` per-env once operators
  understand which pipelines are noisy and have pruned them.
  """
  @spec context_budget_enforcement() :: :warn | :error
  def context_budget_enforcement do
    Application.get_env(@app, :context_budget_enforcement, :warn)
  end

  # ===========================================================================
  # Coding task pipeline (TaskExecutor seam)
  # ===========================================================================

  @coding_pipeline_relpath "pipelines/coding-change-v1.dot"
  @default_coding_pipeline_runner Arbor.Orchestrator
  @default_coding_plan_compiler Arbor.Orchestrator.CodingPlan.Compiler
  @default_coding_plan_artifact_store Arbor.Orchestrator.CodingPlan.ArtifactStore
  @default_coding_reconciliation_task_facade Arbor.Agent.Orchestration
  @default_coding_reconciliation_resource_facade Arbor.Actions
  @default_coding_reconciliation_acp_facade Arbor.AI
  @default_coding_reconciliation_approval_facade Arbor.Agent.Orchestration
  @default_coding_reconciliation_shell_facade Arbor.Shell
  @default_coding_reconciliation_artifact_store Arbor.Orchestrator.CodingPlan.ArtifactStore
  @default_coding_reconciliation_observer nil
  @default_coding_readiness_observer_module nil
  @default_coding_readiness_acp_module Arbor.AI
  @default_coding_readiness_actions_module Arbor.Actions.Host.Validation
  @default_coding_readiness_security_module Arbor.Security
  @default_pipeline_status_module Arbor.Orchestrator.PipelineStatus
  @default_coding_task_control_facade Arbor.AI
  @default_coding_candidate_actions_executor Arbor.Orchestrator.ActionsExecutor
  @default_coding_approval_timeout_ms 300_000
  @coding_approval_completion_reserve_ms 5_000

  @doc """
  Absolute path to the packaged coding-change-v1 DOT graph.

  Defaults to `:code.priv_dir(:arbor_orchestrator)/pipelines/coding-change-v1.dot`.
  Overridable via `:coding_pipeline_path` for tests or alternate packaging.
  """
  @spec coding_pipeline_path() :: String.t()
  def coding_pipeline_path do
    case Application.get_env(@app, :coding_pipeline_path) do
      path when is_binary(path) and path != "" ->
        path

      _ ->
        default_coding_pipeline_path()
    end
  end

  @doc """
  Module used to run the coding pipeline graph (`run_file/2`).

  Defaults to `Arbor.Orchestrator`. Tests may inject a fake runner that
  captures opts without executing the Engine.
  """
  @spec coding_pipeline_runner() :: module()
  def coding_pipeline_runner do
    Application.get_env(@app, :coding_pipeline_runner, @default_coding_pipeline_runner)
  end

  @doc """
  Public facade used to resume an interrupted coding Engine run.

  Defaults to `Arbor.Orchestrator`. Tests may inject a capturing resumer.
  """
  @spec coding_pipeline_resumer() :: module()
  def coding_pipeline_resumer do
    Application.get_env(@app, :coding_pipeline_resumer, @default_coding_pipeline_runner)
  end

  @doc "Trusted action executor used by coding-candidate verification."
  @spec coding_candidate_actions_executor() :: module()
  def coding_candidate_actions_executor do
    Application.get_env(
      @app,
      :coding_candidate_actions_executor,
      @default_coding_candidate_actions_executor
    )
  end

  @doc """
  Maximum synchronous approval wait for a coding pipeline.

  The default is five minutes. Invalid configuration falls back to that
  default; task, graph, and Engine context data are not consulted here.

  This legacy path remains for non-DOT consumers (engine opt fallbacks,
  candidate verification). Human-wait nodes in the coding DOT graph use
  `coding_interaction_wait_ms/1` instead — that path does **not** impose an
  independent five-minute ceiling when operator config is absent or invalid.
  """
  @spec coding_approval_timeout_ms() :: pos_integer()
  def coding_approval_timeout_ms do
    case Application.get_env(
           @app,
           :coding_approval_timeout_ms,
           @default_coding_approval_timeout_ms
         ) do
      timeout when is_integer(timeout) and timeout > 0 -> timeout
      _ -> @default_coding_approval_timeout_ms
    end
  end

  @doc """
  Bound the coding approval wait by the run wall clock.

  A small reserve remains for the approved action result, cleanup nodes, and
  terminal result adaptation. Very short test runs retain a one-millisecond
  approval budget rather than producing an invalid timeout.
  """
  @spec coding_approval_timeout_ms(pos_integer()) :: pos_integer()
  def coding_approval_timeout_ms(wall_clock_ms)
      when is_integer(wall_clock_ms) and wall_clock_ms > 0 do
    wall_clock_budget = max(wall_clock_ms - @coding_approval_completion_reserve_ms, 1)
    min(coding_approval_timeout_ms(), wall_clock_budget)
  end

  @doc """
  Optional operator-configured coding approval timeout.

  Returns `{:ok, ms}` only when Application env `:coding_approval_timeout_ms`
  is a positive integer. Absent or invalid values return `:none` — they do
  **not** fall back to the five-minute default. Used to shorten the owner
  interaction-wait budget; never to widen it.
  """
  @spec coding_approval_operator_timeout_ms() :: {:ok, pos_integer()} | :none
  def coding_approval_operator_timeout_ms do
    case Application.get_env(@app, :coding_approval_timeout_ms) do
      timeout when is_integer(timeout) and timeout > 0 -> {:ok, timeout}
      _ -> :none
    end
  end

  @doc """
  Owner-derived human interaction-wait capacity for coding DOT human-wait nodes.

  Starts at the effective run wall clock. A valid positive operator
  `:coding_approval_timeout_ms` may only **shorten** that bound. Absent or
  invalid operator config imposes no independent five-minute ceiling.

  This is the stage **cap** for design-checkpoint open and reviewed commit.
  `DeadlineBudget` still subtracts each node's exact completion reserve against
  `session.run_deadline_unix_ms`. Waiting still burns wall-clock time.
  """
  @spec coding_interaction_wait_ms(pos_integer()) :: pos_integer()
  def coding_interaction_wait_ms(effective_wall_ms)
      when is_integer(effective_wall_ms) and effective_wall_ms > 0 do
    case coding_approval_operator_timeout_ms() do
      {:ok, operator_ms} -> min(effective_wall_ms, operator_ms)
      :none -> effective_wall_ms
    end
  end

  @doc false
  @spec bounded_coding_approval_timeout_ms(term(), term()) ::
          {:ok, pos_integer()} | :error
  def bounded_coding_approval_timeout_ms(requested_ms, wall_clock_ms)
      when is_integer(requested_ms) and requested_ms > 0 and is_integer(wall_clock_ms) and
             wall_clock_ms > 0 do
    {:ok, min(requested_ms, coding_approval_timeout_ms(wall_clock_ms))}
  end

  def bounded_coding_approval_timeout_ms(_requested_ms, _wall_clock_ms), do: :error

  @doc """
  Trusted module used to compile validated coding plans into deterministic DOT.

  Defaults to `Arbor.Orchestrator.CodingPlan.Compiler`. Tests and alternate
  packaging may inject a compatible module via `:coding_plan_compiler`.
  """
  @spec coding_plan_compiler() :: module()
  def coding_plan_compiler do
    Application.get_env(@app, :coding_plan_compiler, @default_coding_plan_compiler)
  end

  @doc """
  Trusted module used to archive coding-plan compilation artifacts.

  Defaults to `Arbor.Orchestrator.CodingPlan.ArtifactStore`. Tests and alternate
  packaging may inject a compatible module via `:coding_plan_artifact_store`.
  Compatible stores implement `archive/4`, the adoption-facing legacy
  `archive_terminal_evidence/4`, and the all-terminal
  `archive_task_terminal/4`; missing mandatory publication fails an opted-in
  coding task during finalization.
  """
  @spec coding_plan_artifact_store() :: module()
  def coding_plan_artifact_store do
    Application.get_env(
      @app,
      :coding_plan_artifact_store,
      @default_coding_plan_artifact_store
    )
  end

  @doc "Trusted public facade used to read coding reconciliation task evidence."
  @spec coding_reconciliation_task_facade() :: module()
  def coding_reconciliation_task_facade do
    Application.get_env(
      @app,
      :coding_reconciliation_task_facade,
      @default_coding_reconciliation_task_facade
    )
  end

  @doc "Trusted public facade used to read coding workspace-resource evidence."
  @spec coding_reconciliation_resource_facade() :: module()
  def coding_reconciliation_resource_facade do
    Application.get_env(
      @app,
      :coding_reconciliation_resource_facade,
      @default_coding_reconciliation_resource_facade
    )
  end

  @doc "Trusted public facade used to read managed ACP evidence."
  @spec coding_reconciliation_acp_facade() :: module()
  def coding_reconciliation_acp_facade do
    Application.get_env(
      @app,
      :coding_reconciliation_acp_facade,
      @default_coding_reconciliation_acp_facade
    )
  end

  @doc "Trusted public facade used to read pending-approval evidence."
  @spec coding_reconciliation_approval_facade() :: module()
  def coding_reconciliation_approval_facade do
    Application.get_env(
      @app,
      :coding_reconciliation_approval_facade,
      @default_coding_reconciliation_approval_facade
    )
  end

  @doc "Trusted public Shell facade used to read Apple Container unit evidence."
  @spec coding_reconciliation_shell_facade() :: module()
  def coding_reconciliation_shell_facade do
    Application.get_env(
      @app,
      :coding_reconciliation_shell_facade,
      @default_coding_reconciliation_shell_facade
    )
  end

  @doc "Artifact store used for immutable reconciliation envelopes."
  @spec coding_reconciliation_artifact_store() :: module()
  def coding_reconciliation_artifact_store do
    Application.get_env(
      @app,
      :coding_reconciliation_artifact_store,
      @default_coding_reconciliation_artifact_store
    )
  end

  @doc "Trusted test seam for bounded reconciliation observations."
  @spec coding_reconciliation_observer_module() :: module() | nil
  def coding_reconciliation_observer_module do
    Application.get_env(
      @app,
      :coding_reconciliation_observer_module,
      @default_coding_reconciliation_observer
    )
  end

  @doc "Trusted clock seam for deterministic reconciliation tests."
  @spec coding_reconciliation_clock() :: (-> term()) | module() | nil
  def coding_reconciliation_clock do
    Application.get_env(@app, :coding_reconciliation_clock, nil)
  end

  @doc """
  Trusted test seam for live coding-readiness observers.

  Production leaves this unset, which keeps readiness observers bound to the
  public Arbor facades. Tests may provide one code-owned module implementing
  the observer callbacks; task, context, and public readiness options cannot
  select it.
  """
  @spec coding_readiness_observer_module() :: module() | nil
  def coding_readiness_observer_module do
    Application.get_env(
      @app,
      :coding_readiness_observer_module,
      @default_coding_readiness_observer_module
    )
  end

  @doc false
  @spec coding_readiness_acp_module() :: module()
  def coding_readiness_acp_module do
    Application.get_env(@app, :coding_readiness_acp_module, @default_coding_readiness_acp_module)
  end

  @doc false
  @spec coding_readiness_actions_module() :: module()
  def coding_readiness_actions_module do
    Application.get_env(
      @app,
      :coding_readiness_actions_module,
      @default_coding_readiness_actions_module
    )
  end

  @doc false
  @spec coding_readiness_security_module() :: module()
  def coding_readiness_security_module do
    Application.get_env(
      @app,
      :coding_readiness_security_module,
      @default_coding_readiness_security_module
    )
  end

  @doc """
  MFA or 1-arity fun RecoveryCoordinator uses to resolve resume credentials.

  Production wires `{Arbor.Orchestrator.CodingRunRecovery, :resolve_coordinator_options}`
  which never opens a SigningAuthority. Missing config is fail-closed
  `:authentication_unavailable`.
  """
  @spec recovery_resume_options_resolver() :: term()
  def recovery_resume_options_resolver do
    Application.get_env(@app, :recovery_resume_options_resolver)
  end

  @doc """
  Base directory for coding-task pipeline manifests, status, and checkpoints.

  `Arbor.Orchestrator.CodingTaskExecutor` creates a deterministic, path-safe
  child directory for each task. Defaults to `$ARBOR_HOME/logs/coding_tasks`
  (or `~/.arbor/logs/coding_tasks` when `ARBOR_HOME` is unset). A configured
  or default directory is admitted only when it is owned by the current user
  and is neither group- nor world-writable; missing directories are created
  with mode `0700`.
  """
  @spec coding_pipeline_logs_root() :: String.t()
  def coding_pipeline_logs_root do
    case Application.get_env(@app, :coding_pipeline_logs_root) do
      path when is_binary(path) ->
        case String.trim(path) do
          "" -> default_coding_pipeline_logs_root()
          configured -> Path.expand(configured)
        end

      _ ->
        default_coding_pipeline_logs_root()
    end
  end

  @doc false
  @spec ensure_private_coding_pipeline_logs_root(String.t()) ::
          :ok | {:error, :invalid_coding_pipeline_logs_root}
  def ensure_private_coding_pipeline_logs_root(path) when is_binary(path) do
    case File.lstat(path, time: :posix) do
      {:ok, %File.Stat{type: :directory} = stat} ->
        assert_private_coding_logs_stat(stat)

      {:ok, _stat} ->
        {:error, :invalid_coding_pipeline_logs_root}

      {:error, :enoent} ->
        create_private_coding_pipeline_logs_root(path)

      {:error, _reason} ->
        {:error, :invalid_coding_pipeline_logs_root}
    end
  end

  def ensure_private_coding_pipeline_logs_root(_path),
    do: {:error, :invalid_coding_pipeline_logs_root}

  @doc false
  @spec admit_private_coding_pipeline_logs_root(String.t()) ::
          :ok | {:error, :invalid_coding_pipeline_logs_root | :enoent | :eio}
  def admit_private_coding_pipeline_logs_root(path) when is_binary(path) do
    case File.lstat(path, time: :posix) do
      {:ok, %File.Stat{type: :directory} = stat} ->
        assert_private_coding_logs_stat(stat)

      {:ok, _stat} ->
        {:error, :invalid_coding_pipeline_logs_root}

      {:error, :enoent} ->
        {:error, :enoent}

      {:error, :eio} ->
        {:error, :eio}

      {:error, _reason} ->
        {:error, :invalid_coding_pipeline_logs_root}
    end
  end

  def admit_private_coding_pipeline_logs_root(_path),
    do: {:error, :invalid_coding_pipeline_logs_root}

  @doc """
  Explicit trusted roots that may contain repositories for structured coding
  tasks. Missing or malformed configuration has no fallback and is rejected by
  `CodingTaskExecutor` before it invokes the pipeline.
  """
  @spec coding_repo_roots() ::
          {:ok, [String.t()]}
          | {:error, {:coding_roots_not_configured | :invalid_coding_roots, :repo}}
  def coding_repo_roots do
    configured_coding_roots(:coding_repo_roots, :repo)
  end

  @doc """
  Explicit trusted roots under which structured coding tasks may create Git
  worktrees. The executor uses the first canonical root when a task omits
  `worktree_base_dir`.
  """
  @spec coding_worktree_roots() ::
          {:ok, [String.t()]}
          | {:error, {:coding_roots_not_configured | :invalid_coding_roots, :worktree}}
  def coding_worktree_roots do
    configured_coding_roots(:coding_worktree_roots, :worktree)
  end

  @doc """
  Facade used for pipeline progress/cancel bookkeeping (`get/1`,
  `mark_abandoned/1`). Defaults to `Arbor.Orchestrator.PipelineStatus`.
  """
  @spec pipeline_status_module() :: module()
  def pipeline_status_module do
    Application.get_env(@app, :pipeline_status_module, @default_pipeline_status_module)
  end

  @doc """
  Public facade used to deliver coding-task controls to managed ACP sessions.

  Defaults to `Arbor.AI`, whose task-control API resolves exclusively by task
  and principal. Tests may inject a narrow facade implementing
  `acp_managed_deliver_task_control/4`.
  """
  @spec coding_task_control_facade() :: module()
  def coding_task_control_facade do
    Application.get_env(
      @app,
      :coding_task_control_facade,
      @default_coding_task_control_facade
    )
  end

  # ===========================================================================
  # Engine checkpoint persistence (code-owned store selection)
  # ===========================================================================

  # Preserves today's Application child + Checkpoint defaults exactly:
  # BufferedStore named `:arbor_orchestrator_checkpoints` with collection
  # `"orchestrator_checkpoints"`, process-lifetime honesty (not crash-durable).
  @default_engine_checkpoints [
    store: Arbor.Persistence.BufferedStore,
    store_name: :arbor_orchestrator_checkpoints,
    store_opts: [],
    start_store: true,
    store_child_opts: [collection: "orchestrator_checkpoints"],
    durability_class: :process_lifetime
  ]

  @allowed_durability_classes [
    :volatile,
    :process_lifetime,
    :application_restart,
    :node_restart
  ]

  @doc """
  Validated Engine checkpoint-store configuration (operator / Application env).

  Reads `config :arbor_orchestrator, :engine_checkpoints, [...]` and merges over
  the historical BufferedStore defaults. Malformed values fail closed with
  `{:error, reason}` rather than silently selecting another backend.

  Keys:

  - `:store` — backend module, or `nil` for explicit file-only mode
  - `:store_name` — Persistence store name atom
  - `:store_opts` — extra opts for `Arbor.Persistence.*`
  - `:start_store` — when true, Application supervises the backend child
  - `:store_child_opts` — opts for the supervised `start_link/1` child
  - `:durability_class` — honesty ceiling only (never elevates backend)

  Raises `ArgumentError` on invalid configuration (for live Config accessors).
  Prefer `fetch_engine_checkpoints/0` when you need a tagged error.
  """
  @spec engine_checkpoints() :: keyword()
  def engine_checkpoints do
    case fetch_engine_checkpoints() do
      {:ok, opts} ->
        opts

      {:error, reason} ->
        raise ArgumentError,
              "invalid :arbor_orchestrator :engine_checkpoints config: #{inspect(reason)}"
    end
  end

  @doc """
  Same as `engine_checkpoints/0` but returns `{:ok, opts}` or `{:error, reason}`.
  """
  @spec fetch_engine_checkpoints() :: {:ok, keyword()} | {:error, term()}
  def fetch_engine_checkpoints do
    raw = Application.get_env(@app, :engine_checkpoints, [])
    fetch_engine_checkpoints(raw)
  end

  @doc """
  Validates explicit Engine checkpoint-store input as data only.

  Uses the same normalization as `fetch_engine_checkpoints/0`, without reading
  Application env or loading store modules. It does not admit a backend at
  runtime or prove durability.
  """
  @spec fetch_engine_checkpoints(term()) :: {:ok, keyword()} | {:error, term()}
  def fetch_engine_checkpoints(raw) do
    normalize_engine_checkpoints(raw)
  end

  @doc """
  Keyword options suitable for `Engine.Checkpoint` load/persist/write/cleanup.

  Subset of `engine_checkpoints/0` that Checkpoint's store resolver accepts:
  `:store`, `:store_name`, `:store_opts`, and optional `:durability_class`.
  Does not include Application supervision keys (`:start_store`,
  `:store_child_opts`).
  """
  @spec engine_checkpoint_store_opts() :: keyword()
  def engine_checkpoint_store_opts do
    case fetch_engine_checkpoint_store_opts() do
      {:ok, opts} ->
        opts

      {:error, reason} ->
        raise ArgumentError,
              "invalid :arbor_orchestrator :engine_checkpoints config: #{inspect(reason)}"
    end
  end

  @doc """
  Tagged form of `engine_checkpoint_store_opts/0`.
  """
  @spec fetch_engine_checkpoint_store_opts() :: {:ok, keyword()} | {:error, term()}
  def fetch_engine_checkpoint_store_opts do
    with {:ok, cps} <- fetch_engine_checkpoints() do
      opts =
        [
          store: Keyword.fetch!(cps, :store),
          store_name: Keyword.fetch!(cps, :store_name),
          store_opts: Keyword.fetch!(cps, :store_opts)
        ]

      opts =
        case Keyword.get(cps, :durability_class) do
          nil -> opts
          class -> Keyword.put(opts, :durability_class, class)
        end

      # File-only: Checkpoint treats store: nil specially; drop unused name/opts
      # noise only when store is nil? Keep name for consistency with explicit nil
      # mode tests that still pass store: nil alone.
      {:ok, opts}
    end
  end

  defp normalize_engine_checkpoints(raw) do
    cond do
      is_nil(raw) ->
        {:ok, @default_engine_checkpoints}

      not is_list(raw) or not Keyword.keyword?(raw) ->
        {:error, :not_keyword}

      true ->
        # Keyword.merge keeps explicit `store: nil` from raw over the default module.
        merged = Keyword.merge(@default_engine_checkpoints, raw)
        validate_engine_checkpoints(merged)
    end
  end

  defp validate_engine_checkpoints(opts) when is_list(opts) do
    store = Keyword.get(opts, :store)
    store_name = Keyword.get(opts, :store_name)
    store_opts = Keyword.get(opts, :store_opts)
    start_store = Keyword.get(opts, :start_store)
    store_child_opts = Keyword.get(opts, :store_child_opts)
    durability_class = Keyword.get(opts, :durability_class)

    cond do
      not (is_atom(store) or is_nil(store)) ->
        {:error, :store_not_atom_or_nil}

      not is_atom(store_name) ->
        {:error, :store_name_not_atom}

      not is_list(store_opts) or not Keyword.keyword?(store_opts) ->
        {:error, :store_opts_not_keyword}

      not is_boolean(start_store) ->
        {:error, :start_store_not_boolean}

      not is_list(store_child_opts) or not Keyword.keyword?(store_child_opts) ->
        {:error, :store_child_opts_not_keyword}

      not is_nil(durability_class) and durability_class not in @allowed_durability_classes ->
        {:error, :invalid_durability_class}

      true ->
        # Reject unknown top-level keys so typos fail closed instead of being ignored.
        allowed = [
          :store,
          :store_name,
          :store_opts,
          :start_store,
          :store_child_opts,
          :durability_class
        ]

        unknown =
          opts
          |> Keyword.keys()
          |> Enum.reject(&(&1 in allowed))

        cond do
          unknown != [] ->
            {:error, {:unknown_keys, unknown}}

          true ->
            # store_name is the code-owned operation target. A conflicting
            # store_child_opts[:name] would start the child under a different
            # registration than Engine/Checkpoint use for put/get/delete.
            case store_child_name_ok?(store_name, store_child_opts) do
              :ok ->
                # Normalize: always pin child :name to store_name (no silent drift).
                normalized_child_opts = Keyword.put(store_child_opts, :name, store_name)
                {:ok, Keyword.put(opts, :store_child_opts, normalized_child_opts)}

              {:error, _} = error ->
                error
            end
        end
    end
  end

  defp store_child_name_ok?(store_name, store_child_opts) do
    case Keyword.get(store_child_opts, :name) do
      nil ->
        :ok

      ^store_name ->
        :ok

      other ->
        {:error, {:store_child_name_conflict, other, store_name}}
    end
  end

  defp default_coding_pipeline_path do
    candidates =
      case :code.priv_dir(@app) do
        path when is_list(path) ->
          [Path.join(to_string(path), @coding_pipeline_relpath)]

        _ ->
          []
      end ++
        [
          Path.expand("apps/arbor_orchestrator/priv/#{@coding_pipeline_relpath}"),
          Path.expand("priv/#{@coding_pipeline_relpath}")
        ]

    Enum.find(candidates, List.first(candidates), &File.exists?/1)
  end

  defp default_coding_pipeline_logs_root do
    Path.join([arbor_data_home(), "logs", "coding_tasks"])
  end

  defp arbor_data_home do
    case System.get_env("ARBOR_HOME") do
      home when is_binary(home) and home != "" -> Path.expand(home)
      _ -> Path.expand("~/.arbor")
    end
  end

  defp create_private_coding_pipeline_logs_root(path) do
    case File.mkdir_p(path) do
      :ok ->
        case File.chmod(path, 0o700) do
          :ok ->
            case File.lstat(path, time: :posix) do
              {:ok, %File.Stat{type: :directory} = stat} ->
                assert_private_coding_logs_stat(stat)

              _other ->
                {:error, :invalid_coding_pipeline_logs_root}
            end

          {:error, _reason} ->
            {:error, :invalid_coding_pipeline_logs_root}
        end

      {:error, _reason} ->
        {:error, :invalid_coding_pipeline_logs_root}
    end
  end

  defp assert_private_coding_logs_stat(%File.Stat{uid: uid, mode: mode})
       when is_integer(uid) and is_integer(mode) do
    case current_euid() do
      {:ok, euid} when euid == uid and Bitwise.band(mode, 0o022) == 0 ->
        :ok

      _other ->
        {:error, :invalid_coding_pipeline_logs_root}
    end
  end

  defp assert_private_coding_logs_stat(_stat),
    do: {:error, :invalid_coding_pipeline_logs_root}

  @euid_probe_retries 4

  defp current_euid do
    case Process.get({__MODULE__, :euid}) do
      uid when is_integer(uid) ->
        {:ok, uid}

      _other ->
        case probe_euid() do
          {:ok, uid} = ok ->
            Process.put({__MODULE__, :euid}, uid)
            ok

          :error ->
            :error
        end
    end
  end

  defp probe_euid do
    probe_euid_attempt(System.tmp_dir!(), @euid_probe_retries)
  end

  defp probe_euid_attempt(_dir, 0), do: :error

  defp probe_euid_attempt(dir, remaining) when remaining > 0 do
    name = ".arbor-euid-" <> Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)
    path = Path.join(dir, name)

    case :file.open(String.to_charlist(path), [:write, :binary, :raw, :exclusive]) do
      {:ok, io} ->
        _ = :file.close(io)

        try do
          case File.lstat(path, time: :posix) do
            {:ok, %File.Stat{uid: uid}} when is_integer(uid) -> {:ok, uid}
            _other -> :error
          end
        after
          _ = File.rm(path)
        end

      {:error, :eexist} ->
        probe_euid_attempt(dir, remaining - 1)

      {:error, _reason} ->
        :error
    end
  end

  defp configured_coding_roots(key, kind) do
    case Application.fetch_env(@app, key) do
      :error ->
        {:error, {:coding_roots_not_configured, kind}}

      {:ok, roots} when is_list(roots) and roots != [] ->
        normalize_configured_roots(roots, kind)

      {:ok, _invalid} ->
        {:error, {:invalid_coding_roots, kind}}
    end
  end

  defp normalize_configured_roots(roots, kind) do
    Enum.reduce_while(roots, {:ok, []}, fn root, {:ok, acc} ->
      case normalize_configured_root(root) do
        {:ok, normalized} -> {:cont, {:ok, [normalized | acc]}}
        :error -> {:halt, {:error, {:invalid_coding_roots, kind}}}
      end
    end)
    |> case do
      {:ok, normalized} -> {:ok, normalized |> Enum.reverse() |> Enum.uniq()}
      {:error, _} = error -> error
    end
  end

  defp normalize_configured_root(root) when is_binary(root) do
    if String.valid?(root) do
      trimmed = String.trim(root)

      if trimmed != "" and Path.type(trimmed) == :absolute and Path.expand(trimmed) != "/" do
        {:ok, trimmed}
      else
        :error
      end
    else
      :error
    end
  end

  defp normalize_configured_root(_root), do: :error
end
