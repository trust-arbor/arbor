defmodule Arbor.Shell do
  @moduledoc """
  Safe shell command execution for the Arbor platform.

  Arbor.Shell provides two distinct execution surfaces:

  * **`execute/2`** — native host command execution with sandbox modes,
    timeout handling, and observability through signals.
  * **`execute_spawn_capable/3`** — trusted-system Mix tool execution inside an
    admitted validation-runtime unit (descendant-spawning workloads). Requires a
    closed `:unit_owner` binding from source-owned validation lineage. The
    boot-pinned runtime is Apple Container in this slice.

  Generic agent APIs require canonical cwd plus current signed filesystem
  grants and the configured Trust-aware filesystem authorizer. macOS uses a
  mandatory OS policy; other platforms refuse with
  `{:agent_containment_unavailable, :platform_not_qualified}`. Legacy sandbox
  options cannot disable that boundary. See `docs/arbor/AGENT_SHELL_CONTAINMENT.md`.

  ## Native execution (`execute/2`)

      {:ok, result} = Arbor.Shell.execute("ls -la", timeout: 5000)
      IO.puts(result.stdout)

  ### Sandbox modes (native host only)

  | Mode | Description |
  |------|-------------|
  | `:none` | No restrictions — use with caution |
  | `:basic` | Blocks dangerous commands (`rm -rf`, sudo, etc.) |
  | `:strict` | Allowlist only — very limited commands |

  ### Native examples

      {:ok, result} = Arbor.Shell.execute("echo hello")
      {:ok, result} = Arbor.Shell.execute("ls", sandbox: :strict)
      {:ok, result} = Arbor.Shell.execute("git status", cwd: "/path/to/repo")

  ## Spawn-capable execution (`execute_spawn_capable/3`)

  Runs a validated Mix wrapper path inside a journal-reserved validation unit
  (Apple Container in this slice). Callers must pass closed filesystem
  projections and a complete `:unit_owner` map (`validation_resource_id`,
  `workspace_id`, `task_id`, `principal_id`) obtained from the source-owned
  validation resource — never from arbitrary action context.

  ## Unit inventory

  `apple_container_unit_inventory/1` returns a bounded, JSON-clean, redacted
  view of active unit-intent journal rows (complete/truncated status, segment-safe
  `resource_id`, domain-separated `source_record_digest`). It never exposes
  journal tokens, paths, PIDs, references, or raw provider output.

  ## Signals

  Shell emits signals for observability:

  - `{:shell, :command_started, %{command: ..., execution_id: ...}}`
  - `{:shell, :command_completed, %{execution_id: ..., exit_code: ..., timed_out: ..., killed: ..., output_limit_exceeded: ..., output_truncated: ...}}`
  - `{:shell, :command_failed, %{execution_id: ..., reason: ...}}`
  """

  @behaviour Arbor.Contracts.API.Shell

  alias Arbor.Shell.{
    AgentContainment,
    AppleContainerUnitDrainCoordinator,
    AppleContainerUnitJournal,
    CapShell,
    ExecutablePolicy,
    ExecutionRegistry,
    ExecutionWorker,
    Executor,
    HandleRelativeInode,
    LinuxDependencyBaselineAuthority,
    LinuxDependencyBaselineBuilder,
    LinuxDependencyBaselineFilesystem,
    OwnedTreeRegistry,
    PortSession,
    RegularTreeInventory,
    Sandbox,
    Sha256Digest,
    SpawnCapableArgvLimits,
    SpawnCapableTimeout,
    TrustedBuild,
    RuntimeConfigLoader,
    TrustedPath,
    ValidationRuntime
  }

  alias Arbor.Signals

  @default_sandbox :basic

  @doc """
  Read the current native launcher and loaded agent-enforcement identity.

  Returns a JSON-clean bounded snapshot for qualification staleness checks.
  The native digest is read from a stable opened-file/path observation; it is
  not an execution attestation or a promise that a later launch cannot change.
  Unavailable authorizer, modules, launcher, or an unstable read fails closed.
  """
  @spec agent_execution_identity() ::
          {:ok, map()} | {:error, :agent_execution_identity_unavailable}
  defdelegate agent_execution_identity(), to: Arbor.Shell.AgentExecutionIdentity, as: :snapshot

  @doc """
  Build a bounded regular-file and directory inventory of one explicit source tree.

  Takes only one argument: an absolute canonical non-root directory path.
  Fixed internal ceilings apply; callers cannot pass limits. Returns a
  JSON-clean document of relative paths, modes, sizes, SHA-256 digests, and
  leading-byte prefixes. It never follows symlinks and never returns
  authority, process, or identity fields.
  """
  @spec inventory_regular_tree(term()) :: {:ok, map()} | {:error, term()}
  def inventory_regular_tree(source_root), do: RegularTreeInventory.inventory(source_root)

  @doc """
  Build and validate an evidence-only Linux dependency-baseline document.

  The caller supplies the source root and all manifest metadata explicitly.
  This operation only reads the source tree and returns the canonical document
  plus the core's compact receipt; it never installs files or infers authority.
  """
  @spec build_linux_dependency_baseline(term(), term()) ::
          {:ok, %{manifest: map(), entries: [map()]}, map()} | {:error, term()}
  def build_linux_dependency_baseline(source_root, metadata),
    do: LinuxDependencyBaselineBuilder.build(source_root, metadata)

  @spec build_linux_dependency_baseline(term(), term(), keyword()) ::
          {:ok, %{manifest: map(), entries: [map()]}, map()} | {:error, term()}
  def build_linux_dependency_baseline(source_root, metadata, opts)
      when is_list(opts) do
    LinuxDependencyBaselineBuilder.build(source_root, metadata, opts)
  end

  def build_linux_dependency_baseline(_source_root, _metadata, _opts),
    do: {:error, :invalid_options}

  @doc """
  Canonical Linux dependency-baseline tree digest of one explicit source tree.

  Applies the closed guest-platform native-artifact check. Does not require
  image or mix.lock metadata and never writes files.
  """
  @spec linux_dependency_baseline_tree_digest(term(), term()) ::
          {:ok, String.t()} | {:error, term()}
  def linux_dependency_baseline_tree_digest(source_root, platform),
    do: LinuxDependencyBaselineBuilder.tree_digest(source_root, platform)

  @doc false
  @spec read_verified_regular_file(String.t(), pos_integer()) ::
          {:ok, binary()} | {:error, term()}
  def read_verified_regular_file(path, max_bytes)
      when is_binary(path) and is_integer(max_bytes) and max_bytes > 0 do
    LinuxDependencyBaselineFilesystem.read_regular_file(path, max_bytes)
  end

  def read_verified_regular_file(_path, _max_bytes), do: {:error, :invalid_regular_file}

  @doc false
  @spec apply_handle_relative_inode(term()) ::
          {:ok, map()} | {:error, atom()} | {:error, {:retained_ambiguity, atom(), map()}}
  def apply_handle_relative_inode(request), do: HandleRelativeInode.apply(request)

  @doc false
  def __test_set_linux_dependency_baseline_before_open_hook__(fun)
      when is_function(fun, 1) or is_nil(fun) do
    LinuxDependencyBaselineFilesystem.__test_set_before_open_hook__(fun)
  end

  # ===========================================================================
  # Public API — Output ceiling bounds (single source of truth for callers)
  # ===========================================================================

  @doc """
  Normalize a requested `:max_output_bytes` value.

  Positive integers are clamped to the system hard maximum
  (`max_output_bytes_limit/0`, 16 MiB). Invalid or non-positive values fall
  back to the executor default (8 MiB). This is the public facade over
  `Arbor.Shell.Executor` — other libraries must not import the Executor.
  """
  @spec normalize_max_output_bytes(term()) :: pos_integer()
  def normalize_max_output_bytes(n), do: Executor.normalize_max_output_bytes(n)

  @doc """
  Non-bypassable system hard maximum for retained merged-stdout bytes (16 MiB).
  """
  @spec max_output_bytes_limit() :: pos_integer()
  def max_output_bytes_limit, do: Executor.max_output_bytes_limit()

  @doc """
  Non-bypassable system hard maximum for standard spawn-capable timeouts (ms).

  Public facade over `Arbor.Shell.SpawnCapableTimeout`. Returns the
  `:standard` profile ceiling (600_000 ms). Coding validation profiles and
  action cores that do not select `:intensive` must derive their ceilings from
  this bound so they cannot advertise a timeout that Apple Container admission
  rejects. Values above this ceiling fail closed without clamping.

  For a closed profile-aware ceiling, call `spawn_capable_max_timeout_ms/1`.
  """
  @spec spawn_capable_max_timeout_ms() :: pos_integer()
  def spawn_capable_max_timeout_ms, do: SpawnCapableTimeout.max_timeout_ms()

  @doc """
  Non-bypassable system hard maximum for a closed spawn-capable resource profile.

  Accepts only the closed resource-profile atoms already used by
  `execute_spawn_capable/3` (`:standard` | `:intensive`):

    * `:standard` — 600_000 ms
    * `:intensive` — 1_200_000 ms

  Returns `{:ok, ms}` or `{:error, :invalid_resource_profile}`. Higher libraries
  must not invent additional profiles or numeric overrides.
  """
  @spec spawn_capable_max_timeout_ms(term()) ::
          {:ok, pos_integer()} | {:error, :invalid_resource_profile}
  def spawn_capable_max_timeout_ms(profile), do: SpawnCapableTimeout.max_timeout_ms(profile)

  @doc """
  Non-bypassable maximum argument count for one spawn-capable execution.

  Producers that prepend fixed arguments must subtract those entries from this
  Shell-owned ceiling rather than duplicate the current numeric value.
  """
  @spec spawn_capable_max_command_args() :: pos_integer()
  def spawn_capable_max_command_args, do: SpawnCapableArgvLimits.max_command_args()

  @doc "Non-bypassable maximum UTF-8 byte size for one spawn-capable argument."
  @spec spawn_capable_max_command_arg_bytes() :: pos_integer()
  def spawn_capable_max_command_arg_bytes, do: SpawnCapableArgvLimits.max_command_arg_bytes()

  # ===========================================================================
  # Public API — Compound shell (CapShell) feature gate
  # ===========================================================================

  @compound_shell_unavailable {:compound_shell_unavailable, :security_boundary_incomplete}

  @doc """
  Whether compound-shell routing is configured as enabled.

  Reads `Application.get_env(:arbor_shell, :compound_shell_enabled)`. **Defaults
  to `false` (fail-closed)** when the key is absent.

  **Intentional security API break:** even when an operator sets
  `config :arbor_shell, compound_shell_enabled: true`, CapShell does **not**
  execute compound commands. Configuration is informational only and **cannot**
  re-enable the retired prototype. Agent-authorized boundaries reject compounds
  unconditionally regardless of this flag (see `authorize/3`,
  `authorize_and_execute/3` and friends). See `Arbor.Shell.CapShell` for the
  missing upstream contracts.

  Other libraries (e.g. `Arbor.Actions.Shell`) must call this facade rather than
  re-reading Application env with their own default.
  """
  @spec compound_shell_enabled?() :: boolean()
  def compound_shell_enabled? do
    Application.get_env(:arbor_shell, :compound_shell_enabled, false) == true
  end

  @doc """
  Whether `command` contains shell metacharacters that mark it as compound
  (sequencing/background `;`/`&`/`&&`/`||`, grouping, pipes, substitution,
  or redirection).

  Public facade over `Arbor.Shell.Sandbox.compound?/1`. Other libraries
  (e.g. `Arbor.Actions.Shell`) must call this rather than importing Sandbox.
  """
  @spec compound_command?(String.t()) :: boolean()
  def compound_command?(command) when is_binary(command), do: Sandbox.compound?(command)

  @doc """
  Validate and bind a generic agent-authored command to the closed direct-argv
  policy.

  This check runs before authorization at every agent shell boundary. Only a
  fixed set of non-dispatching utilities is accepted; shell interpreters,
  language runtimes, command wrappers, generic Git/Mix execution, noncanonical
  executable paths, and non-empty child environments are rejected. The
  requested sandbox level cannot widen the policy.

  Compound syntax returns the same stable CapShell-unavailable error used by
  the retired compound entry points.
  """
  @spec prepare_agent_command(term(), term()) :: {:ok, map()} | {:error, term()}
  def prepare_agent_command(command, opts \\ []) do
    case Sandbox.prepare_agent_command(command, opts) do
      {:error, :compound_command} -> {:error, @compound_shell_unavailable}
      other -> other
    end
  end

  @doc """
  Legacy agent execution entry retained as an explicit fail-closed boundary.

  Shape validation alone is not authority, so this function never launches a
  process. Agent-facing adapters must authorize at a higher Trust-aware layer
  and then use the trusted-system direct API internally, or configure the
  injected authorizer used by `authorize_and_execute/3`.
  """
  @spec execute_agent_command(term(), term()) :: {:error, :agent_authority_required}
  def execute_agent_command(_command, _opts \\ []), do: {:error, :agent_authority_required}

  @doc false
  @spec execute_bound_agent_command(term(), term(), term()) ::
          {:error, :agent_authority_required}
  def execute_bound_agent_command(_command, _prepared, _opts),
    do: {:error, :agent_authority_required}

  @doc """
  Fail-closed compound-shell entry (public facade over `Arbor.Shell.CapShell`).

  **Intentional security API break:** always returns
  `{:error, {:compound_shell_unavailable, :security_boundary_incomplete}}`
  without parsing, session creation, process launch, filesystem access, or
  adapter dispatch. Accepts any terms (including malformed arguments) and never
  raises. Does **not** fall back to an unchecked shell or the bounded
  single-command executor.

  Agent-authorized boundaries reject compound commands before auth/allowlist
  work; this entry remains for direct CapShell-shaped callers.
  """
  @spec execute_compound_with_capabilities(term(), term(), term()) ::
          {:error, {:compound_shell_unavailable, :security_boundary_incomplete}}
  def execute_compound_with_capabilities(agent_id \\ nil, command \\ nil, opts \\ [])

  def execute_compound_with_capabilities(agent_id, command, opts) do
    # Direct callers cannot bypass the fail-closed gate — CapShell.run/3 never
    # parses or launches, including for malformed terms. Project the stable
    # error without reshaping.
    CapShell.run(agent_id, command, opts)
  end

  # ===========================================================================
  # Public API — Authorized versions (for agent callers)
  # ===========================================================================

  @doc """
  Execute a shell command with authorization check.

  First binds the command to the closed direct-executable policy, then delegates
  the exact principal, command, and prepared identity to the operator-configured
  `:arbor_shell, :agent_authorizer`. There is no low-level capability-only
  default because that would bypass higher Trust policy. Missing or invalid
  authorizer configuration fails closed.

  ## Parameters

  - `agent_id` - The agent's ID for capability lookup
  - `command` - The shell command to execute
  - `opts` - Direct execution options; non-empty `:env` is rejected,
    `sandbox: :none` cannot widen the agent policy, and the child environment
    is always cleared (ambient VM variables are not inherited)

  ## Returns

  - `{:ok, result}` - Command executed successfully
  - `{:error, :unauthorized}` - Agent lacks the required capability
  - `{:ok, :pending_approval, proposal_id}` - Requires escalation approval
  - `{:error, reason}` - Other execution errors

  ## Examples

      {:ok, result} = Arbor.Shell.authorize_and_execute("agent_001", "ls -la")
      {:error, :unauthorized} = Arbor.Shell.authorize_and_execute("agent_002", "echo denied")
      {:error, {:agent_executable_not_allowed, "sh"}} =
        Arbor.Shell.authorize_and_execute("agent_001", "sh -c true")
  """
  @spec authorize_and_execute(String.t(), String.t(), keyword()) ::
          {:ok, map()}
          | {:ok, :pending_approval, String.t()}
          | {:error, :unauthorized | :timeout | term()}
          | {:error, {:compound_shell_unavailable, :security_boundary_incomplete}}
  # H6: Pass command context into authorize/4 opts so the reflex pipeline
  # can evaluate command-aware rules (e.g., blocking `rm -rf /`).
  def authorize_and_execute(agent_id, command, opts \\ []) do
    authorize_and_dispatch(agent_id, command, opts, fn prepared, execution_opts ->
      execute_prepared_agent_command(command, prepared, execution_opts)
    end)
  end

  @doc """
  Execute an async shell command with authorization check.

  Same as `authorize_and_execute/3` but for async execution.
  """
  @spec authorize_and_execute_async(String.t(), String.t(), keyword()) ::
          {:ok, String.t()}
          | {:ok, :pending_approval, String.t()}
          | {:error, :unauthorized | term()}
          | {:error, {:compound_shell_unavailable, :security_boundary_incomplete}}
  # H6: Pass command context into authorize/4 opts for async execution too.
  def authorize_and_execute_async(agent_id, command, opts \\ []) do
    authorize_and_dispatch(agent_id, command, opts, fn prepared, execution_opts ->
      execute_prepared_agent_command_async(command, prepared, execution_opts)
    end)
  end

  @doc """
  Authorize a shell command for an agent WITHOUT executing it.

  Runs the same injected authority check as `authorize_and_execute/3` but
  returns the decision instead of dispatching execution. Trust-aware higher
  layers may instead authorize through their own facade and route the already
  prepared command through the source-owned adapter, which still admits the
  mandatory filesystem containment policy.

  **Compound commands, interpreters/wrappers, noncanonical executable paths,
  and non-empty environments are rejected** before capability lookup or
  approval creation, regardless of `compound_shell_enabled` or sandbox level.
  Static per-command grants must not paper over expanded runtime semantics.

  ## Returns

  - `{:ok, :authorized}` - the principal may run this command
  - `{:ok, :pending_approval, proposal_id}` - escalated; not yet authorized
  - `{:error, :unauthorized}` - the principal lacks the capability
  - `{:error, {:compound_shell_unavailable, :security_boundary_incomplete}}` -
    command is compound / not agent-executable under CapShell retirement
  - `{:error, reason}` - closed direct-executable policy rejected the command

  ## Examples

      {:ok, :authorized} = Arbor.Shell.authorize("agent_001", "ls -la")
      {:error, :unauthorized} = Arbor.Shell.authorize("agent_002", "echo denied")
  """
  @spec authorize(String.t(), String.t(), keyword()) ::
          {:ok, :authorized}
          | {:ok, :pending_approval, String.t()}
          | {:error, term()}
  def authorize(agent_id, command, opts \\ []) do
    with {:ok, prepared} <- prepare_agent_command(command, opts) do
      authorize_prepared_agent_command(agent_id, command, prepared, opts)
    end
  end

  # ===========================================================================
  # Public API — short, human-friendly names (unchecked, for system callers)
  # ===========================================================================

  @doc """
  Execute a shell command synchronously.

  **Trusted system API only.** This entry does **not** authorize an agent
  principal and must not be exposed through agent action surfaces. Agent
  callers must use `authorize_and_execute/3` (or the Jido `Execute` action),
  which reject compound commands. Prefer those agent boundaries over this
  function for any principal-scoped work.

  `:agent_id` and `:principal_id` (atom key first, then the string-key
  fallback) are rejected so an extension cannot smuggle a principal onto
  this host path.

  ## Options

  - `:timeout` - Absolute timeout in milliseconds measured from command start
    (default: 30_000). Continuous stdout does not extend the deadline.
  - `:max_output_bytes` - Maximum retained bytes of the merged stdout stream
    (Executor uses `:stderr_to_stdout`; result `stderr` is `""`). Default:
    8_388_608 (8 MiB, headroom for Mix/compiler/test logs). Hard maximum:
    16_777_216 (16 MiB) — larger positive values are clamped down
    (non-bypassable). When a chunk would *exceed* the ceiling the process is
    killed immediately; the result has `output_limit_exceeded: true` and
    `output_truncated: true`. Exactly `max_output_bytes` is allowed;
    truncation keeps a valid UTF-8 prefix (may be slightly under the ceiling).
    Invalid or non-positive values fall back to the default.
  - `:cwd` - Working directory
  - `:env` - Environment variables map (merged into the ambient VM environment
    unless `:clear_env` is set)
  - `:clear_env` - When `true`, unset every ambient variable before applying
    `:env` and the internally pinned `PATH` (default: `false` for trusted
    system callers; agent-facing APIs always force this on)
  - `:sandbox` - Sandbox mode: `:none`, `:basic`, `:strict` (default: `:basic`)
  - `:stdin` - Input to send to the process

  ## Examples

      {:ok, result} = Arbor.Shell.execute("echo hello")
      result.exit_code  # => 0
      result.stdout     # => "hello\\n"
  """
  @spec execute(String.t(), keyword()) ::
          {:ok, map()} | {:error, :timeout | :unauthorized | term()}
  def execute(command, opts \\ []) do
    with :ok <- reject_trusted_system_principal(opts) do
      execute_shell_command_with_options(command, opts)
    end
  end

  @doc """
  Execute a bounded childless command with a pre-parsed executable and argv.

  **Trusted system API only.** This function performs no principal or Trust
  authorization. Agent-facing higher layers may call it only after binding and
  authorizing the same executable and argv. `:agent_id` and `:principal_id`
  (atom key first, then the string-key fallback) are rejected so an extension
  cannot smuggle a principal onto this host path.

  This is the generic structured-argv primitive for schema-specific actions
  such as Git. It resolves only startup-pinned executable identities, pins the
  canonical cwd identity into the native launcher, enforces one monotonic
  deadline and retained-output ceiling, monitors execution ownership through
  the registry/Port lifecycle, and verifies containment exhaustion before a
  timeout, cancellation, launcher failure, or owner loss becomes terminal.

  The native backend is deliberately childless. Commands that need descendants
  must use `execute_spawn_capable/3`, which routes through the boot-pinned
  validation runtime with pure preflight, admission, ownership, and
  positive settlement. Repository policy, config auditing, and workspace
  authorization belong in the higher caller, not in this Shell contract.

  Options are the same as `execute/2` (`:timeout`, `:max_output_bytes`,
  `:cwd`, `:env`, `:sandbox`, `:stdin`).

  ## Examples

      {:ok, result} = Arbor.Shell.execute_direct("echo", ["hello", "world"])
      result.stdout  # => "hello world\\n"
  """
  @spec execute_direct(String.t(), [String.t()], keyword()) ::
          {:ok, map()} | {:error, :unauthorized | term()}
  def execute_direct(cmd, args, opts \\ []) do
    with :ok <- reject_trusted_system_principal(opts) do
      sandbox = Keyword.get(opts, :sandbox, @default_sandbox)
      display_command = direct_command_for_display(cmd, args)

      # Structured argv is already the security boundary. Do not serialize data
      # arguments back through shell metacharacter scanning: a Git commit message
      # such as "Fix A & B (safe)" is inert argv, not a shell compound.
      with {:ok, :allowed} <- Sandbox.check_argv(cmd, args, sandbox, opts),
           {:ok, execution_id} <- register_execution(display_command, opts),
           :ok <- mark_execution_running(execution_id) do
        emit_started(display_command, execution_id, opts)

        case Executor.run_direct(cmd, args, opts) do
          {:ok, result} ->
            complete_execution(execution_id, result)
            emit_completed(execution_id, result)
            {:ok, result}

          {:error, reason} ->
            fail_execution(execution_id, reason)
            emit_failed(execution_id, reason)
            {:error, reason}
        end
      else
        {:error, reason} ->
          emit_blocked(display_command, reason)
          {:error, reason}
      end
    end
  end

  @doc """
  Start the minimal runtime required by `execute_direct/3` for offline operator tooling.

  This does not start the `:arbor_shell` application or any Signals, Security,
  container, or durable-journal children. The caller owns a newly returned
  supervisor and must stop it when the operation completes. If a complete Shell
  runtime is already present, `:already_started` is returned and must not be
  stopped by the caller.
  """
  @spec start_direct_runtime(keyword()) ::
          {:ok, pid() | :already_started} | {:error, term()}
  def start_direct_runtime(opts \\ [])

  def start_direct_runtime(opts) when is_list(opts) do
    if Keyword.keyword?(opts) do
      startup_path = Keyword.get(opts, :startup_path, System.get_env("PATH", ""))

      with true <- Keyword.keys(opts) -- [:startup_path] == [],
           true <- is_binary(startup_path),
           {:ok, _started} <- Application.ensure_all_started(:crypto) do
        case {Process.whereis(ExecutablePolicy), Process.whereis(ExecutionRegistry)} do
          {policy, registry} when is_pid(policy) and is_pid(registry) ->
            {:ok, :already_started}

          {nil, nil} ->
            Supervisor.start_link(
              [
                {ExecutablePolicy, startup_path: startup_path},
                {ExecutionRegistry, []}
              ],
              strategy: :rest_for_one
            )

          _partial ->
            {:error, :incomplete_direct_runtime}
        end
      else
        false -> {:error, :invalid_direct_runtime_options}
        {:error, reason} -> {:error, {:direct_runtime_dependency_failed, reason}}
      end
    else
      {:error, :invalid_direct_runtime_options}
    end
  end

  def start_direct_runtime(_opts), do: {:error, :invalid_direct_runtime_options}

  @doc false
  def execute_prepared_authorized(_command, _prepared, _opts \\ []),
    do: {:error, :agent_authority_required}

  @doc false
  # Called after Actions consumes its process-owned invocation proof. This is a
  # source-owned adapter seam, not an alternative external authentication API.
  def execute_prepared_authorized(agent, command, prepared, opts) do
    with {:ok, ^prepared} <- prepare_agent_command(command, opts),
         true <- valid_agent_principal?(agent),
         {:ok, plan} <- AgentContainment.admit(agent, prepared, opts) do
      execute_prepared_agent_command(command, prepared, put_agent_containment(opts, plan))
    else
      false -> {:error, :invalid_agent_principal}
      {:error, _} = error -> error
      _ -> {:error, :invalid_prepared_shell_command}
    end
  end

  @doc """
  Execute a descendant-spawning Mix tool via the boot-pinned validation runtime.

  Thin public facade over `Arbor.Shell.ValidationRuntime.execute/3`. Production
  start pins Apple Container; that adapter hardcodes prober, runtime pin,
  registry, unit worker, and drain coordinator. Application env cannot select
  a backend, inject modules, or re-enable the retired `:spawn_backend` /
  `:spawn_executable_manifest` configuration.

  Pure preflight runs first: relative tool names (for example `"mix"`),
  malformed opts, and other request shape errors fail closed before admission,
  registry ownership, or candidate unit work.

  ## Required owner binding

  Closed opt `:unit_owner` must supply complete known provenance:

      %{
        validation_resource_id: "...",
        workspace_id: "...",
        task_id: "...",
        principal_id: "..."
      }

  Obtained only from WorkspaceLeaseRegistry's source-owned validation resource
  (via Actions Mix). Missing or partial owner fails closed before journal
  reserve / unit create.

  ## Resource capacity (closed profile selector)

  Optional `:resource_profile` is the only capacity control on this facade.
  When omitted, Shell defaults to `:standard` before building the PlanCore
  request (PlanCore itself requires an explicit profile atom). The same atom
  also selects the non-bypassable wall-clock timeout ceiling:

    * `:standard` — 1 CPU / 2G memory; timeout ≤ 600_000 ms (default)
    * `:intensive` — 4 CPU / 4G memory; timeout ≤ 1_200_000 ms

  A caller cannot request an intensive timeout under `:standard`, and the
  profile is bound into the admitted plan so durable reconstruction cannot
  substitute a different capacity after admission.

  Raw `:cpus`, `:memory`, resource maps, strings, and other open limit overrides
  are never admitted through this facade or the pure execution/plan cores.
  """
  @spec execute_spawn_capable(String.t(), [String.t()], keyword()) ::
          {:ok, map()} | {:error, term()}
  def execute_spawn_capable(tool_name, args, opts \\ []) do
    ValidationRuntime.execute(tool_name, args, opts)
  end

  @doc """
  Bounded, JSON-clean, redacted Apple Container unit-intent inventory.

  Closed opts only: `:task_id`, `:principal_id`, `:max_items`.

  * **Global** (both task/principal absent) — all actives, including
    owner-unknown legacy rows (never invents provenance).
  * **Scoped** (both present) — only known rows with exact task+principal
    match; unknown rows are excluded and never inferred into scope.
  * One-sided filters fail closed.

  Items expose the closed `resource_type` discriminator, segment-safe
  `resource_id` (`acu_v1_<hex>`), owner fields
  (null when unknown), and domain-separated `source_record_digest`. Never
  includes journal token, path, PID, reference, or raw provider output.
  """
  @spec apple_container_unit_inventory(keyword()) :: {:ok, map()} | {:error, term()}
  def apple_container_unit_inventory(opts \\ [])

  def apple_container_unit_inventory(opts) when is_list(opts) do
    if Keyword.keyword?(opts) do
      AppleContainerUnitJournal.unit_inventory(opts)
    else
      {:error, :invalid_unit_inventory_filters}
    end
  end

  def apple_container_unit_inventory(_opts), do: {:error, :invalid_unit_inventory_filters}

  @doc """
  Compare and settle one exact, known-owner Apple Container unit journal row.

  This trusted-system Shell primitive accepts only the closed redacted
  identity projected by `apple_container_unit_inventory/1`. It delegates all
  live-worker draining and orphan recovery to the existing nonblocking drain
  coordinator and returns success only after a fresh authoritative absence
  proof. It never accepts or exposes the journal token; authorization belongs
  to the higher Actions layer.
  """
  @spec compare_and_settle_apple_container_unit(map()) ::
          {:ok, map()} | {:error, term()}
  def compare_and_settle_apple_container_unit(fields) when is_map(fields) do
    case Arbor.Contracts.Coding.AppleContainerUnitIdentity.normalize_settle_fields(fields) do
      {:ok, resource_id, expected_identity} ->
        AppleContainerUnitDrainCoordinator.compare_and_settle_apple_container_unit(
          resource_id,
          expected_identity
        )

      {:error, :invalid_reconciliation_settle_fields} = error ->
        error
    end
  end

  def compare_and_settle_apple_container_unit(_fields),
    do: {:error, :invalid_reconciliation_settle_fields}

  @doc """
  Acquire a Shell-owned Linux dependency-baseline materialization lease.

  **Trusted system API only.** Accepts only a positive deadline budget in
  milliseconds — never caller paths, source roots, manifests, plans, modules,
  callbacks, readiness flags, or destination names. Shell exclusively creates a
  private candidate/base pair from the startup-pinned baseline authority.

  Returns an opaque lease (required for release; live caller-bound) plus a
  JSON-clean view with `candidate_path`, `base_path`, a bounded evidence-only
  receipt, and a narrow `verified_copy` fact when both destinations passed
  descriptor-bound verification. The receipt grants no execution authority and
  does not claim provisioning readiness.
  """
  @spec acquire_linux_dependency_baseline_lease(pos_integer()) ::
          {:ok, term(), map()} | {:error, term()}
  def acquire_linux_dependency_baseline_lease(deadline_ms)
      when is_integer(deadline_ms) and deadline_ms > 0 do
    Arbor.Shell.LinuxDependencyBaselineMaterializer.acquire(deadline_ms)
  end

  def acquire_linux_dependency_baseline_lease(_deadline_ms),
    do: {:error, :invalid_deadline}

  @doc false
  @spec acquire_linux_dependency_baseline_lease_with_cleanup_locator(pos_integer()) ::
          {:ok, term(), map(), map()} | {:error, term()}
  def acquire_linux_dependency_baseline_lease_with_cleanup_locator(deadline_ms)
      when is_integer(deadline_ms) and deadline_ms > 0 do
    Arbor.Shell.LinuxDependencyBaselineMaterializer.acquire_with_cleanup_locator(deadline_ms)
  end

  def acquire_linux_dependency_baseline_lease_with_cleanup_locator(_deadline_ms),
    do: {:error, :invalid_deadline}

  @doc """
  Release a Linux dependency-baseline materialization lease.

  **Trusted system API only.** Requires the same live caller process that
  acquired the lease. A copied opaque token alone is not authority. Cleanup
  failure is enforcing and retryable — success is returned only after the
  private root is proven absent.
  """
  @spec release_linux_dependency_baseline_lease(term()) :: :ok | {:error, term()}
  def release_linux_dependency_baseline_lease(lease) do
    Arbor.Shell.LinuxDependencyBaselineMaterializer.release(lease)
  end

  @doc false
  @spec release_linux_dependency_baseline_lease(term(), pos_integer()) ::
          :ok | {:error, term()}
  def release_linux_dependency_baseline_lease(lease, timeout_ms)
      when is_integer(timeout_ms) and timeout_ms > 0 do
    Arbor.Shell.LinuxDependencyBaselineMaterializer.release(lease, timeout_ms)
  end

  def release_linux_dependency_baseline_lease(_lease, _timeout_ms),
    do: {:error, :invalid_deadline}

  @doc false
  @spec create_private_owned_tree(String.t()) ::
          {:ok, map()} | {:error, term()}
  def create_private_owned_tree(path) do
    case Arbor.Shell.OwnedTree.create_private(path) do
      {:ok, identity} ->
        case OwnedTreeRegistry.put(identity, :unbound) do
          :ok ->
            {:ok, identity}

          {:error, reason} ->
            case Arbor.Shell.OwnedTree.remove(identity) do
              :ok ->
                {:error, reason}

              {:error, cleanup} ->
                {:error,
                 {:owned_tree_cleanup_retained, {reason, cleanup},
                  %{path: identity.path, identity: identity}}}
            end
        end

      other ->
        other
    end
  end

  @doc false
  @spec remove_owned_tree(map()) :: :ok | {:error, term()}
  def remove_owned_tree(identity) do
    remove_owned_tree(identity, [])
  end

  @doc false
  @spec remove_owned_tree(map(), keyword()) :: :ok | {:error, term()}
  def remove_owned_tree(identity, opts) when is_list(opts) do
    case OwnedTreeRegistry.fetch(identity) do
      {:ok, purpose, _gen} when purpose in [:trusted_build_source, :trusted_build_workspace] ->
        {:error, :owned_tree_purpose_mismatch}

      {:ok, :unbound, _gen} ->
        remove_unbound_owned_tree(identity, opts)

      {:error, :owned_tree_not_registered} ->
        absent_unregistered_owned_tree(identity)

      {:error, reason} ->
        {:error, reason}
    end
  end

  def remove_owned_tree(_identity, _opts), do: {:error, :invalid_owned_tree_cleanup}

  defp remove_unbound_owned_tree(identity, opts) do
    case Arbor.Shell.OwnedTree.remove(identity, opts) do
      :ok ->
        case OwnedTreeRegistry.delete(identity) do
          :ok -> :ok
          {:error, :owned_tree_not_registered} -> :ok
          {:error, reason} -> {:error, reason}
        end

      error ->
        error
    end
  end

  defp absent_unregistered_owned_tree(%{path: path}) when is_binary(path) do
    case File.lstat(path, time: :posix) do
      {:error, :enoent} -> :ok
      {:ok, %File.Stat{}} -> {:error, :owned_tree_not_registered}
      {:error, reason} -> {:error, reason}
    end
  end

  defp absent_unregistered_owned_tree(_identity), do: {:error, :invalid_owned_tree_cleanup}

  @doc """
  Acquire a Shell-owned Darwin trusted-build lease.

  **Trusted system API only.** Accepts one closed JSON-clean request with a
  purpose-unbound Shell-created owned-tree identity. Callers cannot supply
  executable, argv, environment, sandbox, destination, timeout, or backend.
  """
  @spec acquire_trusted_build_lease(term()) :: {:ok, term(), map()} | {:error, term()}
  def acquire_trusted_build_lease(request) do
    TrustedBuild.acquire(request)
  end

  @doc """
  Inert JSON-clean sqlite_vec native-overlay descriptor.

  **Trusted system API only.** No IO. Callers cannot select dest, digest, or root.
  """
  @spec trusted_build_native_overlay_descriptor() :: map()
  def trusted_build_native_overlay_descriptor do
    TrustedBuild.native_overlay_descriptor()
  end

  @doc """
  Run one fixed Mix phase on a live trusted-build lease.

  Mix cwd is the fixed child `source/packages/arbor_trust` under the reconstructed
  source root. Accepts only `\"deps_get\"`, `\"compile\"`, or `\"release\"` in
  that order, once. Compile is admitted only after native staging and deps
  inventory. After a failed or cancelled phase only
  `release_trusted_build_lease/1` is admitted.
  """
  @spec execute_trusted_build(term(), term()) :: {:ok, map()} | {:error, term()}
  def execute_trusted_build(lease, phase) do
    TrustedBuild.execute(lease, phase)
  end

  @doc """
  Stage the Shell-owned sqlite_vec native overlay into the lease MIX_DEPS_PATH.

  **Trusted system API only.** Owner-only, once, after successful deps_get.
  """
  @spec stage_trusted_build_native(term()) :: {:ok, map()} | {:error, term()}
  def stage_trusted_build_native(lease) do
    TrustedBuild.stage_native(lease)
  end

  @doc """
  Retain a closed relative inventory of the lease MIX_DEPS_PATH.

  **Trusted system API only.** Owner-only, once, after native staging.
  """
  @spec inventory_trusted_build_deps(term()) :: {:ok, map()} | {:error, term()}
  def inventory_trusted_build_deps(lease) do
    TrustedBuild.inventory_deps(lease)
  end

  @doc """
  Remove exactly `rel/arbor_trust/releases/COOKIE` after a successful release.

  **Trusted system API only.** Owner-only, once.
  """
  @spec remove_trusted_build_release_cookie(term()) :: {:ok, map()} | {:error, term()}
  def remove_trusted_build_release_cookie(lease) do
    TrustedBuild.remove_release_cookie(lease)
  end

  @doc """
  Closed relative inventory of `$MIX_BUILD_PATH/rel` after cookie removal.
  """
  @spec inventory_trusted_build(term()) :: {:ok, map()} | {:error, term()}
  def inventory_trusted_build(lease) do
    TrustedBuild.inventory(lease)
  end

  @doc """
  Pin the held Mix-release root at `rel/arbor_trust` after cookie removal.

  **Trusted system API only.** Owner-only. Returns the lease-derived
  directory; callers cannot supply a path, destination, or executable.
  """
  @spec trusted_build_release_root(term()) :: {:ok, String.t()} | {:error, term()}
  def trusted_build_release_root(lease) do
    TrustedBuild.release_root(lease)
  end

  @doc """
  Read one inventory-attested `.app` or `.rel` as `%{\"path\" => rel, \"bytes\" => binary}`.

  **Trusted system API only.** Selector is a relative path already in the
  retained release inventory.
  """
  @spec read_trusted_build_descriptor(term(), term()) :: {:ok, map()} | {:error, term()}
  def read_trusted_build_descriptor(lease, selector) do
    TrustedBuild.read_descriptor(lease, selector)
  end

  @doc """
  Release a trusted-build lease after proven workspace absence.
  """
  @spec release_trusted_build_lease(term()) :: :ok | {:error, term()}
  def release_trusted_build_lease(lease) do
    TrustedBuild.release(lease)
  end

  @doc """
  Verified startup-pinned Linux dependency-baseline mix.lock digest.

  **Trusted system API only.** Thin public facade over
  `Arbor.Shell.LinuxDependencyBaselineAuthority.checkout_mix_lock_digest/1`.
  Re-verifies the private Binding before replying and returns only a single
  bounded hex64 digest string — never the private Binding, configured paths,
  dependency inventory, toolchain identity, or other authority-bearing data.
  Drift or corruption poisons the authority's boot epoch (same fail-closed
  behavior as `acquire_linux_dependency_baseline_lease/1`).
  """
  @spec linux_dependency_baseline_mix_lock_digest() ::
          {:ok, String.t()} | {:error, term()}
  def linux_dependency_baseline_mix_lock_digest do
    Arbor.Shell.LinuxDependencyBaselineAuthority.checkout_mix_lock_digest()
  end

  @doc """
  Redacted public status of the Linux dependency-baseline authority owner.

  Returns an ordinary JSON-clean map with state/reason labels only.
  Never exposes Binding, paths, inventory, or digests.
  """
  @spec linux_dependency_baseline_status() :: map()
  def linux_dependency_baseline_status do
    Arbor.Shell.LinuxDependencyBaselineAuthority.public_status()
  end

  @doc """
  Copy the pinned baseline compiled Mix build into an owner-created destination.

  **Trusted system API only.** `dest` must be an existing absolute directory
  (the validation resource `MIX_BUILD_PATH`). Missing compiled-build artifacts
  are a no-op so older baselines still compile from source. Destinations that
  already contain a seed marker are left unchanged.
  """
  @spec seed_linux_compiled_dependency_build(term()) :: :ok | {:error, term()}
  def seed_linux_compiled_dependency_build(dest) when is_binary(dest) do
    seed_compiled_build(dest)
  end

  def seed_linux_compiled_dependency_build(_dest), do: {:error, :invalid_compiled_build_dest}

  @doc false
  @spec copy_linux_compiled_dependency_build(String.t(), String.t()) ::
          :ok | {:error, term()}
  def copy_linux_compiled_dependency_build(source, dest)
      when is_binary(source) and is_binary(dest) do
    marker = Path.join(dest, ".arbor-compiled-build-seeded")

    cond do
      Path.type(source) != :absolute or Path.type(dest) != :absolute ->
        {:error, :invalid_compiled_build_dest}

      true ->
        case File.lstat(dest) do
          {:ok, %File.Stat{type: :directory}} ->
            copy_compiled_build(source, dest, marker)

          _other ->
            {:error, :invalid_compiled_build_dest}
        end
    end
  end

  @doc """
  Redacted public status of the Apple Container control-plane authority owner.

  Returns an ordinary JSON-clean map with state/reason/platform labels only.
  Never exposes identity structs, digests, inode/device metadata, raw bindings,
  configured app roots, or a checkout function.
  """
  @spec apple_container_control_plane_status() :: map()
  def apple_container_control_plane_status do
    Arbor.Shell.AppleContainerControlPlaneAuthority.public_status()
  end

  @doc """
  Redacted public status of the boot-pinned validation runtime.

  Returns an ordinary JSON-clean map with state/reason/driver labels only.
  Never exposes the implementation module.
  """
  @spec validation_runtime_status() :: map()
  def validation_runtime_status do
    ValidationRuntime.public_status()
  end

  @doc """
  Probe the boot-pinned validation runtime.

  Thin public facade over `Arbor.Shell.ValidationRuntime.probe/0`.
  """
  @spec validation_runtime_probe() :: {:ok, map()} | {:error, term()}
  def validation_runtime_probe do
    ValidationRuntime.probe()
  end

  @validation_runtime_readiness_probe_timeout_ms 30_000

  @doc """
  Probe the boot-pinned validation runtime within the readiness-owned deadline.

  This is the full admission probe used by coding dispatch readiness. Its
  deadline stays below the executor-readiness callback and MCP transport
  deadlines so timeout ownership remains deterministic.
  """
  @spec validation_runtime_readiness_probe() :: {:ok, map()} | {:error, term()}
  def validation_runtime_readiness_probe do
    ValidationRuntime.probe(@validation_runtime_readiness_probe_timeout_ms)
  end

  @doc false
  @spec validation_runtime_readiness_probe_timeout_ms() :: pos_integer()
  def validation_runtime_readiness_probe_timeout_ms,
    do: @validation_runtime_readiness_probe_timeout_ms

  @doc """
  Re-pin an operator-owned validation-runtime document through TrustedPath.

  Used by `mix arbor.baseline.activate` so a group-writable ancestor is
  refused with the same pin the next boot will run.
  """
  @spec admit_operator_owned_runtime_config(term()) ::
          {:ok, map()} | {:error, atom() | tuple()}
  def admit_operator_owned_runtime_config(path) when is_binary(path) do
    RuntimeConfigLoader.load_operator_owned(path)
  end

  def admit_operator_owned_runtime_config(_path), do: {:error, :config_locator_malformed}

  @doc false
  @spec canonicalize_absolute_path(term()) :: {:ok, String.t()} | {:error, atom()}
  def canonicalize_absolute_path(path), do: TrustedPath.canonicalize_absolute(path)

  @doc """
  Normalize a sha256 digest to `sha256:` plus 64 lowercase hex.

  Accepts the prefixed form or Podman's bare 64-hex inspect `.Id`.
  """
  @spec normalize_sha256_digest(term()) :: {:ok, String.t()} | {:error, :invalid_sha256_digest}
  def normalize_sha256_digest(value), do: Sha256Digest.normalize(value)

  # Observability only. `inspect/1` makes argv boundaries unambiguous; this
  # string is never parsed or passed to a process.
  defp direct_command_for_display(cmd, args) when is_binary(cmd) and is_list(args) do
    Enum.map_join([cmd | args], " ", &inspect/1)
  end

  @doc """
  Execute a shell command asynchronously.

  **Trusted system API only.** Unchecked by agent capability gates — do not
  expose through agent action surfaces. Agent callers must use
  `authorize_and_execute_async/3`.

  Returns an execution ID that can be used to check status and get results.

  ## Examples

      {:ok, exec_id} = Arbor.Shell.execute_async("long-running-command")
      {:ok, result} = Arbor.Shell.get_result(exec_id)
  """
  @spec execute_async(String.t(), keyword()) ::
          {:ok, String.t()} | {:error, :unauthorized | term()}
  def execute_async(command, opts \\ []),
    do: execute_shell_command_async_with_options(command, opts)

  @doc "Get the status of an async execution."
  @spec get_status(String.t()) :: {:ok, atom()} | {:error, :not_found}
  def get_status(execution_id), do: get_execution_status_by_id(execution_id)

  @doc "Get the result of an async execution."
  @spec get_result(String.t(), keyword()) ::
          {:ok, map()} | {:pending, map()} | {:error, :not_found | :timeout}
  def get_result(execution_id, opts \\ []), do: get_execution_result_by_id(execution_id, opts)

  @doc "Kill a running async execution."
  @spec kill(String.t(), keyword()) :: :ok | {:error, :not_found | :not_running}
  def kill(execution_id, opts \\ []), do: kill_running_execution_by_id(execution_id, opts)

  @doc "List all executions."
  @spec list_executions(keyword()) :: {:ok, [map()]}
  def list_executions(opts \\ []), do: list_active_executions_with_filters(opts)

  # ===========================================================================
  # Public API — Streaming (PortSession-backed)
  # ===========================================================================

  @doc """
  Execute a command as a streaming session.

  **Trusted system API only.** Unchecked by agent capability gates — do not
  expose through agent action surfaces. Agent callers must use
  `authorize_and_execute_streaming/3`.

  Starts a supervised PortSession and returns the session ID.
  Output is streamed to the caller specified via `stream_to:` in opts.

  ## Options

  Same as `execute/2`, plus:
  - `:stream_to` - PID or list of PIDs to receive output messages (required)

  `:max_output_bytes` is a hard ceiling for both retained and delivered bytes.
  Crossing it kills the process and reports explicit output-limit metadata.

  ## Subscriber Messages

  - `{:port_data, session_id, chunk}` — output chunk
  - `{:port_output_limit, session_id, metadata}` — output ceiling killed the process
  - `{:port_exit, session_id, exit_code, full_output}` — process exited

  ## Examples

      {:ok, session_id} = Arbor.Shell.execute_streaming("long-command", stream_to: self())

      receive do
        {:port_data, ^session_id, chunk} -> IO.write(chunk)
        {:port_exit, ^session_id, 0, output} -> IO.puts("Done")
      end
  """
  @spec execute_streaming(String.t(), keyword()) ::
          {:ok, String.t()} | {:error, term()}
  def execute_streaming(command, opts \\ []) do
    execute_streaming_shell_command(command, opts)
  end

  @doc """
  Stop a streaming session by session ID.
  """
  @spec stop_session(String.t()) ::
          :ok | {:error, :not_found | :not_running | :not_owner | :cancellation_timeout}
  def stop_session(session_id) do
    stop_streaming_session(session_id)
  end

  @doc """
  Execute a streaming command with authorization check.

  Same as `authorize_and_execute/3` but for streaming sessions.
  """
  @spec authorize_and_execute_streaming(String.t(), String.t(), keyword()) ::
          {:ok, String.t()}
          | {:ok, :pending_approval, String.t()}
          | {:error, :unauthorized | term()}
          | {:error, {:compound_shell_unavailable, :security_boundary_incomplete}}
  # H6: Pass command context into authorize/4 opts for streaming execution too.
  def authorize_and_execute_streaming(agent_id, command, opts \\ []) do
    authorize_and_dispatch(agent_id, command, opts, fn prepared, execution_opts ->
      execute_prepared_agent_command_streaming(command, prepared, execution_opts)
    end)
  end

  # ===========================================================================
  # Contract implementations — verbose, AI-readable names
  # ===========================================================================

  @impl true
  def execute_shell_command_with_options(command, opts) do
    sandbox = Keyword.get(opts, :sandbox, @default_sandbox)

    with {:ok, :allowed} <- Sandbox.check(command, sandbox, opts),
         {:ok, execution_id} <- register_execution(command, opts),
         :ok <- mark_execution_running(execution_id) do
      emit_started(command, execution_id, opts)

      case Executor.run(command, opts) do
        {:ok, result} ->
          complete_execution(execution_id, result)
          emit_completed(execution_id, result)
          {:ok, result}

        {:error, reason} ->
          fail_execution(execution_id, reason)
          emit_failed(execution_id, reason)
          {:error, reason}
      end
    else
      {:error, reason} ->
        emit_blocked(command, reason)
        {:error, reason}
    end
  end

  @impl true
  def execute_shell_command_async_with_options(command, opts) do
    sandbox = Keyword.get(opts, :sandbox, @default_sandbox)

    with {:ok, :allowed} <- Sandbox.check(command, sandbox, opts) do
      start_async_execution(command, opts, fn run_opts ->
        Executor.run(command, run_opts)
      end)
    end
  end

  @impl true
  def get_execution_status_by_id(execution_id) do
    case ExecutionRegistry.get(execution_id) do
      {:ok, execution} -> {:ok, execution.status}
      error -> error
    end
  end

  @impl true
  def get_execution_result_by_id(execution_id, opts) do
    wait = Keyword.get(opts, :wait, false)
    timeout = Keyword.get(opts, :timeout, 5000)

    if wait do
      wait_for_result(execution_id, timeout)
    else
      case ExecutionRegistry.get(execution_id) do
        {:ok, %{status: status, result: result}}
        when status in [:completed, :failed, :timed_out, :killed] ->
          {:ok, result}

        {:ok, execution} ->
          {:pending, %{status: execution.status}}

        error ->
          error
      end
    end
  end

  @impl true
  def kill_running_execution_by_id(execution_id, _opts) do
    case ExecutionRegistry.request_cancel(execution_id) do
      :ok -> wait_for_cancellation(execution_id)
      {:error, reason} -> {:error, reason}
    end
  end

  @impl true
  def list_active_executions_with_filters(opts) do
    ExecutionRegistry.list(opts)
  end

  # Streaming contract implementations

  @impl true
  def execute_streaming_shell_command(command, opts) do
    start_time = System.monotonic_time(:millisecond)
    sandbox = Keyword.get(opts, :sandbox, @default_sandbox)

    with {:ok, :allowed} <- Sandbox.check(command, sandbox, opts),
         {:ok, timeout} <- PortSession.validate_timeout(Keyword.get(opts, :timeout, 30_000)),
         {executable, args} <- Sandbox.parse_command(command) do
      start_tracked_stream(
        command,
        executable,
        args,
        opts |> Keyword.put(:timeout, timeout) |> Keyword.put(:started_at, start_time)
      )
    else
      {:error, reason} ->
        emit_blocked(command, reason)
        {:error, reason}
    end
  end

  @impl true
  def stop_streaming_session(session_id) do
    case ExecutionRegistry.request_cancel(session_id) do
      :ok -> wait_for_cancellation(session_id)
      {:error, reason} -> {:error, reason}
    end
  end

  # System API

  @doc """
  Start the shell system.

  Normally started automatically by the application supervisor.
  """
  @impl true
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    Arbor.Shell.Application.start(:normal, opts)
  end

  @doc """
  Check if the shell system is healthy.
  """
  @impl true
  @spec healthy?() :: boolean()
  def healthy? do
    Process.whereis(ExecutionRegistry) != nil
  end

  @doc """
  Get sandbox configuration for a level.
  """
  @spec sandbox_config(atom()) :: map()
  def sandbox_config(level) do
    Sandbox.config(level)
  end

  # Private functions

  # Trusted-system execute/execute_direct must not accept a smuggled principal.
  # Keyword APIs only see atom keys; check those first, then the string-key
  # fallback so an extension cannot hide agent_id/principal_id as "agent_id".
  defp reject_trusted_system_principal(opts) when is_list(opts) do
    if trusted_system_principal_present?(opts) do
      {:error, :unauthorized}
    else
      :ok
    end
  end

  defp reject_trusted_system_principal(_opts), do: :ok

  defp trusted_system_principal_present?(opts) do
    principal_opt_present?(opts, :agent_id) or principal_opt_present?(opts, :principal_id)
  end

  defp principal_opt_present?(opts, atom_key) do
    case Keyword.fetch(opts, atom_key) do
      {:ok, _value} ->
        true

      :error ->
        string_key = Atom.to_string(atom_key)
        match?({^string_key, _value}, List.keyfind(opts, string_key, 0))
    end
  end

  # Generic agent commands are already bound to a fixed executable + argv by
  # Sandbox.prepare_agent_command/2. Force the legacy sandbox marker to :basic
  # and drop all child-environment/capability-projection options so sandbox:none
  # and env can never widen execution after authorization. Always clear the
  # ambient VM environment for agent children (deny-by-default) so authorized
  # utilities like printenv cannot read host credentials; only the internally
  # pinned PATH remains.
  defp agent_execution_opts(opts) do
    opts
    |> Keyword.drop([:env, :allowlist, :gate_command, :clear_env])
    |> Keyword.put(:sandbox, :basic)
    |> Keyword.put(:clear_env, true)
  end

  defp execute_prepared_agent_command(
         command,
         %{executable_identity: executable, args: args},
         opts
       ) do
    execution_opts = agent_execution_opts(opts)

    if Process.whereis(ExecutionRegistry) do
      with {:ok, execution_id} <- register_execution(command, execution_opts),
           :ok <- mark_execution_running(execution_id) do
        emit_started(command, execution_id, execution_opts)

        case Executor.run_bound(executable, args, execution_opts) do
          {:ok, result} ->
            complete_execution(execution_id, result)
            emit_completed(execution_id, result)
            {:ok, result}

          {:error, reason} ->
            fail_execution(execution_id, reason)
            emit_failed(execution_id, reason)
            {:error, reason}
        end
      else
        {:error, reason} ->
          emit_blocked(command, reason)
          {:error, reason}
      end
    else
      # The orchestrator can be exercised without the arbor_shell application
      # supervisor. Preserve that standalone mode with the same already-bound
      # Executor argv; never fall back to a shell string or unchecked Port.
      Executor.run_bound(executable, args, execution_opts)
    end
  end

  defp execute_prepared_agent_command_async(
         command,
         %{executable_identity: executable, args: args},
         opts
       ) do
    execution_opts = agent_execution_opts(opts)

    start_async_execution(command, execution_opts, fn run_opts ->
      Executor.run_bound(executable, args, run_opts)
    end)
  end

  defp execute_prepared_agent_command_streaming(
         command,
         %{executable_identity: executable, args: args},
         opts
       ) do
    execution_opts = agent_execution_opts(opts)

    start_time = System.monotonic_time(:millisecond)

    with {:ok, timeout} <-
           PortSession.validate_timeout(Keyword.get(execution_opts, :timeout, 30_000)) do
      session_opts =
        execution_opts
        |> Keyword.take([
          :max_output_bytes,
          :cwd,
          :stream_to,
          :clear_env,
          :env,
          :stdin,
          :agent_containment
        ])
        |> Keyword.put(:timeout, timeout)
        |> Keyword.put(:started_at, start_time)

      start_tracked_stream(command, executable, args, session_opts)
    end
  end

  defp authorize_prepared_agent_command(agent_id, command, prepared, opts) do
    with true <- valid_agent_principal?(agent_id),
         {:ok, authorizer} <- configured_agent_authorizer() do
      auth_opts =
        opts
        |> Keyword.drop([:agent_authorizer])
        |> Keyword.put(:prepared_command, prepared)

      case authorizer.(agent_id, command, auth_opts) do
        {:ok, :authorized} -> {:ok, :authorized}
        {:ok, :pending_approval, proposal_id} -> {:ok, :pending_approval, proposal_id}
        {:error, reason} -> {:error, reason}
        _other -> {:error, :invalid_agent_authorizer_result}
      end
    else
      false -> {:error, :invalid_agent_principal}
      {:error, reason} -> {:error, reason}
    end
  rescue
    _error -> {:error, :agent_authorizer_unavailable}
  catch
    _kind, _reason -> {:error, :agent_authorizer_unavailable}
  end

  defp valid_agent_principal?(agent_id) when is_binary(agent_id),
    do: String.trim(agent_id) != ""

  defp valid_agent_principal?(_agent_id), do: false

  defp configured_agent_authorizer do
    case Application.get_env(:arbor_shell, :agent_authorizer) do
      fun when is_function(fun, 3) ->
        {:ok, fun}

      module when is_atom(module) ->
        if function_exported?(module, :authorize_command, 3),
          do: {:ok, &module.authorize_command/3},
          else: {:error, :agent_authorizer_unavailable}

      {module, function} when is_atom(module) and is_atom(function) ->
        if function_exported?(module, function, 3) do
          {:ok,
           fn agent_id, command, opts ->
             apply(module, function, [agent_id, command, opts])
           end}
        else
          {:error, :agent_authorizer_unavailable}
        end

      _other ->
        {:error, :agent_authorizer_unavailable}
    end
  end

  defp register_execution(command, opts) do
    ExecutionRegistry.register(command,
      sandbox: Keyword.get(opts, :sandbox, @default_sandbox),
      cwd: Keyword.get(opts, :cwd),
      id_prefix: Keyword.get(opts, :execution_id_prefix, "exec_")
    )
  end

  defp mark_execution_running(execution_id), do: ExecutionRegistry.mark_running(execution_id)

  # The registry derives the controller from this caller, then the controller
  # atomically adopts the supervised worker before releasing its start message.
  # No PID/Port or copyable mutation credential enters a public projection.
  defp start_async_execution(command, opts, runner) when is_function(runner, 1) do
    case register_execution(command, opts) do
      {:ok, execution_id} ->
        start_registered_async_execution(execution_id, command, opts, runner)

      {:error, reason} ->
        emit_blocked(command, reason)
        {:error, reason}
    end
  end

  defp start_registered_async_execution(execution_id, command, opts, runner) do
    case start_waiting_execution_owner(execution_id, opts, runner) do
      {:ok, owner_pid, start_ref} ->
        case ExecutionRegistry.adopt(execution_id, owner_pid) do
          :ok ->
            emit_started(command, execution_id, opts)
            send(owner_pid, {:start_shell_execution, start_ref})
            {:ok, execution_id}

          {:error, reason} ->
            GenServer.stop(owner_pid, :normal)
            fail_execution(execution_id, reason)
            emit_failed(execution_id, reason)
            {:error, reason}
        end

      {:error, reason} ->
        fail_execution(execution_id, reason)
        emit_failed(execution_id, reason)
        {:error, reason}
    end
  end

  defp start_waiting_execution_owner(execution_id, opts, runner) do
    start_ref = make_ref()

    case DynamicSupervisor.start_child(
           Arbor.Shell.PortSessionSupervisor,
           {ExecutionWorker, {execution_id, opts, runner, start_ref, self()}}
         ) do
      {:ok, owner_pid} -> {:ok, owner_pid, start_ref}
      {:error, reason} -> {:error, reason}
    end
  end

  defp start_tracked_stream(command, executable, args, opts) do
    case register_execution(command, Keyword.put(opts, :execution_id_prefix, "port_")) do
      {:ok, execution_id} ->
        do_start_tracked_stream(execution_id, command, executable, args, opts)

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp do_start_tracked_stream(execution_id, command, executable, args, opts) do
    start_ref = make_ref()

    case PortSession.start_supervised_direct(
           executable,
           args,
           command,
           Keyword.put(opts, :deferred, {execution_id, start_ref})
         ) do
      {:ok, owner_pid} ->
        adopt_and_begin_stream(execution_id, owner_pid, start_ref, command, opts)

      {:error, reason} ->
        _ = fail_execution(execution_id, reason)
        {:error, reason}
    end
  end

  defp adopt_and_begin_stream(execution_id, owner_pid, start_ref, command, opts) do
    case ExecutionRegistry.adopt(execution_id, owner_pid) do
      :ok ->
        remaining =
          Keyword.fetch!(opts, :started_at) + Keyword.fetch!(opts, :timeout) -
            System.monotonic_time(:millisecond)

        result =
          if remaining > 0,
            do: PortSession.begin(owner_pid, start_ref, remaining + 2_000),
            else: {:error, :stream_setup_timeout}

        case result do
          :ok ->
            emit_started(command, execution_id, opts)
            {:ok, execution_id}

          {:error, reason} ->
            _ = ExecutionRegistry.request_cancel(execution_id)
            {:error, reason}
        end

      {:error, reason} ->
        GenServer.stop(owner_pid, :normal)
        _ = fail_execution(execution_id, reason)
        {:error, reason}
    end
  end

  defp complete_execution(execution_id, result) do
    ExecutionRegistry.finish(execution_id, result)
  end

  defp fail_execution(execution_id, reason) do
    ExecutionRegistry.fail(execution_id, reason)
  end

  defp wait_for_result(execution_id, timeout) do
    deadline = System.monotonic_time(:millisecond) + timeout
    do_wait_for_result(execution_id, deadline)
  end

  @terminal_statuses [:completed, :failed, :timed_out, :killed]

  defp wait_for_cancellation(execution_id) do
    deadline = System.monotonic_time(:millisecond) + 3_000

    case do_wait_for_result(execution_id, deadline) do
      {:ok, _result} -> :ok
      {:error, :timeout} -> {:error, :cancellation_timeout}
      {:error, reason} -> {:error, reason}
    end
  end

  defp do_wait_for_result(execution_id, deadline) do
    case ExecutionRegistry.get(execution_id) do
      {:ok, %{status: status, result: result}} when status in @terminal_statuses ->
        {:ok, result}

      {:ok, _} ->
        if System.monotonic_time(:millisecond) < deadline do
          Process.sleep(50)
          do_wait_for_result(execution_id, deadline)
        else
          {:error, :timeout}
        end

      error ->
        error
    end
  end

  # Signal emission

  defp emit_started(command, execution_id, opts) do
    durable_shell_emit(:command_started, %{
      command: truncate_command(command),
      execution_id: execution_id,
      sandbox: Keyword.get(opts, :sandbox, @default_sandbox),
      cwd: Keyword.get(opts, :cwd)
    })
  end

  defp emit_completed(execution_id, result) do
    # Keep established event name `:command_completed`; add killed / output-limit
    # metadata so observers can distinguish ceiling kills from success/timeout.
    durable_shell_emit(:command_completed, %{
      execution_id: execution_id,
      exit_code: result.exit_code,
      duration_ms: result.duration_ms,
      timed_out: Map.get(result, :timed_out, false),
      killed: Map.get(result, :killed, false),
      output_limit_exceeded: Map.get(result, :output_limit_exceeded, false),
      output_truncated: Map.get(result, :output_truncated, false)
    })
  end

  defp emit_failed(execution_id, reason) do
    durable_shell_emit(:command_failed, %{
      execution_id: execution_id,
      reason: inspect(reason)
    })
  end

  defp emit_blocked(command, reason) do
    durable_shell_emit(:command_blocked, %{
      command: truncate_command(command),
      reason: inspect(reason)
    })
  end

  defp durable_shell_emit(type, data) do
    if function_exported?(Signals, :durable_emit, 4) do
      Signals.durable_emit(:shell, type, data, stream_id: "shell:execution")
    else
      Signals.emit(:shell, type, data)
    end
  end

  defp truncate_command(command) do
    if String.length(command) > 200 do
      String.slice(command, 0, 197) <> "..."
    else
      command
    end
  end

  # Shared authorization dispatch — validate and bind the executable before
  # Security/approval work, then execute the exact prepared argv only after an
  # authorized decision. All sync/async/streaming variants use this path.
  defp seed_compiled_build(dest) do
    marker = Path.join(dest, ".arbor-compiled-build-seeded")

    cond do
      Path.type(dest) != :absolute ->
        {:error, :invalid_compiled_build_dest}

      File.regular?(marker) ->
        :ok

      true ->
        case File.lstat(dest) do
          {:ok, %File.Stat{type: :directory}} ->
            case LinuxDependencyBaselineAuthority.checkout_compiled_build_source() do
              {:ok, source} -> copy_linux_compiled_dependency_build(source, dest)
              {:error, :compiled_build_unavailable} -> :ok
              {:error, :linux_dependency_baseline_unavailable} -> :ok
              {:error, reason} -> {:error, reason}
            end

          _other ->
            :ok
        end
    end
  end

  @guest_deps_path "/arbor/deps"
  @guest_build_path "/arbor/build"

  defp copy_compiled_build(source, dest, marker) do
    tree = Path.join(Path.dirname(source), "tree")

    bounds = %{
      build_source: Path.expand(source),
      tree_source: Path.expand(tree)
    }

    with {:ok, names} <- File.ls(source),
         :ok <- copy_seed_names(source, dest, names, bounds),
         :ok <- chmod_seeded_tree(dest),
         :ok <- File.write(marker, "ok\n") do
      :ok
    else
      {:error, reason} -> {:error, {:compiled_build_seed_failed, reason}}
    end
  end

  defp copy_seed_names(_source, _dest, [], _bounds), do: :ok

  defp copy_seed_names(source, dest, [name | rest], bounds) do
    case copy_seed_entry(Path.join(source, name), Path.join(dest, name), bounds) do
      :ok -> copy_seed_names(source, dest, rest, bounds)
      {:error, reason} -> {:error, reason}
    end
  end

  defp copy_seed_entry(source, dest, bounds) do
    case File.lstat(source) do
      {:ok, %File.Stat{type: :directory}} ->
        with :ok <- File.mkdir_p(dest),
             {:ok, names} <- File.ls(source) do
          copy_seed_names(source, dest, names, bounds)
        end

      {:ok, %File.Stat{type: :regular}} ->
        case File.copy(source, dest) do
          {:ok, _count} -> :ok
          {:error, reason} -> {:error, reason}
        end

      {:ok, %File.Stat{type: :symlink}} ->
        recreate_seed_symlink(source, dest, bounds)

      _other ->
        {:error, :compiled_build_seed_failed}
    end
  end

  defp recreate_seed_symlink(source, dest, bounds) do
    with {:ok, target} <- File.read_link(source),
         :ok <- require_relative_seed_symlink(target),
         {:ok, guest} <- seed_guest_target(target, source, bounds),
         :ok <- File.ln_s(guest, dest) do
      :ok
    else
      {:error, :symlink_rejected} -> {:error, :symlink_rejected}
      {:error, reason} -> {:error, reason}
    end
  end

  defp require_relative_seed_symlink(target) when is_binary(target) do
    if Path.type(target) == :relative and target != "" do
      :ok
    else
      {:error, :symlink_rejected}
    end
  end

  defp seed_guest_target(target, source, bounds) do
    resolved = Path.expand(target, Path.dirname(source))

    cond do
      (rel = seed_path_relative(resolved, bounds.build_source)) != nil ->
        {:ok, join_guest(@guest_build_path, rel)}

      (rel = seed_path_relative(resolved, bounds.tree_source)) != nil ->
        {:ok, join_guest(@guest_deps_path, rel)}

      true ->
        {:error, :symlink_rejected}
    end
  end

  defp join_guest(root, "."), do: root
  defp join_guest(root, rel), do: Path.join(root, rel)

  defp seed_path_relative(path, root) do
    path_parts = Path.split(Path.expand(path))
    root_parts = Path.split(Path.expand(root))

    if List.starts_with?(path_parts, root_parts) do
      case Enum.drop(path_parts, length(root_parts)) do
        [] -> "."
        rest -> Path.join(rest)
      end
    end
  end

  defp chmod_seeded_tree(path) do
    case File.lstat(path) do
      {:ok, %File.Stat{type: :directory}} ->
        with :ok <- File.chmod(path, 0o700),
             {:ok, names} <- File.ls(path) do
          Enum.reduce_while(names, :ok, fn name, :ok ->
            case chmod_seeded_tree(Path.join(path, name)) do
              :ok -> {:cont, :ok}
              error -> {:halt, error}
            end
          end)
        end

      {:ok, %File.Stat{type: :regular}} ->
        File.chmod(path, 0o600)

      {:ok, _other} ->
        :ok

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp put_agent_containment(opts, plan) do
    opts
    |> Keyword.drop([:agent_containment, :allowed_paths, :network, :launcher])
    |> Keyword.put(:agent_containment, plan)
    |> Keyword.put(:cwd, plan.cwd)
  end

  defp authorize_and_dispatch(agent_id, command, opts, execute_fn) do
    with {:ok, prepared} <- prepare_agent_command(command, opts) do
      case authorize_prepared_agent_command(agent_id, command, prepared, opts) do
        {:ok, :authorized} ->
          with {:ok, plan} <- AgentContainment.admit(agent_id, prepared, opts) do
            execute_fn.(prepared, put_agent_containment(opts, plan))
          end

        {:ok, :pending_approval, proposal_id} ->
          {:ok, :pending_approval, proposal_id}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end
end
