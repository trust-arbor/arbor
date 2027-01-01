defmodule Arbor.Agent.Config do
  @moduledoc """
  Application configuration for the Arbor.Agent library.

  Follows the per-library Config convention: one function per setting, reading
  from `Application.get_env/3` with safe defaults.

  ## Task executors

  Structured orchestration tasks select an executor by `kind`. Configuration
  maps kind strings (or atoms) to modules implementing
  `Arbor.Contracts.Agent.TaskExecutor`.

      config :arbor_agent,
        default_task_executor: Arbor.Agent.Orchestration.TaskRunner,
        executor_callback_timeout_ms: 250,
        executor_readiness_timeout_ms: 35_000,
        executor_finalization_timeout_ms: 2_000,
        task_executors: %{
          "coding_change" => MyApp.CodingPipelineExecutor
        }

  Plain strings and unkinded maps use `default_task_executor/0`.
  Without an explicit runner override, both the default and kinded paths use
  the JSON-clean TaskExecutor boundary. Unknown, blank, unavailable, or
  invalid configured executors fail closed. Optional progress/cancel callbacks
  are bounded by `executor_callback_timeout_ms/0`. Pre-dispatch readiness
  projection uses the separate `executor_readiness_timeout_ms/0` budget so a
  multi-step coding readiness probe is not killed by the short status/cancel
  bound. Required terminal artifact finalization uses the separate
  `executor_finalization_timeout_ms/0` bound.

  Production root wiring maps structured kinds (for example `"coding_change"`)
  to concrete TaskExecutor modules in the umbrella `config/config.exs`. This
  library must not hard-depend on higher-level executor modules; resolve them
  only via `task_executors` configuration.

  """

  @app :arbor_agent

  @doc "Trusted public executor facade for SimpleAgent tools; absence never permits direct action execution."
  def simple_agent_executor,
    do: Application.get_env(@app, :simple_agent_executor, Module.concat([Arbor, Orchestrator]))

  @default_legacy_agents_dir ".arbor/agents"
  @default_task_executor Arbor.Agent.Orchestration.TaskRunner
  # Best-effort bound for optional task_status/2 and cancel_task/2 callbacks.
  # Short on purpose: hung executors must not freeze status or cancellation.
  @default_executor_callback_timeout_ms 250
  # Pre-dispatch readiness projection may run multi-step coding probes. Full
  # Apple Container admission can consume its 30-second sub-deadline, so keep
  # explicit headroom below the 45-second MCP transport ceiling.
  @default_executor_readiness_timeout_ms 35_000
  # Terminal artifact publication may write a bounded file and is mandatory for
  # executors that opt in, so it gets a larger but still finite deadline.
  @default_executor_finalization_timeout_ms 2_000

  @doc """
  Model for the context compactor's narrative summaries, or `nil` when unset.

  `Arbor.Agent.ContextCompactor` resolves an explicit `:compaction_model`
  option first, then this setting, then `config :arbor_ai, :default_model`.
  """
  @spec compaction_model() :: String.t() | nil
  def compaction_model, do: Application.get_env(@app, :compaction_model)

  @doc """
  Provider for the context compactor's narrative summaries, or `nil` when unset.

  Resolved like `compaction_model/0`, falling back to
  `config :arbor_ai, :default_provider`.
  """
  @spec compaction_provider() :: atom() | String.t() | nil
  def compaction_provider, do: Application.get_env(@app, :compaction_provider)

  @doc "Fixed supervised owner for opt-in conversation delivery workers."
  def conversation_task_supervisor, do: Arbor.Agent.Orchestration.TaskSupervisor

  @doc "Public Actions catalogue used to resolve executor action names."
  @spec actions_module() :: module()
  def actions_module do
    Application.get_env(@app, :actions_module, Arbor.Actions.Catalog)
  end

  @doc """
  Default executor used for plain string tasks and legacy maps without `kind`.

  Prefer `validated_default_task_executor/0` before spawning work.
  """
  @spec default_task_executor() :: module()
  def default_task_executor do
    Application.get_env(@app, :default_task_executor, @default_task_executor)
  end

  @doc """
  Resolve and validate the default task executor module.

  ## Returns

    * `{:ok, module}` when a loadable module exporting `run/3` is configured
    * `{:error, {:invalid_default_task_executor, value}}` otherwise
  """
  @spec validated_default_task_executor() ::
          {:ok, module()} | {:error, {:invalid_default_task_executor, term()}}
  def validated_default_task_executor do
    module = default_task_executor()

    case validate_executor_module(module, "default") do
      {:ok, ^module} ->
        {:ok, module}

      {:error, {:invalid_task_executor, _kind, value}} ->
        {:error, {:invalid_default_task_executor, value}}
    end
  end

  @doc """
  Timeout (ms) for best-effort executor `task_status/2` and `cancel_task/2`
  callbacks invoked by TaskStore.

  Callbacks run under the task supervisor and are killed on timeout so a hung
  executor cannot freeze status probes or block cancellation.
  """
  @spec executor_callback_timeout_ms() :: pos_integer()
  def executor_callback_timeout_ms do
    case Application.get_env(
           @app,
           :executor_callback_timeout_ms,
           @default_executor_callback_timeout_ms
         ) do
      ms when is_integer(ms) and ms > 0 -> ms
      _ -> @default_executor_callback_timeout_ms
    end
  end

  @doc """
  Timeout (ms) for pre-dispatch executor `project_dispatch_readiness/3` callbacks.

  Separate from `executor_callback_timeout_ms/0` so multi-step coding readiness
  projection is not killed by the short TaskStore status/cancel budget. Invalid
  or non-positive config falls back to this dedicated default only.
  """
  @spec executor_readiness_timeout_ms() :: pos_integer()
  def executor_readiness_timeout_ms do
    case Application.get_env(
           @app,
           :executor_readiness_timeout_ms,
           @default_executor_readiness_timeout_ms
         ) do
      ms when is_integer(ms) and ms > 0 -> ms
      _ -> @default_executor_readiness_timeout_ms
    end
  end

  @doc """
  Timeout (ms) for an opted-in executor's mandatory `finalize_task/4` callback.

  Finalization runs after terminal steering reconciliation and before TaskStore
  publishes a successful result. A timeout fails the outer task rather than
  silently dropping required terminal evidence.
  """
  @spec executor_finalization_timeout_ms() :: pos_integer()
  def executor_finalization_timeout_ms do
    case Application.get_env(
           @app,
           :executor_finalization_timeout_ms,
           @default_executor_finalization_timeout_ms
         ) do
      ms when is_integer(ms) and ms > 0 -> ms
      _ -> @default_executor_finalization_timeout_ms
    end
  end

  @doc """
  Configured map of task kind => executor module.

  Accepts a map or keyword list from application env. Keys may be strings or
  atoms; lookup normalizes them.
  """
  @spec task_executors() :: map()
  def task_executors do
    configured =
      case Application.get_env(@app, :task_executors, %{}) do
        executors when is_map(executors) -> executors
        executors when is_list(executors) -> Map.new(executors)
        _ -> %{}
      end

    configured
  end

  @doc """
  Resolve the executor module for a structured task kind.

  ## Returns

    * `{:ok, module}` when a loadable module exporting `run/3` is configured
    * `{:error, :blank_task_kind}` for empty kinds
    * `{:error, :invalid_task_kind}` for non-string/non-atom kinds
    * `{:error, {:unsupported_task_kind, kind}}` when no mapping exists
    * `{:error, {:invalid_task_executor, kind, value}}` when the mapping is not
      a valid `run/3` module

  Never falls back to the default chat executor.
  """
  @spec task_executor(term()) ::
          {:ok, module()}
          | {:error,
             :blank_task_kind
             | :invalid_task_kind
             | {:unsupported_task_kind, String.t()}
             | {:invalid_task_executor, String.t(), term()}}
  def task_executor(kind) do
    with {:ok, normalized} <- normalize_kind(kind) do
      case lookup_executor(task_executors(), normalized) do
        nil ->
          {:error, {:unsupported_task_kind, normalized}}

        module ->
          validate_executor_module(module, normalized)
      end
    end
  end

  @doc false
  @spec normalize_kind(term()) ::
          {:ok, String.t()} | {:error, :blank_task_kind | :invalid_task_kind}
  def normalize_kind(kind) when is_binary(kind) do
    case String.trim(kind) do
      "" -> {:error, :blank_task_kind}
      normalized -> {:ok, normalized}
    end
  end

  def normalize_kind(kind) when is_atom(kind) and not is_nil(kind) do
    kind
    |> Atom.to_string()
    |> normalize_kind()
  end

  def normalize_kind(_kind), do: {:error, :invalid_task_kind}

  @doc """
  Module the Executor uses to gather an intent's auth verdict.

  Defaults to `Arbor.Trust` so mintable-but-unheld URIs can be minted and
  `:ask` can return `{:ok, :pending_approval, id}`. `Arbor.Security.authorize/4`
  only checks already-held capabilities and would skip that park path.

  A configured module must export `authorize/4`. Anything else falls back to
  Trust (fail closed to the real kernel, never open).
  """
  @spec executor_authorizer() :: module()
  def executor_authorizer do
    case Application.get_env(@app, :executor_authorizer, Arbor.Trust) do
      mod when is_atom(mod) and not is_nil(mod) ->
        if Code.ensure_loaded?(mod) and function_exported?(mod, :authorize, 4) do
          mod
        else
          Arbor.Trust
        end

      _ ->
        Arbor.Trust
    end
  end

  @doc """
  Module the Executor uses to wait for a parked HITL response.

  Defaults to `Arbor.Comms`. A configured module must export
  `await_interaction_response/3`; anything else falls back to Comms.
  """
  @spec executor_interaction_await() :: module()
  def executor_interaction_await do
    case Application.get_env(@app, :executor_interaction_await, Arbor.Comms) do
      mod when is_atom(mod) and not is_nil(mod) ->
        if Code.ensure_loaded?(mod) and
             function_exported?(mod, :await_interaction_response, 3) do
          mod
        else
          Arbor.Comms
        end

      _ ->
        Arbor.Comms
    end
  end

  @doc """
  Directory scanned for legacy `.agent.json` profile files.

  Always returns an absolute path. Production default is
  `<cwd>/.arbor/agents`. Tests may set `:legacy_agents_dir` to an
  absolute temporary directory. A trusted relative override is expanded
  against the process CWD; blank or non-binary values, and values that
  cannot be expanded to an absolute path, fall back to the production
  default.
  """
  @spec legacy_agents_dir() :: String.t()
  def legacy_agents_dir do
    case Application.get_env(@app, :legacy_agents_dir) do
      dir when is_binary(dir) ->
        case String.trim(dir) do
          "" -> default_legacy_agents_dir()
          trimmed -> absolute_legacy_agents_dir(trimmed)
        end

      _other ->
        default_legacy_agents_dir()
    end
  end

  defp absolute_legacy_agents_dir(dir) do
    expanded = Path.expand(dir)

    if Path.type(expanded) == :absolute do
      expanded
    else
      default_legacy_agents_dir()
    end
  end

  defp default_legacy_agents_dir do
    Path.expand(@default_legacy_agents_dir)
  end

  defp lookup_executor(executors, kind) when is_map(executors) and is_binary(kind) do
    Map.get(executors, kind) ||
      Enum.find_value(executors, fn
        {key, value} when is_atom(key) ->
          if Atom.to_string(key) == kind, do: value

        {key, value} when is_binary(key) ->
          if String.trim(key) == kind, do: value

        _ ->
          nil
      end)
  end

  defp lookup_executor(_executors, _kind), do: nil

  defp validate_executor_module(module, kind) when is_atom(module) do
    cond do
      is_nil(module) ->
        {:error, {:invalid_task_executor, kind, module}}

      not Code.ensure_loaded?(module) ->
        {:error, {:invalid_task_executor, kind, module}}

      not function_exported?(module, :run, 3) ->
        {:error, {:invalid_task_executor, kind, module}}

      true ->
        {:ok, module}
    end
  end

  defp validate_executor_module(other, kind) do
    {:error, {:invalid_task_executor, kind, other}}
  end
end
