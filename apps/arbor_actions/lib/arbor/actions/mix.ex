defmodule Arbor.Actions.Mix do
  @moduledoc """
  Elixir `mix` task operations as Jido actions.

  Each action wraps a specific `mix` task (`test`, `quality`, `format`) as a
  capability-distinct operation rather than letting agents reach for raw
  `Shell.Execute`. The win is granularity: an agent granted
  `arbor://action/mix/test` can run tests but cannot run `mix deps.update`,
  whereas raw shell access would conflate them.

  In production, all actions execute through `Arbor.Shell` with `:basic`
  sandboxing and emit `Arbor.Signals` events for observability. Contained Mix
  validation uses Shell's spawn-capable Apple Container path
  (`execute_spawn_capable/3`), which fails closed on pure preflight and
  host admission rather than a missing-backend gate.

  Jido actions `Compile`, `Test`, `Quality`, `Format`, and `Xref` require
  `Arbor.Actions.authorized_principal/2`. Direct `run/2` without the
  facade-issued envelope fails closed and never launches mix. The authorized
  path is `Arbor.Actions.authorize_and_execute/4`, then this module's Mix TCB
  (`run_with_required_workspace/5` / `run_mix/3`). Mix is not sent through
  `Arbor.Shell.authorize_and_execute/3`.

  Host `run_mix/3` and `run_with_required_workspace/5` stay callable without
  a principal.

  ## Actions

  | Action | Description |
  |--------|-------------|
  | `Compile` | Run `mix compile` (Mix compiles attested deps into `MIX_BUILD_PATH`) |
  | `Test` | Run `mix test` (optionally with paths/args) |
  | `Quality` | Run `mix quality` (format-check + credo) |
  | `Format` | Run `mix format` (write or check-only) |
  | `Xref` | Run bounded `mix xref` (graph / stats) |

  ## Examples

      {:ok, result} =
        Arbor.Actions.authorize_and_execute(
          "agent_caller",
          Arbor.Actions.Mix.Test,
          %{path: "/path/to/project", workspace_id: "workspace_1"},
          %{agent_id: "agent_caller"}
        )
      result.exit_code  # => 0
      result.passed    # => true

      {:ok, result} =
        Arbor.Actions.authorize_and_execute(
          "agent_caller",
          Arbor.Actions.Mix.Quality,
          %{path: "/path/to/project", workspace_id: "workspace_1"},
          %{agent_id: "agent_caller"}
        )
      result.passed    # => false (format issues found)
  """

  alias Arbor.Actions.Coding.Workspace
  alias Arbor.Actions.Coding.WorkspaceLeaseRegistry
  alias Arbor.Actions.Config
  alias Arbor.Common.SafePath
  alias Arbor.Contracts.Coding.SourceInventory

  @compile_feedback_text_limit 2_000
  @excerpt_omission_marker "\n...[omitted]...\n"
  # Byte ceiling for operation_outcome retained inside cleanup-failure errors.
  # inspect limit/printable_limit alone does not bound nested term size.
  @cleanup_diagnostic_byte_limit 2_048
  @cleanup_diagnostic_term_depth 4
  @cleanup_diagnostic_list_limit 16
  @cleanup_diagnostic_scalar_bit_limit 256
  @cleanup_diagnostic_binary_byte_limit 256
  # Dependency snapshot / projection setup bounds (Slice 1).
  @snapshot_max_entries 50_000
  @snapshot_max_bytes 512 * 1024 * 1024
  @snapshot_max_depth 48
  @mix_lock_max_bytes 1_048_576
  # Owner-issued basename under the revision-private validation runner directory.
  # Guest path is fixed by Shell; Actions only derives the host path from the
  # owner-issued runner_dir (caller input cannot select either path).
  @source_inventory_basename "source_inventory.json"
  # Fixed closed-environment guest path (mirrors AppleContainerPlanCore).
  # Caller input cannot select this value; module-owned env always sets it.
  @guest_source_inventory_path "/arbor/validation/runner/source_inventory.json"

  # When `bind_committable_tree` is true, reserve this many milliseconds of the
  # remaining outer deadline for the mandatory *postflight* tree binding and
  # stability check before launching the spawn-capable child. Module-owned
  # only — never caller/task/config-overridable.
  #
  # Policy (conservative, in sympathy with existing ceilings):
  # - Tree binding walks up to snapshot_bounds (50k entries / 512 MiB) via
  #   bounded private-index git hash-object / write-tree work.
  # - Default mix_timeout is 300_000 ms; spawn-capable standard max is
  #   600_000 ms. Reserving 60_000 ms leaves most of a healthy validation
  #   budget for the child while covering a second full binding after a
  #   child that nearly exhausts its own timeout.
  # - Fail closed before launch when remaining cannot cover this reserve
  #   plus a positive child timeout; never extend the outer deadline.
  @postflight_tree_binding_reserve_ms 60_000
  # LinuxDependencyBaselineAuthority bounds drift details to atoms or flat,
  # non-empty tuples of atoms. Cap tuple arity again at this facade boundary so
  # a drifting/custom implementation cannot return an unbounded diagnostic.
  @max_baseline_drift_reason_tuple_size 8

  # Path-bearing / code-loading Mix variables are module-owned under contained
  # execution. Caller opts and ambient Application env never become wrapper or
  # root authority; they are scrubbed after resource/runtime env is built.
  @module_owned_env_keys ~w(
    HOME
    TMPDIR
    TMP
    TEMP
    MIX_HOME
    MIX_ARCHIVES
    HEX_HOME
    MIX_BUILD_PATH
    MIX_BUILD_ROOT
    MIX_DEPS_PATH
    ERL_LIBS
    REBAR_CACHE_DIR
    ARBOR_MIX_CONTAINED
    ARBOR_SOURCE_INVENTORY_PATH
    ARBOR_ERLANG_ROOT
    ARBOR_ELIXIR_ROOT
    PATH
  )

  # Narrow safe surface callers may still influence (trusted validation only).
  @safe_caller_env_keys MapSet.new(["MIX_ENV"])

  @doc false
  def mix_timeout, do: 300_000
  @doc false
  def mix_sandbox, do: :basic

  @doc false
  def compile_feedback_text_limit, do: @compile_feedback_text_limit

  @doc false
  @spec compile_argv(map()) :: [String.t()]
  def compile_argv(params \\ %{}) when is_map(params) do
    # Sources-only baselines populate MIX_DEPS_PATH and leave MIX_BUILD_PATH
    # empty. Mix.Tasks.Compile -> deps.loadpaths compiles those deps;
    # --no-deps-check skips that and leaves dep-provided compilers missing.
    # Git must be on PATH so Mix.SCM.Git.lock_status can read checkout .git.
    compile_args = ["compile"]

    if params[:warnings_as_errors] do
      compile_args ++ ["--warnings-as-errors"]
    else
      compile_args
    end
  end

  @doc false
  @spec xref_graph_argv() :: [String.t()]
  def xref_graph_argv, do: ["xref", "graph", "--no-deps-check"]

  @doc false
  @spec test_argv([String.t()]) :: [String.t()]
  def test_argv(paths) when is_list(paths),
    do: ["test", "--no-deps-check", "--" | paths]

  @doc false
  def module_owned_env_keys, do: @module_owned_env_keys

  @doc false
  def safe_caller_env_keys, do: MapSet.to_list(@safe_caller_env_keys)

  @doc false
  def cleanup_diagnostic_byte_limit, do: @cleanup_diagnostic_byte_limit

  @doc false
  def postflight_tree_binding_reserve_ms, do: @postflight_tree_binding_reserve_ms

  @doc false
  def source_inventory_basename, do: @source_inventory_basename

  @doc false
  @spec allocate_spawn_child_timeout(term(), boolean()) ::
          {:ok, pos_integer()} | {:error, :operation_deadline_exceeded}
  def allocate_spawn_child_timeout(remaining_ms, bind_committable_tree?)

  def allocate_spawn_child_timeout(remaining_ms, true)
      when is_integer(remaining_ms) and remaining_ms > 0 do
    reserve = @postflight_tree_binding_reserve_ms

    if remaining_ms > reserve do
      {:ok, remaining_ms - reserve}
    else
      {:error, :operation_deadline_exceeded}
    end
  end

  def allocate_spawn_child_timeout(remaining_ms, false)
      when is_integer(remaining_ms) and remaining_ms > 0 do
    {:ok, remaining_ms}
  end

  def allocate_spawn_child_timeout(_remaining_ms, _bind_committable_tree?),
    do: {:error, :operation_deadline_exceeded}

  @doc false
  def snapshot_bounds do
    %{
      max_entries: @snapshot_max_entries,
      max_bytes: @snapshot_max_bytes,
      max_depth: @snapshot_max_depth
    }
  end

  @doc "Projects bounded compile feedback; `passed` requires no capacity or containment terminal."
  def compile_feedback(%{exit_code: exit_code, stdout: stdout, stderr: stderr} = result) do
    stdout = stdout || ""
    stderr = stderr || ""
    capacity? = shell_capacity_termination?(result)
    containment? = shell_containment_failure?(result)

    %{
      "exit_code" => exit_code,
      "passed" => exit_code == 0 and not capacity? and not containment?,
      "stdout_excerpt" => bounded_excerpt(stdout),
      "stderr_excerpt" => bounded_excerpt(stderr),
      "stdout_truncated" => String.length(stdout) > @compile_feedback_text_limit,
      "stderr_truncated" => String.length(stderr) > @compile_feedback_text_limit,
      "stdout_sha256" => sha256(stdout),
      "stderr_sha256" => sha256(stderr)
    }
  end

  @doc """
  True only when Shell reports an exact containment-failure flag.

  Never classifies from exit codes or stdout/stderr text. Containment is distinct
  from capacity: even when Shell also sets `killed: true` for a containment
  terminal, callers must project `validation_containment_failure`.
  """
  @spec shell_containment_failure?(term()) :: boolean()
  def shell_containment_failure?(result) when is_map(result) do
    shell_flag?(result, :containment_failure)
  end

  def shell_containment_failure?(_result), do: false

  @doc """
  True only when Shell reports an exact capacity-termination flag.

  Never classifies from exit codes or stdout/stderr text. Used by Mix validation
  actions to project `validation_capacity_exceeded` without mistaking ordinary
  nonzero exits for infrastructure capacity.

  Containment is excluded even when Shell also sets `killed: true` on a
  containment terminal — those project as `validation_containment_failure`.
  """
  @spec shell_capacity_termination?(term()) :: boolean()
  def shell_capacity_termination?(result) when is_map(result) do
    not shell_containment_failure?(result) and
      (shell_flag?(result, :timed_out) or shell_flag?(result, :killed) or
         shell_flag?(result, :output_limit_exceeded) or shell_flag?(result, :cancelled))
  end

  def shell_capacity_termination?(_result), do: false

  @doc """
  Closed four-key capacity termination envelope for `validation_capacity_exceeded`.

  Exact schema consumed by `ValidationCapacityTerminal` — must not include
  `containment_failure`. Containment uses `containment_termination_envelope/1`.
  """
  @spec termination_envelope(map()) :: %{required(String.t()) => boolean()}
  def termination_envelope(result) when is_map(result) do
    capacity_termination_envelope(result)
  end

  @doc """
  Closed four-key capacity envelope: timed_out, killed, output_limit_exceeded, cancelled.
  """
  @spec capacity_termination_envelope(map()) :: %{required(String.t()) => boolean()}
  def capacity_termination_envelope(result) when is_map(result) do
    %{
      "timed_out" => shell_flag?(result, :timed_out),
      "killed" => shell_flag?(result, :killed),
      "output_limit_exceeded" => shell_flag?(result, :output_limit_exceeded),
      "cancelled" => shell_flag?(result, :cancelled)
    }
  end

  @doc """
  Closed five-key containment-only envelope for `validation_containment_failure`.

  Distinct from the four-key capacity schema so ordinary capacity evidence is
  not invalidated. Always includes `containment_failure` (true when projected).
  """
  @spec containment_termination_envelope(map()) :: %{required(String.t()) => boolean()}
  def containment_termination_envelope(result) when is_map(result) do
    %{
      "timed_out" => shell_flag?(result, :timed_out),
      "killed" => shell_flag?(result, :killed),
      "output_limit_exceeded" => shell_flag?(result, :output_limit_exceeded),
      "cancelled" => shell_flag?(result, :cancelled),
      "containment_failure" => shell_flag?(result, :containment_failure)
    }
  end

  @doc """
  Project a successful Shell result into public Mix validation fields.

  Order is load-bearing: containment is classified before capacity so a Shell
  result with both `containment_failure: true` and `killed: true` cannot pass
  and cannot be folded into capacity exhaustion.

  Capacity uses the four-key envelope; containment uses the five-key envelope.
  """
  @spec project_shell_validation(map()) :: %{
          exit_code: term(),
          passed: boolean(),
          reason: String.t() | nil,
          termination: %{required(String.t()) => boolean()} | nil
        }
  def project_shell_validation(result) when is_map(result) do
    containment? = shell_containment_failure?(result)
    capacity? = shell_capacity_termination?(result)

    {reason, termination} =
      cond do
        containment? ->
          {"validation_containment_failure", containment_termination_envelope(result)}

        capacity? ->
          {"validation_capacity_exceeded", capacity_termination_envelope(result)}

        true ->
          {nil, nil}
      end

    exit_code = Map.get(result, :exit_code, Map.get(result, "exit_code"))

    %{
      exit_code: exit_code,
      passed: exit_code == 0 and not containment? and not capacity?,
      reason: reason,
      termination: termination
    }
  end

  defp shell_flag?(result, key) when is_atom(key) do
    Map.get(result, key) == true or Map.get(result, Atom.to_string(key)) == true
  end

  defp bounded_excerpt(text) do
    if String.length(text) <= @compile_feedback_text_limit do
      text
    else
      available = @compile_feedback_text_limit - String.length(@excerpt_omission_marker)
      head_length = div(available, 2)
      tail_length = available - head_length

      String.slice(text, 0, head_length) <>
        @excerpt_omission_marker <>
        String.slice(text, -tail_length, tail_length)
    end
  end

  defp sha256(output) do
    :crypto.hash(:sha256, output) |> Base.encode16(case: :lower)
  end

  # ── Closed wrapper + runtime roots ────────────────────────────────

  @doc """
  Resolve the repository-local `./bin/mix` wrapper from trusted Arbor code
  roots already loaded in this BEAM.

  Authority is only loaded application/module code roots that resolve to a
  source umbrella layout (`mix.exs` + `apps/` + executable `bin/mix`).
  `File.cwd/0`, Application env, task/DOT input, candidate Git metadata, and
  caller opts are never consulted. Release packaging of a reviewed wrapper is
  not claimed yet — fail closed until Slice 2 bundles one.
  """
  @spec resolve_mix_wrapper() :: {:ok, String.t()} | {:error, term()}
  def resolve_mix_wrapper do
    resolve_mix_wrapper_from_anchors(code_root_anchors())
  end

  @doc false
  # Test seam: supply explicit anchors; never accepts Application env authority.
  @spec resolve_mix_wrapper_from_anchors([String.t()]) ::
          {:ok, String.t()} | {:error, term()}
  def resolve_mix_wrapper_from_anchors(anchors) when is_list(anchors) do
    anchors
    |> Enum.flat_map(&ancestor_paths/1)
    |> Enum.uniq()
    |> Enum.find_value(fn root ->
      case verify_wrapper_at(root) do
        {:ok, wrapper} -> {:ok, wrapper}
        {:error, _} -> nil
      end
    end)
    |> case do
      {:ok, wrapper} -> {:ok, wrapper}
      nil -> {:error, :mix_wrapper_unavailable}
    end
  end

  # Execution wrapper for projections/run_mix. Production `Arbor.Shell` and any
  # shell without an optional zero-arity `resolve_mix_wrapper/0` still use the
  # code-root public resolver. Configured test shells may expose that callback
  # for the exact absolute wrapper they accept under hermetic builds where
  # loaded BEAM ancestry is severed from the source umbrella.
  defp resolve_execution_mix_wrapper do
    with {:ok, shell_module} <- Config.mix_shell_module() do
      resolve_execution_mix_wrapper(shell_module)
    end
  end

  defp resolve_execution_mix_wrapper(Arbor.Shell), do: resolve_mix_wrapper()

  defp resolve_execution_mix_wrapper(shell_module) when is_atom(shell_module) do
    if function_exported?(shell_module, :resolve_mix_wrapper, 0) do
      try do
        shell_module
        |> apply(:resolve_mix_wrapper, [])
        |> validate_shell_mix_wrapper()
      rescue
        _ -> {:error, :mix_wrapper_unavailable}
      catch
        _, _ -> {:error, :mix_wrapper_unavailable}
      end
    else
      resolve_mix_wrapper()
    end
  end

  defp validate_shell_mix_wrapper({:ok, path}) when is_binary(path) do
    with true <- Path.type(path) == :absolute,
         true <- Path.basename(path) == "mix",
         true <- File.regular?(path),
         true <- executable_file?(path),
         {:ok, canonical} <- SafePath.resolve_real(path),
         true <- Path.basename(canonical) == "mix",
         true <- File.regular?(canonical),
         true <- executable_file?(canonical) do
      {:ok, canonical}
    else
      _ -> {:error, :mix_wrapper_unavailable}
    end
  end

  # Never surface arbitrary callback reasons: malformed tuples, custom errors,
  # and exceptions all fail closed to one closed sentinel.
  defp validate_shell_mix_wrapper(_), do: {:error, :mix_wrapper_unavailable}

  @doc """
  Canonical Erlang and Elixir installation roots derived from the already-loaded
  BEAM runtime. Never caller-controlled.
  """
  @spec runtime_roots() ::
          {:ok, %{erlang_root: String.t(), elixir_root: String.t()}} | {:error, term()}
  def runtime_roots do
    with {:ok, erlang_root} <- resolve_erlang_root(),
         {:ok, elixir_root} <- resolve_elixir_root() do
      {:ok, %{erlang_root: erlang_root, elixir_root: elixir_root}}
    end
  end

  # ── Validation resource helper ────────────────────────────────────

  @doc """
  Acquire exactly one owner-scoped validation resource for `workspace_id`, run
  `fun` with the public resource view, and release on success, error, raise, or
  throw.

  Cleanup is enforcing on ordinary returns: a release failure becomes
  `{:error, {:validation_resource_cleanup_failed, ...}}` and never reports
  validation success. Raise/throw/exit attempt cleanup exactly once then
  re-raise; retained cleanup failures are discoverable via
  `last_validation_cleanup_failure/0`.
  """
  @spec with_validation_resource(String.t(), map(), (map() -> result)) ::
          result | {:error, term()}
        when result: term()
  def with_validation_resource(workspace_id, context, fun)
      when is_binary(workspace_id) and is_map(context) and is_function(fun, 1) do
    with_validation_resource(workspace_id, context, fun, [])
  end

  def with_validation_resource(_workspace_id, _context, _fun),
    do: {:error, :invalid_validation_resource_request}

  @spec with_validation_resource(String.t(), map(), (map() -> result), keyword()) ::
          result | {:error, term()}
        when result: term()
  def with_validation_resource(workspace_id, context, fun, opts)
      when is_binary(workspace_id) and is_map(context) and is_function(fun, 1) and is_list(opts) do
    Process.delete({__MODULE__, :last_validation_cleanup_failure})
    caller = validation_caller(context)
    timeout = Keyword.get(opts, :timeout, mix_timeout())
    deadline_ms = Keyword.get(opts, :deadline_ms) || absolute_deadline(timeout)

    case remaining_timeout(deadline_ms) do
      {:error, _} = error ->
        error

      {:ok, _remaining} ->
        acquire_opts =
          caller
          |> Map.put(:deadline_ms, deadline_ms)
          |> Map.put(:snapshot_bounds, snapshot_bounds())
          |> maybe_put_committable_snapshot(opts)

        case WorkspaceLeaseRegistry.acquire_validation_resource(workspace_id, acquire_opts) do
          {:ok, resource} ->
            outcome =
              try do
                case remaining_timeout(deadline_ms) do
                  {:ok, _} ->
                    {:return, fun.(resource)}

                  {:error, reason} ->
                    {:return, {:error, reason}}
                end
              rescue
                error ->
                  {:raise, error, __STACKTRACE__}
              catch
                :throw, value ->
                  {:throw, value}

                :exit, reason ->
                  {:exit, reason}
              end

            # Cleanup remains bounded and is attempted even after deadline expiry.
            cleanup =
              WorkspaceLeaseRegistry.release_validation_resource(resource.resource_id, caller)

            settle_validation_outcome(outcome, cleanup, resource.resource_id)

          {:error, reason} ->
            {:error, reason}
        end
    end
  end

  def with_validation_resource(_workspace_id, _context, _fun, _opts),
    do: {:error, :invalid_validation_resource_request}

  @doc """
  Bind an existing object-backed validation resource and run `fun` without
  acquiring or releasing. Lifecycle stays with the graph until publish/release.
  """
  @spec with_existing_object_backed_validation_resource(
          String.t(),
          map(),
          (map() -> result),
          keyword()
        ) :: result | {:error, term()}
        when result: term()
  def with_existing_object_backed_validation_resource(resource_id, context, fun, opts \\ [])

  def with_existing_object_backed_validation_resource(resource_id, context, fun, opts)
      when is_binary(resource_id) and is_map(context) and is_function(fun, 1) and is_list(opts) do
    caller =
      context
      |> validation_caller()
      |> Map.merge(%{
        workspace_id: Keyword.get(opts, :workspace_id),
        source_commit_oid: Keyword.get(opts, :source_commit_oid),
        expected_tree_oid: Keyword.get(opts, :expected_tree_oid),
        candidate_materialization_digest: Keyword.get(opts, :candidate_materialization_digest),
        acquired_base_commit: Keyword.get(opts, :acquired_base_commit),
        evidence_ref: Keyword.get(opts, :evidence_ref)
      })

    server =
      Keyword.get(opts, :server) ||
        Map.get(context, :workspace_registry) ||
        Map.get(context, "workspace_registry") ||
        Map.get(caller, :server)

    caller = if server, do: Map.put(caller, :server, server), else: caller

    server_opts = if server, do: [server: server], else: []

    with {:ok, _lease} <-
           WorkspaceLeaseRegistry.ensure_active_by_lineage(
             Keyword.get(opts, :workspace_id),
             Map.get(caller, :task_id),
             Map.get(caller, :principal_id),
             server_opts
           ),
         {:ok, resource} <-
           WorkspaceLeaseRegistry.bind_existing_object_backed_validation_resource(
             resource_id,
             caller
           ),
         resource <- if(server, do: Map.put(resource, :server, server), else: resource),
         :ok <- recapture_committable_snapshot(resource) do
      candidate_path =
        Map.get(resource, "candidate_path") || Map.get(resource, :candidate_path)

      worktree_path = Keyword.get(opts, :worktree_path)

      cond do
        not is_binary(candidate_path) or candidate_path == "" ->
          {:error, :validation_infrastructure_failed}

        is_binary(worktree_path) and candidate_path == worktree_path ->
          {:error, :validation_infrastructure_failed}

        true ->
          fun.(resource)
      end
    else
      {:error, reason} -> {:error, reason}
    end
  end

  def with_existing_object_backed_validation_resource(_resource_id, _context, _fun, _opts),
    do: {:error, :invalid_validation_resource_request}

  defp maybe_put_committable_snapshot(acquire_opts, opts) when is_list(opts) do
    if Keyword.get(opts, :committable_snapshot) == true do
      acquire_opts
      |> Map.put(:committable_snapshot, true)
      |> Map.put(:expected_tree_oid, Keyword.get(opts, :expected_tree_oid))
      |> Map.put(:expected_head, Keyword.get(opts, :expected_head))
      |> Map.put(:blob_manifest, Keyword.get(opts, :blob_manifest))
    else
      acquire_opts
    end
  end

  @doc false
  def recapture_committable_snapshot(resource, opts \\ [])

  def recapture_committable_snapshot(resource, opts) when is_map(resource) and is_list(opts) do
    snapshot_owner_call(
      resource,
      opts,
      &WorkspaceLeaseRegistry.recapture_committable_snapshot/2
    )
  end

  def recapture_committable_snapshot(_resource, _opts) do
    {:error, :validation_resource_required}
  end

  @doc false
  def bind_committable_snapshot(resource, opts \\ [])

  def bind_committable_snapshot(resource, opts) when is_map(resource) and is_list(opts) do
    snapshot_owner_call(
      resource,
      opts,
      &WorkspaceLeaseRegistry.bind_committable_snapshot/2
    )
  end

  def bind_committable_snapshot(_resource, _opts), do: {:error, :validation_resource_required}

  defp snapshot_owner_call(resource, opts, fun)
       when is_map(resource) and is_list(opts) and is_function(fun, 2) do
    resource_id = Map.get(resource, :resource_id) || Map.get(resource, "resource_id")
    task_id = Map.get(resource, :task_id) || Map.get(resource, "task_id")
    principal_id = Map.get(resource, :principal_id) || Map.get(resource, "principal_id")

    if is_binary(resource_id) and resource_id != "" do
      caller =
        %{
          task_id: task_id,
          principal_id: principal_id,
          workspace_id: resource_field(resource, :workspace_id),
          source_commit_oid: resource_field(resource, :source_commit_oid),
          expected_tree_oid: resource_field(resource, :expected_tree_oid),
          candidate_materialization_digest:
            resource_field(resource, :candidate_materialization_digest) ||
              resource_field(resource, :descriptor_digest),
          acquired_base_commit:
            resource_field(resource, :acquired_base_commit) ||
              resource_field(resource, :base_commit),
          evidence_ref:
            resource_field(resource, :evidence_ref) || resource_field(resource, :hidden_ref),
          validation_resource_id: resource_id,
          server: resource_field(resource, :server)
        }
        |> maybe_put_caller_bound(:max_entries, Keyword.get(opts, :max_entries))
        |> maybe_put_caller_bound(:max_bytes, Keyword.get(opts, :max_bytes))
        |> maybe_put_caller_bound(:max_depth, Keyword.get(opts, :max_depth))

      with :ok <- require_object_backed_child_identities(resource) do
        fun.(resource_id, caller)
      end
    else
      {:error, :validation_resource_required}
    end
  end

  defp require_object_backed_child_identities(resource) do
    if resource_field(resource, :candidate_source) == "object_backed_private_snapshot" do
      required = [
        :resource_id,
        :workspace_id,
        :task_id,
        :principal_id,
        :source_commit_oid,
        :expected_tree_oid,
        :candidate_materialization_digest,
        :acquired_base_commit,
        :evidence_ref
      ]

      if Enum.all?(required, fn key ->
           value = resource_field(resource, key)
           is_binary(value) and value != "" and String.valid?(value)
         end) do
        :ok
      else
        {:error, :incomplete_immutable_review_binding}
      end
    else
      :ok
    end
  end

  defp maybe_put_caller_bound(caller, key, value)
       when is_map(caller) and is_atom(key) and is_integer(value) and value >= 0,
       do: Map.put(caller, key, value)

  defp maybe_put_caller_bound(caller, _key, _value), do: caller

  @doc false
  def last_validation_cleanup_failure do
    Process.get({__MODULE__, :last_validation_cleanup_failure})
  end

  defp settle_validation_outcome({:return, result}, cleanup, resource_id) do
    case cleanup do
      {:ok, _} ->
        result

      {:error, reason} ->
        diagnostic = bound_cleanup_diagnostic(result)

        {:error,
         {:validation_resource_cleanup_failed,
          %{
            resource_id: resource_id,
            cleanup_reason: reason,
            operation_outcome: diagnostic
          }}}
    end
  end

  defp settle_validation_outcome({:raise, error, stack}, cleanup, resource_id) do
    record_cleanup_if_failed(cleanup, resource_id, :raise)
    reraise error, stack
  end

  defp settle_validation_outcome({:throw, value}, cleanup, resource_id) do
    record_cleanup_if_failed(cleanup, resource_id, :throw)
    throw(value)
  end

  defp settle_validation_outcome({:exit, reason}, cleanup, resource_id) do
    record_cleanup_if_failed(cleanup, resource_id, :exit)
    exit(reason)
  end

  defp record_cleanup_if_failed({:ok, _}, _resource_id, _kind), do: :ok

  defp record_cleanup_if_failed({:error, reason}, resource_id, kind) do
    Process.put(
      {__MODULE__, :last_validation_cleanup_failure},
      %{resource_id: resource_id, reason: reason, during: kind}
    )

    :ok
  end

  @doc false
  # Total, non-raising diagnostic formatter for cleanup failure payloads.
  def bound_cleanup_diagnostic(result) do
    try do
      result
      |> bound_diagnostic_term(@cleanup_diagnostic_term_depth)
      |> safe_inspect_diagnostic()
      |> truncate_bytes_raw(@cleanup_diagnostic_byte_limit)
    rescue
      _ -> ":truncated"
    catch
      _, _ -> ":truncated"
    end
  end

  defp safe_inspect_diagnostic(term) do
    inspect(term,
      limit: @cleanup_diagnostic_list_limit,
      printable_limit: @cleanup_diagnostic_binary_byte_limit,
      pretty: false,
      structs: false
    )
  rescue
    _ -> ":truncated"
  end

  # Total walker: never raises, never follows improper lists unbounded, never
  # materializes huge integers as full decimal strings.
  defp bound_diagnostic_term(term, depth) when depth <= 0 do
    cond do
      is_binary(term) -> truncate_bytes_raw(term, 64)
      is_atom(term) -> term
      is_boolean(term) or is_nil(term) -> term
      is_integer(term) -> bound_integer(term)
      is_float(term) -> term
      true -> :truncated
    end
  end

  defp bound_diagnostic_term(term, _depth) when is_binary(term) do
    truncate_bytes_raw(term, @cleanup_diagnostic_binary_byte_limit)
  end

  defp bound_diagnostic_term(term, _depth) when is_atom(term), do: term
  defp bound_diagnostic_term(term, _depth) when is_boolean(term) or is_nil(term), do: term
  defp bound_diagnostic_term(term, _depth) when is_float(term), do: term
  defp bound_diagnostic_term(term, _depth) when is_integer(term), do: bound_integer(term)

  defp bound_diagnostic_term(term, depth) when is_list(term) do
    take_list_prefix(term, @cleanup_diagnostic_list_limit, depth, 0, [])
  rescue
    _ -> :truncated
  end

  defp bound_diagnostic_term(%{} = term, depth) do
    # Structs and maps: walk at most N pairs without relying on full Enum.
    {taken, count} =
      Enum.reduce_while(term, {[], 0}, fn {k, v}, {acc, n} ->
        if n >= @cleanup_diagnostic_list_limit do
          {:halt, {acc, n + 1}}
        else
          entry = {
            bound_diagnostic_term(k, depth - 1),
            bound_diagnostic_term(v, depth - 1)
          }

          {:cont, {[entry | acc], n + 1}}
        end
      end)

    base = Map.new(Enum.reverse(taken))

    if count > @cleanup_diagnostic_list_limit do
      Map.put(base, :truncated, true)
    else
      base
    end
  rescue
    _ -> :truncated
  end

  defp bound_diagnostic_term(term, depth) when is_tuple(term) do
    size = tuple_size(term)
    limit = min(size, @cleanup_diagnostic_list_limit)

    elements =
      for i <- 0..(limit - 1)//1 do
        bound_diagnostic_term(elem(term, i), depth - 1)
      end

    if size > limit do
      List.to_tuple(elements ++ [:truncated])
    else
      List.to_tuple(elements)
    end
  rescue
    _ -> :truncated
  end

  defp bound_diagnostic_term(term, _depth)
       when is_pid(term) or is_reference(term) or is_function(term) or is_port(term) do
    :truncated
  end

  defp bound_diagnostic_term(_term, _depth), do: :truncated

  defp take_list_prefix([], _limit, _depth, _n, acc), do: Enum.reverse(acc)

  defp take_list_prefix([head | tail], limit, depth, n, acc) when n < limit do
    take_list_prefix(
      tail,
      limit,
      depth,
      n + 1,
      [bound_diagnostic_term(head, depth - 1) | acc]
    )
  end

  defp take_list_prefix([_head | _tail], _limit, _depth, _n, acc) do
    Enum.reverse([:truncated | acc])
  end

  # Improper list tail (not a list): stop without raising.
  defp take_list_prefix(improper_tail, _limit, depth, _n, acc) do
    Enum.reverse([
      {:improper_tail, bound_diagnostic_term(improper_tail, depth - 1)} | acc
    ])
  end

  # Bit-size without allocating a binary proportional to the integer magnitude.
  defp bound_integer(n) when is_integer(n) do
    bits = integer_bit_length(n)

    if bits <= @cleanup_diagnostic_scalar_bit_limit do
      n
    else
      {:truncated_integer, bits}
    end
  rescue
    _ -> :truncated
  end

  defp integer_bit_length(n) when n < 0, do: integer_bit_length(-n) + 1
  defp integer_bit_length(0), do: 1

  defp integer_bit_length(n) when is_integer(n) and n > 0 do
    integer_bit_length_loop(n, 0)
  end

  defp integer_bit_length_loop(0, acc), do: acc

  defp integer_bit_length_loop(_n, acc) when acc > @cleanup_diagnostic_scalar_bit_limit * 4 do
    # Early exit — already far past the retain threshold; avoid long loops on
    # pathological bignums beyond what we need for classification.
    acc
  end

  defp integer_bit_length_loop(n, acc) do
    integer_bit_length_loop(Bitwise.bsr(n, 1), acc + 1)
  end

  # Byte-bounded truncation that never raises on invalid UTF-8.
  defp truncate_bytes_raw(binary, max_bytes)
       when is_binary(binary) and is_integer(max_bytes) and max_bytes >= 0 do
    size = byte_size(binary)

    cond do
      size <= max_bytes ->
        if String.valid?(binary), do: binary, else: sanitize_binary(binary, size)

      max_bytes <= 0 ->
        ""

      true ->
        part = binary_part(binary, 0, max_bytes)
        if String.valid?(part), do: part, else: sanitize_binary(part, max_bytes)
    end
  rescue
    _ -> ""
  end

  defp truncate_bytes_raw(_other, _max_bytes), do: ":truncated"

  defp sanitize_binary(binary, max_bytes) when is_binary(binary) do
    # Drop trailing incomplete UTF-8 sequence without raising.
    take_valid_prefix(binary, max_bytes)
  rescue
    _ -> ""
  end

  defp take_valid_prefix(_binary, max_bytes) when max_bytes <= 0, do: ""

  defp take_valid_prefix(binary, max_bytes) do
    part = binary_part(binary, 0, min(byte_size(binary), max_bytes))

    case :unicode.characters_to_binary(part, :utf8, :utf8) do
      bin when is_binary(bin) ->
        bin

      {:incomplete, incomplete, _rest} when is_binary(incomplete) ->
        incomplete

      {:error, good, _rest} when is_binary(good) ->
        good

      _ ->
        if max_bytes > 1, do: take_valid_prefix(binary, max_bytes - 1), else: ""
    end
  rescue
    _ -> ""
  end

  @doc """
  Build typed filesystem projections for a validation resource and revision.

  Read-only projections cover trusted runtime roots and the closed Mix wrapper.
  Read-write projections are revision-private only — never the validation root,
  never the opposite revision, never shared staged evidence.

  The revision runtime parent (`candidate_runtime_path` / `base_runtime_path`)
  remains lifecycle/cleanup ownership only: it is never projected. Guest mounts
  receive typed children (home, tmp, build, validation_runner, validation_result)
  plus worktree and deps. The runner directory is read-only; the result directory
  is the only writable projection for harness evidence.
  """
  @spec projections_for_resource(map()) ::
          {:ok, %{read_only: [map()], read_write: [map()], revision: String.t()}}
          | {:error, term()}
  def projections_for_resource(resource) when is_map(resource) do
    projections_for_resource(resource, :candidate)
  end

  def projections_for_resource(_), do: {:error, :invalid_validation_resource}

  @spec projections_for_resource(map(), :candidate | :base) ::
          {:ok, %{read_only: [map()], read_write: [map()], revision: String.t()}}
          | {:error, term()}
  def projections_for_resource(resource, revision)
      when is_map(resource) and revision in [:candidate, :base] do
    with {:ok, wrapper} <- resolve_execution_mix_wrapper() do
      build_projections_for_resource(resource, revision, wrapper)
    end
  end

  def projections_for_resource(_, _), do: {:error, :invalid_validation_resource}

  # Internal projection builder: uses a caller-supplied, already-validated
  # absolute Mix wrapper so run_mix can resolve shell+wrapper once and project
  # that exact identity. Public projections_for_resource/2 resolves normally.
  defp build_projections_for_resource(resource, revision, wrapper)
       when is_map(resource) and revision in [:candidate, :base] and is_binary(wrapper) do
    with {:ok, roots} <- runtime_roots(),
         {:ok, paths} <- revision_private_paths(resource, revision) do
      read_only = [
        projection(roots.erlang_root, :read_only, :runtime_erlang),
        projection(roots.elixir_root, :read_only, :runtime_elixir),
        projection(wrapper, :read_only, :mix_wrapper),
        projection(paths.runner_dir_path, :read_only, :validation_runner)
      ]

      snapshot? = resource_field(resource, :source_projection) == :read_only

      {read_only, worktree_entries} =
        if snapshot? and revision == :candidate do
          {[projection(paths.worktree_path, :read_only, :validation_source) | read_only], []}
        else
          {read_only, [{paths.worktree_path, :worktree}]}
        end

      # Never project the runtime parent: it owns the sibling typed children.
      # Mount only those children and worktree/deps so guest code cannot reach
      # unprojected control artifacts or create ancestor/descendant mount overlap.
      read_write =
        (worktree_entries ++
           [
             {paths.home_path, :home},
             {paths.tmp_path, :tmp},
             {paths.build_path, :build},
             {paths.deps_path, :deps},
             {paths.result_dir_path, :validation_result}
           ])
        |> Enum.reject(fn {path, _} -> is_nil(path) or path == "" end)
        |> Enum.map(fn {path, purpose} -> projection(path, :read_write, purpose) end)

      {:ok, %{read_only: read_only, read_write: read_write, revision: Atom.to_string(revision)}}
    end
  end

  defp build_projections_for_resource(_, _, _), do: {:error, :invalid_validation_resource}

  @doc """
  Build the module-owned contained Mix environment from a live validation
  resource.

  Path-bearing keys always come from the resource and runtime roots. Caller
  `env` may only contribute `MIX_ENV`. Returns only resource-backed live paths;
  without a validation resource this fails closed with
  `:validation_resource_required` (ephemeral trees are owned privately by
  `run_mix/3` for a single invocation).
  """
  @spec contained_mix_env(keyword()) :: {:ok, map()} | {:error, term()}
  def contained_mix_env(opts \\ []) when is_list(opts) do
    resource = Keyword.get(opts, :validation_resource)

    if is_map(resource) do
      case contained_mix_env_owned(opts) do
        {:ok, env, nil} ->
          {:ok, env}

        {:ok, _env, ephemeral_root} when is_binary(ephemeral_root) ->
          cleanup_ephemeral_root(ephemeral_root)
          {:error, :validation_resource_required}

        other ->
          other
      end
    else
      {:error, :validation_resource_required}
    end
  end

  # Private: may allocate an ephemeral private tree for one `run_mix/3` call.
  # Caller must cleanup `ephemeral_root` when non-nil.
  defp contained_mix_env_owned(opts) when is_list(opts) do
    revision = Keyword.get(opts, :validation_revision, :candidate)
    resource = Keyword.get(opts, :validation_resource)
    project_path = Keyword.get(opts, :project_path)

    with {:ok, roots} <- runtime_roots(),
         {:ok, resource_paths, ephemeral_root} <-
           resource_env_paths(resource, revision, project_path) do
      safe_caller = scrub_caller_env(Keyword.get(opts, :env, %{}))
      defaults = Keyword.get(opts, :default_env, %{})

      env =
        %{}
        |> Map.merge(scrub_caller_env(defaults))
        |> Map.merge(safe_caller)
        |> then(&enforce_module_owned_keys(&1, roots, resource_paths))

      {:ok, env, ephemeral_root}
    end
  end

  # ── Shared command runner ─────────────────────────────────────────

  @doc false
  @spec run_mix(String.t(), [String.t()], keyword()) ::
          {:ok, map()} | {:error, String.t() | Config.mix_shell_module_error() | term()}
  def run_mix(path, args, opts \\ []) do
    resource = Keyword.get(opts, :validation_resource)

    # Production path: owner-issued validation resource + typed projections are
    # mandatory. No ephemeral no-workspace bypass.
    if is_nil(resource) or not is_map(resource) do
      {:error, :validation_resource_required}
    else
      do_run_mix(path, args, opts)
    end
  end

  defp do_run_mix(path, args, opts) do
    timeout = Keyword.get(opts, :timeout, mix_timeout())
    deadline_ms = Keyword.get(opts, :deadline_ms) || absolute_deadline(timeout)
    resource = Keyword.get(opts, :validation_resource)
    revision = Keyword.get(opts, :validation_revision, :candidate)
    bind_tree? = Keyword.get(opts, :bind_committable_tree, true)

    opts =
      opts
      |> Keyword.put(:validation_resource, resource)
      |> Keyword.put(:validation_revision, revision)
      |> Keyword.put(:default_env, default_mix_env(args))
      |> Keyword.put(:deadline_ms, deadline_ms)
      |> maybe_put_resource_expected_tree(resource)

    case remaining_timeout(deadline_ms) do
      {:error, reason} ->
        {:error, reason}

      {:ok, _remaining} ->
        case prepare_mix_invocation(path, opts) do
          {:ok, prepared} ->
            execute_prepared_mix(prepared, args, deadline_ms, bind_tree?, opts)

          {:error, reason, ephemeral_root} ->
            settle_ephemeral_cleanup({:error, reason}, ephemeral_root)

          {:error, reason} ->
            format_prepare_error(reason)
        end
    end
  end

  # One absolute outer deadline for the whole invocation. When tree binding is
  # enabled, reserve a module-owned slice of the *current* remaining budget for
  # postflight binding before the child is launched so a child that uses its
  # full timeout cannot starve the mandatory after-execution binding.
  #
  # Pre-execution binding also publishes the attested source-inventory manifest
  # into the owner-issued runner directory before candidate code starts.
  #
  # When `:expected_tree_oid` is present it is owner-derived control data: admit
  # it, recapture the prelaunch tree, and fail closed before inventory publish
  # or spawn when the recapture differs. Never adopt the recapture as identity.
  defp execute_prepared_mix(prepared, args, deadline_ms, bind_tree?, opts) do
    try do
      with {:ok, _} <- remaining_timeout(deadline_ms),
           {:ok, expected_tree} <-
             admit_expected_tree_oid(Keyword.get(opts, :expected_tree_oid)),
           {:ok, before_binding} <-
             maybe_tree_binding(
               prepared.cwd,
               bind_tree?,
               deadline_ms,
               Keyword.put(opts, :include_paths, true)
             ),
           :ok <- assert_expected_tree(before_binding, expected_tree, bind_tree?),
           {:ok, inventory_meta} <-
             publish_or_verify_source_inventory(prepared, before_binding, opts),
           {:ok, rem_after_bind} <- remaining_timeout(deadline_ms),
           {:ok, child_timeout} <- allocate_spawn_child_timeout(rem_after_bind, bind_tree?),
           {:ok, result} <-
             invoke_spawn_capable(prepared, args, child_timeout, opts),
           {:ok, after_binding} <-
             maybe_tree_binding(
               prepared.cwd,
               bind_tree?,
               deadline_ms,
               Keyword.put(opts, :include_paths, false)
             ),
           :ok <- assert_tree_stable(before_binding, after_binding) do
        result =
          if is_map(before_binding) do
            result
            |> Map.put(:validated_tree_oid, before_binding.tree_oid)
            |> Map.put(:validated_head, before_binding.head)
            |> maybe_put_inventory_evidence(inventory_meta)
          else
            result
          end

        settle_ephemeral_cleanup({:ok, result}, prepared.ephemeral_root)
      else
        {:error, reason} ->
          settle_ephemeral_cleanup({:error, reason}, prepared.ephemeral_root)
      end
    rescue
      error ->
        _ = settle_ephemeral_cleanup({:error, :mix_execution_crashed}, prepared.ephemeral_root)
        reraise error, __STACKTRACE__
    catch
      kind, reason ->
        _ = settle_ephemeral_cleanup({:error, :mix_execution_crashed}, prepared.ephemeral_root)

        case kind do
          :throw -> throw(reason)
          :exit -> exit(reason)
        end
    end
  end

  # Optional internal `:resource_profile` is forwarded unchanged to Shell.
  # Actions does not default, normalize, or drop invalid values — Shell owns
  # closed-profile validation (`:standard` | `:intensive`).
  # Unit owner binding is taken only from the source-owned validation resource
  # (WorkspaceLeaseRegistry lease fields projected on the resource view) —
  # never from arbitrary action context task_id/principal_id.
  defp invoke_spawn_capable(prepared, args, remaining, opts) do
    with {:ok, unit_owner} <-
           unit_owner_from_validation_resource(Keyword.get(opts, :validation_resource)) do
      shell_opts =
        [
          cwd: prepared.cwd,
          timeout: remaining,
          sandbox: mix_sandbox(),
          env: prepared.env,
          clear_env: true,
          filesystem_projections: prepared.projections,
          unit_owner: unit_owner
        ]
        |> Enum.reject(fn {_k, v} -> is_nil(v) end)
        |> maybe_put_resource_profile(opts)

      case prepared.shell_module.execute_spawn_capable(prepared.wrapper, args, shell_opts) do
        {:ok, result} -> {:ok, result}
        {:error, reason} -> {:error, inspect(reason)}
      end
    else
      {:error, reason} -> {:error, inspect(reason)}
    end
  end

  @doc false
  def unit_owner_from_validation_resource(resource) when is_map(resource) do
    with {:ok, validation_resource_id} <- fetch_resource_owner_field(resource, :resource_id),
         {:ok, workspace_id} <- fetch_resource_owner_field(resource, :workspace_id),
         {:ok, task_id} <- fetch_resource_owner_field(resource, :task_id),
         {:ok, principal_id} <- fetch_resource_owner_field(resource, :principal_id) do
      {:ok,
       %{
         validation_resource_id: validation_resource_id,
         workspace_id: workspace_id,
         task_id: task_id,
         principal_id: principal_id
       }}
    else
      :error -> {:error, :incomplete_unit_owner}
      {:error, reason} -> {:error, reason}
    end
  end

  def unit_owner_from_validation_resource(_), do: {:error, :validation_resource_required}

  defp fetch_resource_owner_field(resource, key) when is_atom(key) do
    case {Map.fetch(resource, key), Map.fetch(resource, Atom.to_string(key))} do
      {{:ok, _atom_value}, {:ok, _string_value}} ->
        {:error, :ambiguous_unit_owner}

      {{:ok, value}, :error} when is_binary(value) and value != "" ->
        {:ok, value}

      {:error, {:ok, value}} when is_binary(value) and value != "" ->
        {:ok, value}

      _ ->
        :error
    end
  end

  defp maybe_put_resource_expected_tree(opts, resource) when is_list(opts) and is_map(resource) do
    resource_oid = resource_field(resource, :expected_tree_oid)

    oid =
      if snapshot_source?(resource) do
        resource_oid
      else
        Keyword.get(opts, :expected_tree_oid) || resource_oid
      end

    case oid do
      oid when is_binary(oid) and oid != "" -> Keyword.put(opts, :expected_tree_oid, oid)
      _missing -> opts
    end
  end

  defp maybe_put_resource_expected_tree(opts, _resource), do: opts

  defp maybe_put_resource_profile(shell_opts, opts) do
    case Keyword.fetch(opts, :resource_profile) do
      {:ok, profile} -> Keyword.put(shell_opts, :resource_profile, profile)
      :error -> shell_opts
    end
  end

  defp prepare_mix_invocation(path, opts) do
    resource = Keyword.get(opts, :validation_resource)
    revision = Keyword.get(opts, :validation_revision, :candidate)
    deadline_ms = Keyword.get(opts, :deadline_ms)

    with {:ok, _} <- remaining_timeout(deadline_ms),
         {:ok, canonical_path} <- SafePath.resolve_real(path),
         true <- File.dir?(canonical_path) || {:error, :invalid_mix_worktree},
         :ok <- bind_cwd_to_revision(resource, revision, canonical_path),
         {:ok, shell_module} <- Config.mix_shell_module(),
         {:ok, wrapper} <- resolve_execution_mix_wrapper(shell_module),
         :ok <- validate_validation_mix_lock(resource, revision, canonical_path),
         {:ok, _} <- remaining_timeout(deadline_ms) do
      case build_contained_env(canonical_path, opts, shell_module) do
        {:ok, env, ephemeral_root} ->
          case remaining_timeout(deadline_ms) do
            {:ok, _} ->
              finish_prepare(
                canonical_path,
                wrapper,
                env,
                ephemeral_root,
                resource,
                revision,
                shell_module
              )

            {:error, reason} ->
              {:error, reason, ephemeral_root}
          end

        {:error, reason} ->
          {:error, reason}
      end
    else
      false -> {:error, :invalid_mix_worktree}
      {:error, reason} -> {:error, reason}
      other -> {:error, other}
    end
  end

  defp finish_prepare(cwd, wrapper, env, ephemeral_root, resource, revision, shell_module) do
    # Reuse the already-validated wrapper from prepare so the projected
    # mix_wrapper path is identical to the executable passed to the shell.
    # Do not re-resolve Config.mix_shell_module/0 or the wrapper here.
    case require_projections(resource, revision, wrapper) do
      {:ok, projections} ->
        {:ok,
         %{
           cwd: cwd,
           wrapper: wrapper,
           env: env,
           projections: projections,
           shell_module: shell_module,
           ephemeral_root: ephemeral_root
         }}

      {:error, reason} ->
        {:error, reason, ephemeral_root}

      other ->
        {:error, other, ephemeral_root}
    end
  end

  defp build_contained_env(project_path, opts, shell_module) do
    # Always require a live validation resource — never allocate a production
    # ephemeral execution root for project code.
    resource = Keyword.get(opts, :validation_resource)

    if is_map(resource) do
      case contained_mix_env_owned(Keyword.put(opts, :project_path, project_path)) do
        {:ok, env, nil} ->
          case seed_compiled_build(env, shell_module) do
            :ok -> {:ok, env, nil}
            {:error, reason} -> {:error, reason}
          end

        {:ok, _env, ephemeral_root} when is_binary(ephemeral_root) ->
          case cleanup_ephemeral_root(ephemeral_root) do
            :ok -> {:error, :validation_resource_required}
            {:error, reason} -> {:error, {:ephemeral_cleanup_failed, reason}}
          end

        {:error, reason} ->
          {:error, reason}
      end
    else
      {:error, :validation_resource_required}
    end
  end

  defp seed_compiled_build(%{"MIX_BUILD_PATH" => dest}, shell_module)
       when is_binary(dest) and dest != "" and is_atom(shell_module) do
    invoke_compiled_build_seed(shell_module, dest)
  end

  defp seed_compiled_build(_env, _shell_module), do: :ok

  defp invoke_compiled_build_seed(shell_module, dest) do
    if function_exported?(shell_module, :seed_linux_compiled_dependency_build, 1) do
      try do
        shell_module
        |> apply(:seed_linux_compiled_dependency_build, [dest])
        |> validate_compiled_build_seed_result()
      rescue
        _ -> {:error, :compiled_dependency_build_seed_callback_failed}
      catch
        _, _ -> {:error, :compiled_dependency_build_seed_callback_failed}
      end
    else
      {:error, :compiled_dependency_build_seed_callback_failed}
    end
  end

  defp validate_compiled_build_seed_result(:ok), do: :ok

  defp validate_compiled_build_seed_result(
         {:error, :linux_dependency_baseline_authority_unavailable} = error
       ),
       do: error

  defp validate_compiled_build_seed_result(
         {:error, {:linux_dependency_baseline_drift, reason}} = error
       ) do
    if bounded_baseline_drift_reason?(reason) do
      error
    else
      {:error, :compiled_dependency_build_seed_callback_failed}
    end
  end

  defp validate_compiled_build_seed_result({:error, :invalid_compiled_build_dest} = error),
    do: error

  defp validate_compiled_build_seed_result(
         {:error, {:compiled_build_seed_failed, reason}} = error
       )
       when is_atom(reason),
       do: error

  defp validate_compiled_build_seed_result(_result),
    do: {:error, :compiled_dependency_build_seed_callback_failed}

  defp bounded_baseline_drift_reason?(reason) when is_atom(reason), do: true

  defp bounded_baseline_drift_reason?(reason) when is_tuple(reason) do
    tuple_size(reason) > 0 and
      tuple_size(reason) <= @max_baseline_drift_reason_tuple_size and
      reason
      |> Tuple.to_list()
      |> Enum.all?(&is_atom/1)
  end

  defp bounded_baseline_drift_reason?(_reason), do: false

  defp format_prepare_error({:invalid_mix_shell_module, _} = error), do: {:error, error}

  defp format_prepare_error({:validation_infrastructure_error, _} = error),
    do: {:error, error}

  defp format_prepare_error({:owner_snapshot_error, :validation_tree_mutated}),
    do: {:error, :validation_tree_mutated}

  defp format_prepare_error(reason) when is_binary(reason), do: {:error, reason}
  defp format_prepare_error(reason), do: {:error, inspect(reason)}

  defp validate_validation_mix_lock(resource, revision, cwd)
       when is_map(resource) and revision in [:candidate, :base] and is_binary(cwd) do
    with {:ok, expected_digest} <- validation_mix_lock_digest(resource),
         {:ok, lock_contents} <- read_bounded_regular_mix_lock(cwd),
         actual_digest <- sha256(lock_contents),
         true <- actual_digest == expected_digest do
      :ok
    else
      {:error, _reason} ->
        {:error, {:validation_infrastructure_error, :dependency_baseline_mix_lock_invalid}}

      false ->
        {:error, {:validation_infrastructure_error, :dependency_baseline_mix_lock_mismatch}}
    end
  end

  defp validate_validation_mix_lock(_, _, _),
    do: {:error, {:validation_infrastructure_error, :dependency_baseline_mix_lock_invalid}}

  defp validation_mix_lock_digest(resource) when is_map(resource) do
    with {:ok, receipt} <- unique_validation_receipt(resource),
         {:ok, digest} <- unique_receipt_digest(receipt),
         true <- exact_lower_hex_digest?(digest) do
      {:ok, digest}
    else
      _ -> {:error, :invalid_dependency_receipt}
    end
  end

  defp validation_mix_lock_digest(_), do: {:error, :invalid_dependency_receipt}

  defp exact_lower_hex_digest?(digest) when is_binary(digest) and byte_size(digest) == 64 do
    digest
    |> :binary.bin_to_list()
    |> Enum.all?(fn byte ->
      (byte >= ?0 and byte <= ?9) or (byte >= ?a and byte <= ?f)
    end)
  end

  defp exact_lower_hex_digest?(_), do: false

  defp unique_validation_receipt(resource) do
    values =
      [:baseline_receipt, :dependency_receipt]
      |> Enum.flat_map(fn key ->
        atom_value = Map.fetch(resource, key)
        string_value = Map.fetch(resource, Atom.to_string(key))

        case {atom_value, string_value} do
          {{:ok, _}, {:ok, _}} -> [{:ambiguous, nil}]
          {{:ok, value}, :error} -> [{:value, value}]
          {:error, {:ok, value}} -> [{:value, value}]
          _ -> []
        end
      end)

    case values do
      [{:value, receipt}] when is_map(receipt) -> {:ok, receipt}
      _ -> {:error, :ambiguous_or_missing_dependency_receipt}
    end
  end

  defp unique_receipt_digest(receipt) when is_map(receipt) do
    case {Map.fetch(receipt, "mix_lock_digest"), Map.fetch(receipt, :mix_lock_digest)} do
      {{:ok, _}, {:ok, _}} -> {:error, :ambiguous_mix_lock_digest}
      {{:ok, digest}, :error} when is_binary(digest) -> {:ok, digest}
      {:error, {:ok, digest}} when is_binary(digest) -> {:ok, digest}
      _ -> {:error, :missing_mix_lock_digest}
    end
  end

  defp unique_receipt_digest(_), do: {:error, :invalid_dependency_receipt}

  defp read_bounded_regular_mix_lock(cwd) when is_binary(cwd) do
    lock_path = Path.join(cwd, "mix.lock")

    case Arbor.Shell.read_verified_regular_file(lock_path, @mix_lock_max_bytes) do
      {:ok, contents} -> {:ok, contents}
      {:error, _reason} -> {:error, :invalid_mix_lock}
    end
  end

  defp read_bounded_regular_mix_lock(_), do: {:error, :invalid_mix_lock}

  # Enforcing cleanup: never ignore File.rm_rf outcomes.
  defp cleanup_ephemeral_root(nil), do: :ok

  defp cleanup_ephemeral_root(root) when is_binary(root) do
    case File.rm_rf(root) do
      {:ok, _paths} ->
        if File.exists?(root) do
          {:error, {:ephemeral_root_still_present, root}}
        else
          :ok
        end

      {:error, reason, _paths} ->
        {:error, {:ephemeral_rm_rf_failed, reason}}
    end
  rescue
    error ->
      {:error, {:ephemeral_cleanup_raised, Exception.message(error)}}
  end

  defp settle_ephemeral_cleanup(result, nil), do: normalize_mix_result(result)

  defp settle_ephemeral_cleanup(result, ephemeral_root) when is_binary(ephemeral_root) do
    case cleanup_ephemeral_root(ephemeral_root) do
      :ok ->
        normalize_mix_result(result)

      {:error, cleanup_reason} ->
        diagnostic = bound_cleanup_diagnostic(result)

        {:error,
         {:ephemeral_cleanup_failed,
          %{
            cleanup_reason: cleanup_reason,
            ephemeral_root: ephemeral_root,
            operation_outcome: diagnostic
          }}}
    end
  end

  defp normalize_mix_result({:ok, _} = ok), do: ok
  defp normalize_mix_result({:error, reason}), do: format_prepare_error(reason)
  defp normalize_mix_result(other), do: format_prepare_error(other)

  defp bind_cwd_to_revision(nil, _revision, _cwd), do: {:error, :validation_resource_required}

  defp bind_cwd_to_revision(resource, revision, cwd) when is_map(resource) do
    with {:ok, paths} <- revision_private_paths(resource, revision),
         {:ok, expected} <- SafePath.resolve_real(paths.worktree_path),
         true <- expected == cwd do
      :ok
    else
      false -> {:error, :cwd_not_bound_to_validation_revision}
      {:error, reason} -> {:error, reason}
      _ -> {:error, :cwd_not_bound_to_validation_revision}
    end
  end

  @doc """
  Capture a Git binding for the exact committable tree at `worktree_path`.

  Builds the tree in a private temporary `GIT_DIR` / index with no
  local/global/system config, no hooks, no fsmonitor, and **no clean filters**.
  Regular file bytes are copied in bounded chunks from a validated source
  descriptor into an invocation-private staging file, then hashed with
  `git hash-object --no-filters` against that private copy — never
  `File.read/1` of untrusted content and never `git add` against the
  candidate worktree (which would run project-controlled filters/helpers).

  Includes tracked content plus non-ignored untracked content — the same set
  Git would stage with `add -A` excluding only content Git itself would not
  commit. Returns `%{head: oid, tree_oid: oid}`.

  Cumulative entry / byte / depth bounds from `snapshot_bounds/0` (or
  overriding opts) are enforced before unbounded allocation or hashing.

  Every git invocation uses `Arbor.Shell.execute_direct/3` (bounded childless
  structured argv) under the absolute operation deadline.
  """
  @spec committable_tree_binding(String.t()) :: {:ok, map()} | {:error, term()}
  def committable_tree_binding(worktree_path) when is_binary(worktree_path) do
    committable_tree_binding(worktree_path, [])
  end

  @spec committable_tree_binding(String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def committable_tree_binding(worktree_path, opts)
      when is_binary(worktree_path) and is_list(opts) do
    timeout = Keyword.get(opts, :timeout, mix_timeout())
    deadline_ms = Keyword.get(opts, :deadline_ms) || absolute_deadline(timeout)

    capture_opts =
      opts
      |> Keyword.put(:include_paths, false)
      |> Keyword.put(:deadline_ms, deadline_ms)

    case committable_tree_binding_attempt(worktree_path, capture_opts, 1) do
      {:ok, %{head: head, tree_oid: tree_oid}} ->
        {:ok, %{head: head, tree_oid: tree_oid}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  def committable_tree_binding(_, _), do: {:error, :invalid_worktree}

  defp committable_tree_binding_attempt(worktree_path, opts, attempt) do
    result =
      case Process.get({__MODULE__, :committable_tree_capture_hook}) do
        fun when is_function(fun, 2) ->
          case fun.(attempt, Keyword.fetch!(opts, :deadline_ms)) do
            :continue -> do_committable_tree_capture(worktree_path, opts)
            result -> result
          end

        _ ->
          do_committable_tree_capture(worktree_path, opts)
      end

    case result do
      {:error, reason}
      when attempt == 1 and reason in [:worktree_file_changed, :worktree_symlink_changed] ->
        committable_tree_binding_attempt(worktree_path, opts, 2)

      result ->
        result
    end
  end

  @doc false
  @spec committable_source_inventory(String.t()) :: {:ok, map()} | {:error, term()}
  def committable_source_inventory(worktree_path) when is_binary(worktree_path) do
    committable_source_inventory(worktree_path, [])
  end

  @doc false
  @spec committable_source_inventory(String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def committable_source_inventory(worktree_path, opts)
      when is_binary(worktree_path) and is_list(opts) do
    do_committable_tree_capture(worktree_path, Keyword.put(opts, :include_paths, true))
  end

  def committable_source_inventory(_, _), do: {:error, :invalid_worktree}

  # Bounds for app mix.exs bytes returned with a committable freeze — aligned
  # with CrossApp.Parser so topology parse never sees truncated sources.
  @app_mix_exs_max_files 256
  @app_mix_exs_max_file_bytes 64_000
  @app_mix_exs_max_total_bytes 2_000_000

  @doc false
  @spec committable_app_mix_inventory(String.t()) :: {:ok, map()} | {:error, term()}
  def committable_app_mix_inventory(worktree_path) when is_binary(worktree_path) do
    committable_app_mix_inventory(worktree_path, [])
  end

  # Capture the committable tree OID plus exact apps/*/mix.exs bytes from the
  # private staged snapshot that produced that OID. Selection must parse these
  # returned bytes — never re-read the mutable worktree after capture returns.
  @doc false
  @spec committable_app_mix_inventory(String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def committable_app_mix_inventory(worktree_path, opts)
      when is_binary(worktree_path) and is_list(opts) do
    do_committable_tree_capture(worktree_path, Keyword.put(opts, :include_app_mix_exs, true))
  end

  def committable_app_mix_inventory(_, _), do: {:error, :invalid_worktree}

  defp do_committable_tree_capture(worktree_path, opts)
       when is_binary(worktree_path) and is_list(opts) do
    timeout = Keyword.get(opts, :timeout, mix_timeout())
    deadline_ms = Keyword.get(opts, :deadline_ms) || absolute_deadline(timeout)

    with {:ok, _} <- remaining_timeout(deadline_ms),
         {:ok, canonical} <- SafePath.resolve_real(worktree_path),
         true <- File.dir?(canonical) || {:error, :invalid_worktree},
         {:ok, git_dir} <- resolve_git_common_dir(canonical, deadline_ms) do
      do_committable_tree_binding(canonical, git_dir, deadline_ms, opts)
    else
      false -> {:error, :invalid_worktree}
      {:error, reason} -> {:error, reason}
      _ -> {:error, :committable_tree_binding_failed}
    end
  end

  @doc """
  Resolve the tree OID of an existing commit object without reading the
  mutable worktree. Used to verify a completed commit matches the
  pre-validation binding.
  """
  @spec commit_tree_oid(String.t(), String.t(), keyword()) ::
          {:ok, String.t()} | {:error, term()}
  def commit_tree_oid(repo_or_worktree, commit_oid, opts \\ [])

  def commit_tree_oid(repo_or_worktree, commit_oid, opts)
      when is_binary(repo_or_worktree) and is_binary(commit_oid) and is_list(opts) do
    timeout = Keyword.get(opts, :timeout, mix_timeout())
    deadline_ms = Keyword.get(opts, :deadline_ms) || absolute_deadline(timeout)

    with {:ok, _} <- remaining_timeout(deadline_ms),
         {:ok, path} <- SafePath.resolve_real(repo_or_worktree),
         {:ok, git_dir} <- resolve_git_common_dir(path, deadline_ms),
         true <- Regex.match?(~r/\A[0-9a-f]{7,64}\z/, commit_oid),
         {:ok, tree} <-
           git_direct(
             ["--git-dir", git_dir, "rev-parse", commit_oid <> "^{tree}"],
             deadline_ms
           ) do
      tree = String.trim(tree)

      if Regex.match?(~r/\A[0-9a-f]{40}([0-9a-f]{24})?\z/, tree) do
        {:ok, tree}
      else
        {:error, :commit_tree_oid_failed}
      end
    else
      false -> {:error, :invalid_commit_oid}
      {:error, reason} -> {:error, reason}
      _ -> {:error, :commit_tree_oid_failed}
    end
  end

  def commit_tree_oid(_, _, _), do: {:error, :invalid_commit_oid}

  defp do_committable_tree_binding(worktree, git_dir, deadline_ms, opts) do
    token = Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)

    # Fail closed if the temp root cannot be proven via SafePath — never fall
    # back to an unresolved System.tmp_dir! path.
    case SafePath.resolve_real(System.tmp_dir!()) do
      {:ok, tmp} ->
        private_root = Path.join(tmp, "arbor-tree-bind-#{token}")
        private_git = Path.join(private_root, "git")
        private_index = Path.join(private_root, "index")
        private_stage = Path.join(private_root, "stage")
        budget = tree_binding_budget(opts)

        # Observer may pre-create the path (test seam). Exclusive mkdir must
        # not grant cleanup ownership on collision.
        maybe_observe_tree_binding_root(private_root)

        case File.mkdir(private_root) do
          {:error, :eexist} ->
            # Exclusive-create failure never grants cleanup ownership: do not
            # chmod, mutate, or delete the pre-existing path.
            {:error, :tree_binding_root_exists}

          {:error, reason} ->
            {:error, {:tree_binding_root_create_failed, reason}}

          :ok ->
            # Ownership is usable only after its initial identity is captured.
            # A later observation cannot prove that the path still names the
            # directory created by this invocation.
            case capture_binding_root_identity(private_root) do
              {:ok, root_identity} ->
                run_owned_tree_binding(
                  private_root,
                  root_identity,
                  private_git,
                  private_index,
                  private_stage,
                  worktree,
                  git_dir,
                  deadline_ms,
                  budget,
                  opts
                )

              {:error, reason} ->
                {:error, {:tree_binding_root_identity_unproven, bound_cleanup_diagnostic(reason)}}
            end
        end

      {:error, reason} ->
        {:error, {:tree_binding_tmp_unproven, bound_cleanup_diagnostic(reason)}}

      other ->
        {:error, {:tree_binding_tmp_unproven, bound_cleanup_diagnostic(other)}}
    end
  end

  # Private root was created by this invocation. Capture directory identity
  # (device/inode/type) immediately, finish setup + binding work, then clean
  # up only if the same directory identity is still at the path.
  #
  # Residual race: Elixir/Erlang File APIs do not expose openat(2). Between
  # the pre-rm_rf identity verification and the path-based File.rm_rf/1 a
  # concurrent renamer can still swap the directory; identity recheck reduces
  # but cannot eliminate that window without openat-style removal.
  defp run_owned_tree_binding(
         private_root,
         root_identity,
         private_git,
         private_index,
         private_stage,
         worktree,
         git_dir,
         deadline_ms,
         budget,
         opts
       ) do
    include_paths? = Keyword.get(opts, :include_paths, false) == true
    include_app_mix_exs? = Keyword.get(opts, :include_app_mix_exs, false) == true

    outcome =
      try do
        with :ok <- finalize_owned_binding_root_children(private_root, private_git, private_stage),
             {:ok, _} <- remaining_timeout(deadline_ms),
             {:ok, _} <-
               git_direct(["init", "--bare", private_git], deadline_ms),
             # Resolve the *candidate worktree* HEAD. Using --git-dir with the
             # common dir returns the main worktree's HEAD for linked worktrees.
             # Keep common-dir (git_dir) only for object lookups elsewhere.
             {:ok, head} <-
               git_direct(["-C", worktree, "rev-parse", "HEAD"], deadline_ms),
             {:ok, paths} <- list_committable_paths(git_dir, worktree, deadline_ms, budget),
             {:ok, staged_entries} <-
               capture_committable_paths(
                 private_stage,
                 worktree,
                 paths,
                 deadline_ms,
                 budget
               ),
             {:ok, hashed_entries} <-
               hash_staged_entries(private_git, staged_entries, deadline_ms),
             :ok <-
               populate_private_index(
                 private_git,
                 private_index,
                 hashed_entries,
                 deadline_ms
               ),
             {:ok, tree} <-
               git_direct(
                 ["--git-dir", private_git, "write-tree"],
                 deadline_ms,
                 [{"GIT_INDEX_FILE", private_index}]
               ),
             {:ok, app_mix_exs} <-
               maybe_extract_app_mix_exs(staged_entries, include_app_mix_exs?),
             {:ok, blob_manifest} <-
               maybe_extract_blob_manifest(hashed_entries, include_app_mix_exs?) do
          # Inventory paths are exactly those that contribute to the written
          # tree OID (post deleted-path skip), sorted for the contract envelope.
          binding = %{
            head: String.trim(head),
            tree_oid: String.trim(tree)
          }

          binding =
            if include_paths? do
              inventory_paths =
                staged_entries
                |> Enum.map(& &1.path)
                |> Enum.sort()

              Map.put(binding, :paths, inventory_paths)
            else
              binding
            end

          if include_app_mix_exs? do
            {:ok,
             binding
             |> Map.put(:app_mix_exs, app_mix_exs)
             # Internal only: path/mode/blob oid set bound to tree_oid. Not for
             # action evidence — used to derive changed_files vs base commit.
             |> Map.put(:blob_manifest, blob_manifest)}
          else
            {:ok, binding}
          end
        else
          {:error, reason} -> {:error, reason}
          _ -> {:error, :committable_tree_binding_failed}
        end
      rescue
        error ->
          {:error, {:committable_tree_binding_raised, Exception.message(error)}}
      end

    case cleanup_owned_binding_root(private_root, root_identity) do
      :ok ->
        outcome

      {:error, cleanup_reason} ->
        diagnostic = bound_cleanup_diagnostic(outcome)

        {:error,
         {:tree_binding_cleanup_failed,
          %{
            cleanup_reason: bound_cleanup_diagnostic(cleanup_reason),
            operation_outcome: diagnostic
          }}}
    end
  end

  defp tree_binding_budget(opts) when is_list(opts) do
    bounds = snapshot_bounds()

    %{
      entries: 0,
      bytes: 0,
      max_entries: Keyword.get(opts, :max_entries, bounds.max_entries),
      max_bytes: Keyword.get(opts, :max_bytes, bounds.max_bytes),
      max_depth: Keyword.get(opts, :max_depth, bounds.max_depth)
    }
  end

  # After exclusive mkdir, set mode 0700 then create private children. The
  # root is already owned; failures still route through owned cleanup.
  defp finalize_owned_binding_root_children(private_root, private_git, private_stage)
       when is_binary(private_root) and is_binary(private_git) and is_binary(private_stage) do
    with :ok <- File.chmod(private_root, 0o700),
         :ok <- File.mkdir(private_git),
         :ok <- File.chmod(private_git, 0o700),
         :ok <- File.mkdir(private_stage),
         :ok <- File.chmod(private_stage, 0o700) do
      :ok
    else
      {:error, reason} -> {:error, {:tree_binding_root_create_failed, reason}}
    end
  end

  # Stable identity for the owned root across the binding lifetime. Use
  # device/inode/type only — directory mtime/ctime change as children are
  # created and would false-fail a full-stat match before cleanup.
  defp capture_binding_root_identity(path) when is_binary(path) do
    case maybe_override_binding_root_identity(path) do
      :continue ->
        case File.lstat(path, time: :posix) do
          {:ok, %File.Stat{type: :directory} = stat} ->
            {:ok,
             {
               file_device_id(stat),
               Map.get(stat, :minor_device),
               stat.inode,
               :directory
             }}

          {:ok, %File.Stat{type: other}} ->
            {:error, {:tree_binding_root_not_directory, other}}

          {:error, reason} ->
            {:error, reason}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp cleanup_owned_binding_root(root, expected_identity)
       when is_binary(root) and is_tuple(expected_identity) do
    # Residual race (documented): no openat(2) — verify path identity then
    # path-based rm_rf; a same-window renamer between those steps is not
    # fully eliminable with stdlib File APIs.
    with {:ok, current_identity} <- capture_binding_root_identity(root),
         true <- current_identity == expected_identity do
      case File.rm_rf(root) do
        {:ok, _} ->
          if File.exists?(root),
            do: {:error, {:tree_binding_root_still_present, bound_path(root)}},
            else: :ok

        {:error, reason, _} ->
          {:error, {:tree_binding_rm_rf_failed, bound_cleanup_diagnostic(reason)}}
      end
    else
      {:error, :enoent} ->
        :ok

      false ->
        # Do not delete a replacement path that no longer matches ownership.
        {:error, :tree_binding_root_identity_changed}

      {:error, reason} ->
        {:error, {:tree_binding_cleanup_identity_unproven, bound_cleanup_diagnostic(reason)}}
    end
  rescue
    error ->
      {:error, {:tree_binding_cleanup_raised, Exception.message(error)}}
  end

  defp list_committable_paths(_git_dir, worktree, deadline_ms, budget) do
    # Use the worktree's own git directory/index via `-C` only. Forcing
    # `--git-dir` to the common dir can list the main worktree index and miss
    # linked-worktree entries (including gitlinks) that fail-closed gates need.
    with {:ok, tracked_stage} <-
           git_direct(["-C", worktree, "ls-files", "-z", "--stage"], deadline_ms),
         {:ok, tracked_paths} <- tracked_paths_from_stage(tracked_stage, budget),
         {:ok, untracked} <-
           git_direct(
             ["-C", worktree, "ls-files", "-z", "--others", "--exclude-standard"],
             deadline_ms
           ),
         {:ok, untracked_paths} <- untracked_paths_from_listing(untracked, budget) do
      paths =
        (tracked_paths ++ Enum.reject(untracked_paths, &runtime_excluded_committable_path?/1))
        |> Enum.uniq()
        |> Enum.sort()

      validate_committable_paths(paths, budget)
    end
  end

  defp runtime_excluded_committable_path?(path),
    do: Arbor.AI.grok_excluded_worktree_path?(path)

  # Parse `git ls-files --stage -z` entries. Fail closed on gitlinks (160000)
  # and any other unsupported tracked mode rather than silently omitting them.
  # Entry/depth bounds are checked before accumulating the full path list.
  defp tracked_paths_from_stage(stage_binary, budget) when is_binary(stage_binary) do
    stage_binary
    |> split_z()
    |> Enum.reduce_while({:ok, [], 0}, fn entry, {:ok, acc, count} ->
      next_count = count + 1

      cond do
        next_count > budget.max_entries ->
          {:halt, {:error, :tree_binding_bounds_exceeded}}

        true ->
          case parse_stage_entry(entry) do
            {:ok, mode, _oid, path} when mode in ["100644", "100755", "120000"] ->
              case check_path_depth(path, budget.max_depth) do
                :ok ->
                  {:cont, {:ok, [path | acc], next_count}}

                {:error, _} = error ->
                  {:halt, error}
              end

            {:ok, "160000", _oid, path} ->
              {:halt, {:error, {:unsupported_tracked_gitlink, bound_path(path)}}}

            {:ok, mode, _oid, path} ->
              {:halt, {:error, {:unsupported_tracked_entry, mode, bound_path(path)}}}

            {:error, reason} ->
              {:halt, {:error, reason}}
          end
      end
    end)
    |> case do
      {:ok, paths, _count} -> {:ok, Enum.reverse(paths)}
      {:error, reason} -> {:error, reason}
    end
  end

  defp tracked_paths_from_stage(_, _), do: {:error, :invalid_stage_listing}

  defp untracked_paths_from_listing(untracked, budget) when is_binary(untracked) do
    untracked
    |> split_z()
    |> Enum.reduce_while({:ok, [], 0}, fn path, {:ok, acc, count} ->
      next_count = count + 1

      cond do
        path == "" ->
          {:cont, {:ok, acc, count}}

        next_count > budget.max_entries ->
          {:halt, {:error, :tree_binding_bounds_exceeded}}

        true ->
          case check_path_depth(path, budget.max_depth) do
            :ok ->
              {:cont, {:ok, [path | acc], next_count}}

            {:error, _} = error ->
              {:halt, error}
          end
      end
    end)
    |> case do
      {:ok, paths, _count} -> {:ok, Enum.reverse(paths)}
      {:error, reason} -> {:error, reason}
    end
  end

  defp untracked_paths_from_listing(_, _), do: {:error, :invalid_untracked_listing}

  # Stage line: "<mode> <object> <stage>\t<path>" (NUL already stripped).
  # Split at the FIRST tab only — valid Git paths may contain tabs. Preserve
  # exact path bytes; never String.trim path or meta. Fail closed without
  # raising on malformed or non-UTF-8 records.
  defp parse_stage_entry(entry) when is_binary(entry) do
    try do
      case :binary.split(entry, <<?\t>>, []) do
        [meta, path] when path != <<>> and meta != <<>> ->
          case :binary.split(meta, <<" ">>, [:global]) do
            [mode, oid, _stage]
            when mode != <<>> and oid != <<>> and byte_size(mode) <= 8 and byte_size(oid) <= 64 ->
              {:ok, mode, oid, path}

            _ ->
              {:error, :invalid_stage_entry}
          end

        _ ->
          {:error, :invalid_stage_entry}
      end
    rescue
      _ -> {:error, :invalid_stage_entry}
    end
  end

  defp parse_stage_entry(_), do: {:error, :invalid_stage_entry}

  # Test-only: exercise first-tab stage parsing with exact binary path bytes.
  @doc false
  def __test_parse_stage_entry__(entry), do: parse_stage_entry(entry)

  defp validate_committable_paths(paths, budget) when is_list(paths) do
    if length(paths) > budget.max_entries do
      {:error, :tree_binding_bounds_exceeded}
    else
      Enum.reduce_while(paths, {:ok, paths}, fn path, {:ok, _} = acc ->
        cond do
          not safe_index_path?(path) ->
            {:halt, {:error, {:unsafe_index_path, bound_path(path)}}}

          match?({:error, _}, check_path_depth(path, budget.max_depth)) ->
            {:halt, {:error, :tree_binding_bounds_exceeded}}

          true ->
            {:cont, acc}
        end
      end)
    end
  end

  defp check_path_depth(path, max_depth)
       when is_binary(path) and is_integer(max_depth) and max_depth >= 0 do
    depth = path_segment_depth(path)

    if depth > max_depth do
      {:error, :tree_binding_bounds_exceeded}
    else
      :ok
    end
  end

  defp check_path_depth(_, _), do: {:error, :tree_binding_bounds_exceeded}

  defp path_segment_depth(path) when is_binary(path) do
    path
    |> :binary.split(<<"/">>, [:global])
    |> Enum.reject(&(&1 == <<>>))
    |> length()
  end

  defp capture_committable_paths(
         private_stage,
         worktree,
         paths,
         deadline_ms,
         budget
       ) do
    Enum.reduce_while(paths, {:ok, budget, []}, fn rel, {:ok, acc, entries} ->
      case remaining_timeout(deadline_ms) do
        {:error, reason} ->
          {:halt, {:error, reason}}

        {:ok, _} ->
          case capture_one_path(
                 private_stage,
                 worktree,
                 rel,
                 deadline_ms,
                 acc
               ) do
            {:ok, entry, next} ->
              {:cont, {:ok, next, [entry | entries]}}

            # Deleted tracked paths are omitted from the would-be commit tree.
            :skip ->
              {:cont, {:ok, acc, entries}}

            {:error, reason} ->
              {:halt, {:error, reason}}
          end
      end
    end)
    |> case do
      {:ok, _budget, entries} -> {:ok, Enum.reverse(entries)}
      {:error, reason} -> {:error, reason}
    end
  end

  # Extract apps/*/mix.exs bytes from the private staged snapshot that was
  # hashed into the tree OID — never re-open the mutable worktree path.
  defp maybe_extract_app_mix_exs(_staged_entries, false), do: {:ok, []}

  defp maybe_extract_app_mix_exs(staged_entries, true) when is_list(staged_entries) do
    staged_entries
    |> Enum.reduce_while({:ok, [], 0}, fn entry, {:ok, acc, total_bytes} ->
      case app_mix_exs_entry(entry) do
        :skip ->
          {:cont, {:ok, acc, total_bytes}}

        {:ok, dir, source} when is_binary(source) ->
          # Prefer bytes retained at capture time from the private stage copy.
          size = byte_size(source)

          cond do
            length(acc) + 1 > @app_mix_exs_max_files ->
              {:halt, {:error, :too_many_app_mix_exs_files}}

            size > @app_mix_exs_max_file_bytes ->
              {:halt, {:error, :app_mix_exs_too_large}}

            total_bytes + size > @app_mix_exs_max_total_bytes ->
              {:halt, {:error, :app_mix_exs_total_too_large}}

            true ->
              {:cont, {:ok, [{dir, source} | acc], total_bytes + size}}
          end

        {:ok, dir, stage_path} when is_binary(stage_path) ->
          case read_staged_app_mix_exs(stage_path, total_bytes) do
            {:ok, source, next_total} ->
              if length(acc) + 1 > @app_mix_exs_max_files do
                {:halt, {:error, :too_many_app_mix_exs_files}}
              else
                {:cont, {:ok, [{dir, source} | acc], next_total}}
              end

            {:error, _} = error ->
              {:halt, error}
          end

        {:error, _} = error ->
          {:halt, error}
      end
    end)
    |> case do
      {:ok, entries, _total} ->
        {:ok, entries |> Enum.reverse() |> Enum.sort_by(fn {dir, _source} -> dir end)}

      {:error, _} = error ->
        error
    end
  end

  defp maybe_extract_app_mix_exs(_, _), do: {:error, :invalid_staged_entries}

  # Compact path/mode/blob-oid manifest for the exact staged snapshot hashed into
  # tree_oid. Used by CrossApp to derive changed_files against the base commit
  # without re-reading the mutable worktree after capture.
  defp maybe_extract_blob_manifest(_hashed_entries, false), do: {:ok, []}

  defp maybe_extract_blob_manifest(hashed_entries, true) when is_list(hashed_entries) do
    bounds = snapshot_bounds()

    hashed_entries
    |> Enum.reduce_while({:ok, [], 0}, fn entry, {:ok, acc, count} ->
      next = count + 1

      cond do
        next > bounds.max_entries ->
          {:halt, {:error, :tree_binding_bounds_exceeded}}

        true ->
          case compact_blob_manifest_entry(entry) do
            {:ok, compact} ->
              {:cont, {:ok, [compact | acc], next}}

            {:error, _} = error ->
              {:halt, error}
          end
      end
    end)
    |> case do
      {:ok, entries, _count} ->
        {:ok, Enum.sort_by(entries, & &1.path)}

      {:error, _} = error ->
        error
    end
  end

  defp maybe_extract_blob_manifest(_, _), do: {:error, :invalid_hashed_entries}

  defp compact_blob_manifest_entry(%{path: path, mode: mode, oid: oid})
       when is_binary(path) and is_binary(mode) and is_binary(oid) do
    cond do
      path == "" or String.contains?(path, <<0>>) ->
        {:error, {:invalid_blob_manifest_path, bound_path(path)}}

      mode not in ["100644", "100755", "120000"] ->
        {:error, {:unsupported_blob_manifest_mode, mode, bound_path(path)}}

      not valid_object_id?(oid) ->
        {:error, {:invalid_blob_manifest_oid, bound_path(path)}}

      true ->
        {:ok, %{path: path, mode: mode, oid: oid}}
    end
  end

  defp compact_blob_manifest_entry(_), do: {:error, :invalid_blob_manifest_entry}

  defp app_mix_exs_entry(%{path: path, mode: mode} = entry)
       when is_binary(path) and is_binary(mode) do
    case Path.split(path) do
      ["apps", dir, "mix.exs"] when dir != "" ->
        cond do
          not app_mix_exs_identifier?(dir) ->
            {:error, {:invalid_app_mix_exs_dir, bound_path(path)}}

          mode == "120000" ->
            {:error, {:app_mix_exs_symlink, bound_path(path)}}

          mode in ["100644", "100755"] ->
            cond do
              is_binary(Map.get(entry, :source)) ->
                {:ok, dir, Map.fetch!(entry, :source)}

              is_binary(Map.get(entry, :stage_path)) ->
                {:ok, dir, Map.fetch!(entry, :stage_path)}

              true ->
                {:error, {:missing_app_mix_exs_stage, bound_path(path)}}
            end

          true ->
            {:error, {:unsupported_app_mix_exs_mode, mode, bound_path(path)}}
        end

      _ ->
        :skip
    end
  end

  defp app_mix_exs_entry(_), do: {:error, :invalid_staged_entry}

  # Retain apps/*/mix.exs bytes from the private staged copy at capture time so
  # extraction never re-opens the mutable worktree (ABA). Stage path remains the
  # hash-object input; source is the exact staged snapshot when within bounds.
  defp maybe_attach_app_mix_source(%{path: path, stage_path: stage_path} = entry, size)
       when is_binary(path) and is_binary(stage_path) and is_integer(size) do
    case Path.split(path) do
      ["apps", dir, "mix.exs"]
      when dir != "" and size >= 0 and size <= @app_mix_exs_max_file_bytes ->
        case File.read(stage_path) do
          {:ok, source}
          when byte_size(source) == size or byte_size(source) <= @app_mix_exs_max_file_bytes ->
            {:ok, Map.put(entry, :source, source)}

          {:ok, _oversized} ->
            {:error, :app_mix_exs_too_large}

          {:error, reason} ->
            {:error, {:app_mix_exs_stage_read_failed, reason}}
        end

      ["apps", _dir, "mix.exs"] when size > @app_mix_exs_max_file_bytes ->
        {:error, :app_mix_exs_too_large}

      _ ->
        {:ok, entry}
    end
  end

  defp maybe_attach_app_mix_source(entry, _size), do: {:ok, entry}

  defp app_mix_exs_identifier?(name)
       when is_binary(name) and name != "" and byte_size(name) <= 64 do
    String.match?(name, ~r/^[a-z][a-z0-9_]*$/)
  end

  defp app_mix_exs_identifier?(_), do: false

  defp read_staged_app_mix_exs(stage_path, total_bytes)
       when is_binary(stage_path) and is_integer(total_bytes) and total_bytes >= 0 do
    case File.lstat(stage_path) do
      {:ok, %File.Stat{type: :regular, size: size}} when is_integer(size) and size >= 0 ->
        cond do
          size > @app_mix_exs_max_file_bytes ->
            {:error, :app_mix_exs_too_large}

          total_bytes + size > @app_mix_exs_max_total_bytes ->
            {:error, :app_mix_exs_total_too_large}

          true ->
            case File.read(stage_path) do
              {:ok, source} when byte_size(source) == size ->
                {:ok, source, total_bytes + size}

              {:ok, source} when byte_size(source) > @app_mix_exs_max_file_bytes ->
                {:error, :app_mix_exs_too_large}

              {:ok, source} ->
                next = total_bytes + byte_size(source)

                if next > @app_mix_exs_max_total_bytes do
                  {:error, :app_mix_exs_total_too_large}
                else
                  {:ok, source, next}
                end

              {:error, reason} ->
                {:error, {:app_mix_exs_stage_read_failed, reason}}
            end
        end

      {:ok, %File.Stat{type: other}} ->
        {:error, {:app_mix_exs_stage_not_regular, other}}

      {:error, reason} ->
        {:error, {:app_mix_exs_stage_stat_failed, reason}}
    end
  end

  defp read_staged_app_mix_exs(_, _), do: {:error, :invalid_app_mix_exs_stage}

  defp capture_one_path(private_stage, worktree, rel, deadline_ms, budget) do
    unless safe_index_path?(rel) do
      {:error, {:unsafe_index_path, bound_path(rel)}}
    else
      # Join segments without Path.expand so leading/trailing spaces and
      # component-internal ".." (foo..bar) are preserved as literal path bytes.
      abs = worktree_join(worktree, rel)

      case File.lstat(abs, time: :posix) do
        {:error, :enoent} ->
          :skip

        {:ok, %File.Stat{type: :symlink} = before_stat} ->
          with :ok <- check_path_depth(rel, budget.max_depth),
               true <-
                 budget.entries + 1 <= budget.max_entries ||
                   {:error, :tree_binding_bounds_exceeded},
               {:ok, target} <- read_symlink_stable(abs, before_stat),
               true <-
                 budget.bytes + byte_size(target) <= budget.max_bytes ||
                   {:error, :tree_binding_bounds_exceeded},
               {:ok, stage_path} <-
                 write_private_stage_bytes(private_stage, target, deadline_ms) do
            {:ok, %{mode: "120000", path: rel, stage_path: stage_path},
             %{
               budget
               | entries: budget.entries + 1,
                 bytes: budget.bytes + byte_size(target)
             }}
          else
            false -> {:error, :tree_binding_bounds_exceeded}
            {:error, reason} -> {:error, reason}
            _ -> {:error, :stage_symlink_failed}
          end

        {:ok, %File.Stat{type: :regular, mode: mode} = before_stat} ->
          with :ok <- check_path_depth(rel, budget.max_depth),
               true <-
                 budget.entries + 1 <= budget.max_entries ||
                   {:error, :tree_binding_bounds_exceeded},
               {:ok, stage_path, size} <-
                 capture_regular_file_to_private_stage(
                   private_stage,
                   abs,
                   before_stat,
                   budget,
                   deadline_ms
                 ),
               mode_oct <- if(executable_mode?(mode), do: "100755", else: "100644"),
               {:ok, entry} <-
                 maybe_attach_app_mix_source(
                   %{mode: mode_oct, path: rel, stage_path: stage_path},
                   size
                 ) do
            {:ok, entry, %{budget | entries: budget.entries + 1, bytes: budget.bytes + size}}
          else
            false -> {:error, :tree_binding_bounds_exceeded}
            {:error, reason} -> {:error, reason}
            _ -> {:error, :stage_file_failed}
          end

        {:ok, %File.Stat{type: :directory}} ->
          # Tracked gitlinks look like directories; listing already rejects
          # mode 160000. Any remaining directory at a listed path is unsupported.
          {:error, {:unsupported_worktree_directory, bound_path(rel)}}

        {:ok, %File.Stat{type: other}} ->
          {:error, {:unsupported_worktree_entry, other}}

        {:error, reason} ->
          {:error, {:worktree_lstat_failed, reason}}
      end
    end
  end

  defp worktree_join(worktree, rel)
       when is_binary(worktree) and is_binary(rel) and worktree != "" and rel != "" do
    worktree <> "/" <> rel
  end

  # Copy untrusted regular-file bytes through a validated descriptor into an
  # invocation-private staging file. Never File.read/1 the worktree path
  # wholesale into BEAM memory. The complete bounded staging set is hashed in
  # one Git process after capture, avoiding one hash + one index rewrite per
  # repository path.
  @tree_binding_copy_chunk 65_536

  defp capture_regular_file_to_private_stage(
         private_stage,
         abs,
         before_stat,
         budget,
         deadline_ms
       ) do
    size = max(before_stat.size || 0, 0)

    cond do
      budget.bytes + size > budget.max_bytes ->
        {:error, :tree_binding_bounds_exceeded}

      true ->
        stage_token = Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)
        stage_path = Path.join(private_stage, "blob-#{stage_token}")

        with :ok <-
               copy_regular_file_to_private_stage(
                 abs,
                 before_stat,
                 stage_path,
                 size,
                 deadline_ms
               ) do
          {:ok, stage_path, size}
        end
    end
  end

  defp write_private_stage_bytes(private_stage, bytes, deadline_ms)
       when is_binary(private_stage) and is_binary(bytes) do
    stage_token = Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)
    stage_path = Path.join(private_stage, "blob-#{stage_token}")

    with {:ok, _} <- remaining_timeout(deadline_ms),
         {:ok, io} <-
           :file.open(String.to_charlist(stage_path), [:write, :raw, :binary, :exclusive]) do
      result =
        try do
          case :file.write(io, bytes) do
            :ok -> {:ok, stage_path}
            other -> {:error, {:stage_write_failed, other}}
          end
        after
          _ = :file.close(io)
        end

      result
    else
      {:error, reason} -> {:error, reason}
      other -> {:error, {:stage_write_failed, other}}
    end
  end

  defp copy_regular_file_to_private_stage(
         abs,
         before_stat,
         stage_path,
         expected_size,
         deadline_ms
       ) do
    with {:ok, _} <- remaining_timeout(deadline_ms),
         {:ok, src} <- :file.open(String.to_charlist(abs), [:read, :raw, :binary]) do
      try do
        copy_opened_regular_to_stage(
          src,
          abs,
          before_stat,
          stage_path,
          expected_size,
          deadline_ms
        )
      after
        _ = :file.close(src)
      end
    else
      {:error, reason} -> {:error, reason}
      other -> {:error, {:worktree_file_open_failed, other}}
    end
  end

  defp copy_opened_regular_to_stage(src, abs, before_stat, stage_path, expected_size, deadline_ms) do
    with {:ok, %File.Stat{type: :regular} = opened_stat} <- descriptor_file_stat(src),
         true <- stable_file_identity(before_stat) == stable_file_identity(opened_stat),
         true <- opened_stat.size == expected_size,
         {:ok, dst} <-
           :file.open(String.to_charlist(stage_path), [:write, :raw, :binary, :exclusive]) do
      try do
        with {:ok, ^expected_size} <-
               copy_descriptor_chunks(src, dst, expected_size, 0, deadline_ms),
             {:ok, %File.Stat{type: :regular} = after_desc} <- descriptor_file_stat(src),
             true <- stable_file_identity(before_stat) == stable_file_identity(after_desc),
             true <- after_desc.size == expected_size,
             {:ok, %File.Stat{type: :regular} = after_path} <- File.lstat(abs, time: :posix),
             true <- stable_file_identity(before_stat) == stable_file_identity(after_path),
             true <- after_path.size == expected_size do
          :ok
        else
          false -> {:error, :worktree_file_changed}
          {:error, reason} -> {:error, reason}
          other -> {:error, {:worktree_file_copy_failed, other}}
        end
      after
        _ = :file.close(dst)
      end
    else
      false ->
        {:error, :worktree_file_changed}

      {:error, reason} ->
        {:error, reason}

      other ->
        {:error, {:worktree_file_copy_failed, other}}
    end
  end

  defp copy_descriptor_chunks(_src, _dst, expected_size, copied, _deadline)
       when copied == expected_size do
    {:ok, copied}
  end

  defp copy_descriptor_chunks(src, dst, expected_size, copied, deadline_ms) do
    with {:ok, _} <- remaining_timeout(deadline_ms) do
      to_read = min(@tree_binding_copy_chunk, expected_size - copied)

      case :file.read(src, to_read) do
        {:ok, data} when is_binary(data) and byte_size(data) > 0 ->
          case :file.write(dst, data) do
            :ok ->
              copy_descriptor_chunks(
                src,
                dst,
                expected_size,
                copied + byte_size(data),
                deadline_ms
              )

            other ->
              {:error, {:stage_write_failed, other}}
          end

        :eof when copied == expected_size ->
          {:ok, copied}

        :eof ->
          {:error, :worktree_file_changed}

        other ->
          {:error, {:stage_read_failed, other}}
      end
    end
  end

  defp descriptor_file_stat(io_device) do
    case :file.read_file_info(io_device, time: :posix) do
      {:ok, info} ->
        {:ok, File.Stat.from_record(info)}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # Symlink capture is race-stable: path lstat (caller) → read target → optional
  # process-local test hook → re-read target → path lstat. Require identical
  # stable identity *and* identical target observations so an equal-size
  # replacement cannot pass on device/inode/size alone.
  #
  # Residual stdlib limitation: Elixir/Erlang File APIs do not expose
  # openat(2)/O_PATH/O_NOFOLLOW directory-FD traversal, and `time: :posix`
  # mtime/ctime are second-resolution. A same-second metadata-preserving swap
  # that also reuses device/inode is not fully eliminable without OS-level
  # openat-style capture.
  defp read_symlink_stable(path, %File.Stat{type: :symlink} = before_stat) do
    with {:ok, target_before} <- File.read_link(path),
         true <- symlink_target_size_matches?(before_stat, target_before),
         :ok <- maybe_tree_binding_symlink_capture_hook(path),
         {:ok, target_after} <- File.read_link(path),
         true <- target_before == target_after,
         {:ok, %File.Stat{type: :symlink} = after_stat} <- File.lstat(path, time: :posix),
         true <- stable_file_identity(before_stat) == stable_file_identity(after_stat) do
      {:ok, target_after}
    else
      {:error, reason} when reason in [:enoent, :einval, :eacces, :eperm] ->
        {:error, :worktree_symlink_changed}

      _ ->
        {:error, :worktree_symlink_changed}
    end
  end

  defp symlink_target_size_matches?(%File.Stat{size: size}, target)
       when is_integer(size) and is_binary(target) do
    size == byte_size(target)
  end

  defp symlink_target_size_matches?(_, _), do: false

  # Test-only deterministic seam for symlink swap during capture. Process
  # dictionary only — no Application environment fallback (cross-process leak).
  defp maybe_tree_binding_symlink_capture_hook(path) when is_binary(path) do
    case Process.get({__MODULE__, :tree_binding_symlink_capture_hook}) do
      fun when is_function(fun, 1) ->
        _ = fun.(path)
        :ok

      _ ->
        :ok
    end
  end

  defp maybe_observe_tree_binding_root(root) when is_binary(root) do
    case Process.get({__MODULE__, :tree_binding_root_observer}) do
      fun when is_function(fun, 1) ->
        _ = fun.(root)
        :ok

      _ ->
        :ok
    end
  end

  defp maybe_override_binding_root_identity(root) when is_binary(root) do
    case Process.get({__MODULE__, :tree_binding_root_identity_hook}) do
      fun when is_function(fun, 1) -> fun.(root)
      _ -> :continue
    end
  end

  @doc false
  def __test_set_symlink_capture_hook__(fun) when is_function(fun, 1) do
    Process.put({__MODULE__, :tree_binding_symlink_capture_hook}, fun)
    :ok
  end

  def __test_set_symlink_capture_hook__(nil) do
    Process.delete({__MODULE__, :tree_binding_symlink_capture_hook})
    :ok
  end

  @doc false
  def __test_set_committable_tree_capture_hook__(fun) when is_function(fun, 2) do
    Process.put({__MODULE__, :committable_tree_capture_hook}, fun)
    :ok
  end

  def __test_set_committable_tree_capture_hook__(nil) do
    Process.delete({__MODULE__, :committable_tree_capture_hook})
    :ok
  end

  @doc false
  def __test_set_binding_root_observer__(fun) when is_function(fun, 1) do
    Process.put({__MODULE__, :tree_binding_root_observer}, fun)
    :ok
  end

  def __test_set_binding_root_observer__(nil) do
    Process.delete({__MODULE__, :tree_binding_root_observer})
    :ok
  end

  @doc false
  def __test_set_binding_root_identity_hook__(fun) when is_function(fun, 1) do
    Process.put({__MODULE__, :tree_binding_root_identity_hook}, fun)
    :ok
  end

  def __test_set_binding_root_identity_hook__(nil) do
    Process.delete({__MODULE__, :tree_binding_root_identity_hook})
    :ok
  end

  @doc false
  def __test_set_tree_binding_git_observer__(fun) when is_function(fun, 1) do
    Process.put({__MODULE__, :tree_binding_git_observer}, fun)
    :ok
  end

  def __test_set_tree_binding_git_observer__(nil) do
    Process.delete({__MODULE__, :tree_binding_git_observer})
    :ok
  end

  # Test-only: exercise the same fail-closed path gate used before update-index.
  @doc false
  def __test_reject_index_path__(path) when is_binary(path) do
    if safe_index_path?(path), do: :ok, else: {:error, {:unsafe_index_path, bound_path(path)}}
  end

  # Identity used for TOCTOU checks between path lstat and descriptor fstat.
  # Path and descriptor stats MUST both use `time: :posix` so mtime/ctime are
  # comparable integers. Includes mode/mtime/ctime in addition to
  # device/inode/size/type.
  #
  # Residual limitation: no openat(2) in stdlib; posix times are second-
  # resolution on this stack, so same-second metadata-preserving replacement
  # is not a full hostile-runtime guarantee.
  defp stable_file_identity(%File.Stat{} = stat) do
    {
      file_device_id(stat),
      Map.get(stat, :minor_device),
      stat.inode,
      stat.size,
      stat.type,
      stat.mode,
      stat.mtime,
      stat.ctime
    }
  end

  defp file_device_id(%File.Stat{} = stat) do
    Map.get(stat, :major_device) || Map.get(stat, :device)
  end

  defp executable_mode?(mode) when is_integer(mode), do: Bitwise.band(mode, 0o111) != 0
  defp executable_mode?(_), do: false

  defp hash_staged_entries(_private_git, [], _deadline_ms), do: {:ok, []}

  defp hash_staged_entries(private_git, entries, deadline_ms) when is_list(entries) do
    stdin =
      entries
      |> Enum.map(fn %{stage_path: stage_path} -> [stage_path, "\n"] end)
      |> IO.iodata_to_binary()

    with {:ok, output} <-
           git_direct(
             [
               "--git-dir",
               private_git,
               "hash-object",
               "-w",
               "--no-filters",
               "--stdin-paths"
             ],
             deadline_ms,
             [],
             stdin: stdin
           ),
         {:ok, oids} <- parse_bulk_object_ids(output, length(entries)) do
      {:ok,
       Enum.zip_with(entries, oids, fn entry, oid ->
         Map.put(entry, :oid, oid)
       end)}
    end
  end

  defp parse_bulk_object_ids(output, expected_count)
       when is_binary(output) and is_integer(expected_count) and expected_count >= 0 do
    oids = String.split(output, "\n", trim: true)

    if length(oids) == expected_count and Enum.all?(oids, &valid_object_id?/1) do
      {:ok, oids}
    else
      {:error, :hash_object_output_invalid}
    end
  end

  defp valid_object_id?(oid) when is_binary(oid) do
    Regex.match?(~r/\A[0-9a-f]{40}([0-9a-f]{24})?\z/, oid)
  end

  defp valid_object_id?(_), do: false

  defp populate_private_index(private_git, private_index, [], deadline_ms) do
    case git_direct(
           ["--git-dir", private_git, "read-tree", "--empty"],
           deadline_ms,
           [{"GIT_INDEX_FILE", private_index}]
         ) do
      {:ok, _} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp populate_private_index(private_git, private_index, entries, deadline_ms)
       when is_list(entries) do
    index_info =
      entries
      |> Enum.map(fn %{mode: mode, oid: oid, path: path} ->
        [mode, " ", oid, "\t", path, <<0>>]
      end)
      |> IO.iodata_to_binary()

    case git_direct(
           ["--git-dir", private_git, "update-index", "--add", "-z", "--index-info"],
           deadline_ms,
           [{"GIT_INDEX_FILE", private_index}],
           stdin: index_info
         ) do
      {:ok, _} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  # Segment-aware path safety: absolute paths and actual "." / ".." components
  # are invalid. A substring ".." inside a component (foo..bar) is allowed.
  # Leading/trailing spaces and tabs in components are preserved and accepted.
  # Binary-safe: never raise on non-UTF-8 path bytes (fail closed instead).
  defp safe_index_path?(path) when is_binary(path) do
    try do
      path != <<>> and not binary_contains_any?(path, [<<0>>, <<"\n">>, <<"\r">>]) and
        not absolute_index_path?(path) and
        safe_index_segments?(path)
    rescue
      _ -> false
    end
  end

  defp safe_index_path?(_), do: false

  defp binary_contains_any?(binary, needles) when is_binary(binary) and is_list(needles) do
    Enum.any?(needles, fn needle ->
      case :binary.match(binary, needle) do
        :nomatch -> false
        {_pos, _len} -> true
      end
    end)
  end

  defp absolute_index_path?(path) when is_binary(path) do
    leading_slash? =
      byte_size(path) > 0 and :binary.part(path, {0, 1}) == <<"/">>

    leading_slash? or Path.type(path) == :absolute
  end

  defp safe_index_segments?(path) when is_binary(path) do
    segments = :binary.split(path, <<"/">>, [:global])

    segments != [] and
      Enum.all?(segments, fn segment ->
        segment != <<>> and segment != <<".">> and segment != <<"..">>
      end)
  end

  defp maybe_tree_binding(_cwd, false, _deadline, _opts), do: {:ok, nil}

  defp maybe_tree_binding(cwd, true, deadline_ms, opts) when is_list(opts) do
    resource = Keyword.get(opts, :validation_resource)

    if snapshot_source?(resource) do
      owner_issued_snapshot_binding(resource, opts)
    else
      include_paths? = Keyword.get(opts, :include_paths, false) == true

      capture_opts =
        [deadline_ms: deadline_ms]
        |> Keyword.put(:include_paths, include_paths?)

      if include_paths? do
        do_committable_tree_capture(cwd, capture_opts)
      else
        case do_committable_tree_capture(cwd, capture_opts) do
          {:ok, %{head: head, tree_oid: tree_oid}} ->
            {:ok, %{head: head, tree_oid: tree_oid}}

          other ->
            other
        end
      end
    end
  end

  defp snapshot_source?(resource) when is_map(resource),
    do: resource_field(resource, :source_projection) == :read_only

  defp snapshot_source?(_resource), do: false

  defp owner_issued_snapshot_binding(resource, opts) when is_map(resource) and is_list(opts) do
    include_paths? = Keyword.get(opts, :include_paths, false) == true

    case bind_committable_snapshot(resource) do
      {:ok, %{head: head, tree_oid: tree_oid} = binding} ->
        result = %{head: head, tree_oid: tree_oid}

        if include_paths? do
          paths = Map.get(binding, :paths)

          if is_list(paths) do
            {:ok, Map.put(result, :paths, paths)}
          else
            {:error, :source_inventory_paths_missing}
          end
        else
          {:ok, result}
        end

      {:error, :validation_tree_mutated} ->
        {:error, {:owner_snapshot_error, :validation_tree_mutated}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp owner_issued_snapshot_binding(_resource, _opts),
    do: {:error, :validation_resource_required}

  defp assert_tree_stable(nil, nil), do: :ok

  defp assert_tree_stable(%{tree_oid: before}, %{tree_oid: after_oid})
       when before == after_oid,
       do: :ok

  defp assert_tree_stable(_before, _after), do: {:error, :validation_tree_mutated}

  # Owner-derived expected tree identity. Atom-key Keyword only; string keys
  # never admit an oid. Absent/nil preserves callers with no prior freeze.
  @expected_tree_oid_re ~r/\A[0-9a-f]{40}([0-9a-f]{24})?\z/

  defp admit_expected_tree_oid(nil), do: {:ok, nil}

  defp admit_expected_tree_oid(oid) when is_binary(oid) do
    if Regex.match?(@expected_tree_oid_re, oid) do
      {:ok, oid}
    else
      {:error, :invalid_expected_tree_oid}
    end
  end

  defp admit_expected_tree_oid(_oid), do: {:error, :invalid_expected_tree_oid}

  defp assert_expected_tree(_binding, nil, _bind_tree?), do: :ok

  defp assert_expected_tree(_binding, _expected, false),
    do: {:error, :expected_tree_requires_binding}

  defp assert_expected_tree(%{tree_oid: actual}, expected, true)
       when is_binary(expected) and actual == expected,
       do: :ok

  defp assert_expected_tree(_binding, _expected, true), do: {:error, :expected_tree_mismatch}

  # Publish the attested source-inventory into the owner-issued runner directory
  # before candidate code starts. Existing regular file must be byte-identical.
  defp publish_or_verify_source_inventory(_prepared, nil, _opts), do: {:ok, nil}

  defp publish_or_verify_source_inventory(_prepared, binding, opts)
       when is_map(binding) and is_list(opts) do
    paths = Map.get(binding, :paths)

    if not is_list(paths) do
      {:error, :source_inventory_paths_missing}
    else
      resource = Keyword.get(opts, :validation_resource)
      revision = Keyword.get(opts, :validation_revision, :candidate)

      with {:ok, revision_paths} <- revision_private_paths(resource, revision),
           {:ok, inventory} <- SourceInventory.build(binding.tree_oid, paths),
           {:ok, bytes} <- SourceInventory.encode(inventory),
           host_path = Path.join(revision_paths.runner_dir_path, @source_inventory_basename),
           :ok <- write_or_verify_source_inventory(host_path, bytes) do
        {:ok,
         %{
           paths_sha256: SourceInventory.paths_sha256(inventory),
           path_count: SourceInventory.path_count(inventory)
         }}
      else
        {:error, reason} -> {:error, reason}
        _ -> {:error, :source_inventory_publish_failed}
      end
    end
  end

  defp publish_or_verify_source_inventory(_, _, _),
    do: {:error, :source_inventory_publish_failed}

  # Publish is first-writer-wins: never rename/replace over an existing target.
  # Absent → exclusive temp (unique name) + hard-link create-if-absent (fails
  # EEXIST without clobber). Present / raced EEXIST → re-lstat regular +
  # byte-identical only.
  defp write_or_verify_source_inventory(host_path, expected_bytes)
       when is_binary(host_path) and is_binary(expected_bytes) do
    case File.lstat(host_path) do
      {:error, :enoent} ->
        # Deterministic TOCTOU seam: after ENOENT is observed, before any
        # create-if-absent install of the target name.
        :ok = maybe_source_inventory_after_enoent_hook(host_path, expected_bytes)
        atomic_create_source_inventory(host_path, expected_bytes)

      {:ok, %File.Stat{type: :regular}} ->
        verify_existing_source_inventory(host_path, expected_bytes)

      {:ok, %File.Stat{type: _other}} ->
        {:error, :source_inventory_unsafe_shape}

      {:error, reason} ->
        {:error, {:source_inventory_publish_failed, reason}}
    end
  end

  defp write_or_verify_source_inventory(_, _), do: {:error, :source_inventory_publish_failed}

  # Test-only process-local seam for the enoent→create TOCTOU window.
  # Mirrors tree-binding race hooks: Process dictionary only, never Application env.
  defp maybe_source_inventory_after_enoent_hook(host_path, expected_bytes)
       when is_binary(host_path) and is_binary(expected_bytes) do
    case Process.get({__MODULE__, :source_inventory_after_enoent_hook}) do
      fun when is_function(fun, 2) ->
        _ = fun.(host_path, expected_bytes)
        :ok

      fun when is_function(fun, 1) ->
        _ = fun.(host_path)
        :ok

      _ ->
        :ok
    end
  end

  @doc false
  def __test_set_source_inventory_after_enoent_hook__(fun)
      when is_function(fun, 1) or is_function(fun, 2) do
    Process.put({__MODULE__, :source_inventory_after_enoent_hook}, fun)
    :ok
  end

  def __test_set_source_inventory_after_enoent_hook__(nil) do
    Process.delete({__MODULE__, :source_inventory_after_enoent_hook})
    :ok
  end

  defp atomic_create_source_inventory(host_path, bytes)
       when is_binary(host_path) and is_binary(bytes) do
    dir = Path.dirname(host_path)
    token = Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)
    # Unique create-staging name under the owner dir — never a fixed removable
    # path (e.g. basename.tmp) that could collide with or delete another writer.
    temporary =
      Path.join(dir, @source_inventory_basename <> ".create." <> token)

    case File.mkdir_p(dir) do
      :ok ->
        case File.write(temporary, bytes, [:binary, :exclusive]) do
          :ok ->
            # We exclusively created `temporary` — only then may we remove it.
            create_link_owned_staging(temporary, host_path, bytes)

          {:error, :eexist} ->
            # Staging-name collision: do not rm — we do not own that path.
            {:error, {:source_inventory_publish_failed, :staging_collision}}

          {:error, reason} ->
            {:error, {:source_inventory_publish_failed, reason}}
        end

      {:error, reason} ->
        {:error, {:source_inventory_publish_failed, reason}}
    end
  end

  defp create_link_owned_staging(temporary, host_path, bytes)
       when is_binary(temporary) and is_binary(host_path) and is_binary(bytes) do
    result =
      case File.chmod(temporary, 0o600) do
        :ok ->
          case File.ln(temporary, host_path) do
            :ok ->
              # Hard link installed the inode at host_path without replacing any
              # pre-existing name. Drop the staging name; target retains data.
              :linked

            {:error, :eexist} ->
              # Race: another owner won first-writer. Never replace; re-admit.
              :exists

            {:error, reason} ->
              {:error, {:source_inventory_publish_failed, reason}}
          end

        {:error, reason} ->
          {:error, {:source_inventory_publish_failed, reason}}
      end

    # Always drop our owned staging name (whether link won or lost).
    _ = File.rm(temporary)

    case result do
      :linked -> verify_existing_source_inventory(host_path, bytes)
      :exists -> verify_existing_source_inventory(host_path, bytes)
      {:error, _} = error -> error
    end
  end

  defp verify_existing_source_inventory(host_path, expected_bytes)
       when is_binary(host_path) and is_binary(expected_bytes) do
    case File.lstat(host_path) do
      {:ok, %File.Stat{type: :regular, size: size}} ->
        cond do
          size != byte_size(expected_bytes) ->
            {:error, :source_inventory_mismatch}

          true ->
            case File.read(host_path) do
              {:ok, ^expected_bytes} ->
                :ok

              {:ok, _other} ->
                {:error, :source_inventory_mismatch}

              {:error, reason} ->
                {:error, {:source_inventory_publish_failed, reason}}
            end
        end

      {:ok, %File.Stat{type: _other}} ->
        {:error, :source_inventory_unsafe_shape}

      {:error, :enoent} ->
        # Vanished between race observation and re-lstat — fail closed (no retry
        # loop that could clobber a concurrent first writer).
        {:error, :source_inventory_publish_failed}

      {:error, reason} ->
        {:error, {:source_inventory_publish_failed, reason}}
    end
  end

  defp maybe_put_inventory_evidence(result, nil), do: result

  defp maybe_put_inventory_evidence(result, %{paths_sha256: digest, path_count: count})
       when is_map(result) and is_binary(digest) and is_integer(count) do
    result
    |> Map.put(:source_inventory_paths_sha256, digest)
    |> Map.put(:source_inventory_path_count, count)
    # Never include the full path list in normal validation evidence.
    |> Map.delete(:paths)
    |> Map.delete(:source_inventory_paths)
  end

  defp maybe_put_inventory_evidence(result, _), do: result

  defp resolve_git_common_dir(path, deadline_ms) do
    with {:ok, output} <-
           git_direct(
             ["-C", path, "rev-parse", "--is-inside-work-tree"],
             deadline_ms
           ),
         true <- String.trim(output) in ["true", "true\n"],
         {:ok, git_dir} <-
           git_direct(["-C", path, "rev-parse", "--git-common-dir"], deadline_ms) do
      git_dir = String.trim(git_dir)

      absolute =
        if Path.type(git_dir) == :absolute,
          do: git_dir,
          else: Path.expand(git_dir, path)

      case SafePath.resolve_real(absolute) do
        {:ok, real} -> {:ok, real}
        _ -> {:error, :git_dir_unavailable}
      end
    else
      false -> {:error, :not_a_git_worktree}
      {:error, reason} -> {:error, reason}
      _ -> {:error, :not_a_git_worktree}
    end
  end

  # Isolated, structured-argv git via the childless Shell primitive. Never uses
  # the candidate repo's local config for filter/hook/fsmonitor execution.
  defp git_direct(args, deadline_ms, extra_env \\ [], exec_opts \\ [])
       when is_list(args) and is_integer(deadline_ms) and is_list(exec_opts) do
    maybe_observe_tree_binding_git(args)

    shell_opts =
      [
        timeout: nil,
        env: isolated_git_env(extra_env),
        clear_env: true,
        sandbox: :none,
        stdin: Keyword.get(exec_opts, :stdin)
      ]

    with {:ok, rem} <- remaining_timeout(deadline_ms),
         {:ok, result} <-
           Arbor.Shell.execute_direct(
             "git",
             isolated_git_args(args),
             shell_opts
             |> Keyword.put(:timeout, rem)
             |> Enum.reject(fn {_key, value} -> is_nil(value) end)
           ) do
      classify_git_result(result, git_operation(args))
    else
      {:error, reason} -> {:error, reason}
      _ -> {:error, {:git_failed, git_operation(args), :unknown}}
    end
  end

  defp classify_git_result(result, operation) when is_map(result) do
    cond do
      Map.get(result, :timed_out) == true ->
        {:error, {:git_timeout, operation}}

      Map.get(result, :output_limit_exceeded) == true or
          Map.get(result, :output_truncated) == true ->
        {:error, {:git_output_limit, operation}}

      Map.get(result, :cancelled) == true ->
        {:error, {:git_cancelled, operation}}

      Map.get(result, :containment_failure) == true ->
        {:error, {:git_containment_failed, operation}}

      Map.get(result, :exit_code) == 0 ->
        {:ok, Map.get(result, :stdout) || ""}

      Map.get(result, :exit_code) == 137 ->
        {:error, {:git_killed, operation}}

      true ->
        {:error, {:git_failed, operation, Map.get(result, :exit_code)}}
    end
  end

  defp classify_git_result(_result, operation),
    do: {:error, {:git_failed, operation, :invalid_result}}

  defp git_operation(args) when is_list(args) do
    Enum.find(
      [
        :hash_object,
        :update_index,
        :write_tree,
        :read_tree,
        :ls_files,
        :rev_parse,
        :init
      ],
      :git,
      fn operation -> git_operation_arg(operation) in args end
    )
  end

  defp git_operation_arg(:hash_object), do: "hash-object"
  defp git_operation_arg(:update_index), do: "update-index"
  defp git_operation_arg(:write_tree), do: "write-tree"
  defp git_operation_arg(:read_tree), do: "read-tree"
  defp git_operation_arg(:ls_files), do: "ls-files"
  defp git_operation_arg(:rev_parse), do: "rev-parse"
  defp git_operation_arg(:init), do: "init"

  defp maybe_observe_tree_binding_git(args) when is_list(args) do
    case Process.get({__MODULE__, :tree_binding_git_observer}) do
      fun when is_function(fun, 1) ->
        _ = fun.(git_operation(args))
        :ok

      _ ->
        :ok
    end
  end

  # Match the Git action isolation prefix: no hooks, no fsmonitor, no external
  # attribute/exclude files. Clean filters are additionally defeated by hashing
  # with --no-filters into a private GIT_DIR rather than `git add` in-place.
  defp isolated_git_args(args) when is_list(args) do
    [
      "--no-pager",
      "--no-replace-objects",
      "-c",
      "core.hooksPath=/dev/null",
      "-c",
      "core.fsmonitor=false",
      "-c",
      "core.useBuiltinFSMonitor=false",
      "-c",
      "core.attributesFile=/dev/null",
      "-c",
      "core.excludesFile=/dev/null",
      "-c",
      "core.pager=cat",
      "-c",
      "core.askPass=",
      "-c",
      "credential.helper=",
      "-c",
      "sequence.editor=",
      "-c",
      "core.editor="
      | args
    ]
  end

  defp isolated_git_env(extra) when is_list(extra) do
    base = %{
      "GIT_CONFIG_NOSYSTEM" => "1",
      "GIT_CONFIG_GLOBAL" => "/dev/null",
      "GIT_CONFIG_SYSTEM" => "/dev/null",
      "GIT_TERMINAL_PROMPT" => "0",
      "GIT_OPTIONAL_LOCKS" => "0",
      "GIT_ATTR_NOSYSTEM" => "1"
    }

    Enum.reduce(extra, base, fn {k, v}, acc ->
      Map.put(acc, to_string(k), to_string(v))
    end)
  end

  # Preserve exact path bytes from NUL-delimited git output. Do not String.trim:
  # leading/trailing spaces are valid filename characters.
  defp split_z(binary) when is_binary(binary) do
    binary
    |> :binary.split(<<0>>, [:global])
    |> Enum.reject(&(&1 == ""))
  end

  defp split_z(_), do: []

  defp bound_path(path) when is_binary(path), do: truncate_bytes_raw(path, 256)
  defp bound_path(other), do: bound_cleanup_diagnostic(other)

  defp absolute_deadline(timeout_ms) when is_integer(timeout_ms) and timeout_ms >= 0 do
    System.monotonic_time(:millisecond) + timeout_ms
  end

  defp absolute_deadline(_), do: System.monotonic_time(:millisecond) + mix_timeout()

  defp remaining_timeout(nil), do: {:ok, mix_timeout()}

  defp remaining_timeout(deadline_ms) when is_integer(deadline_ms) do
    remaining = deadline_ms - System.monotonic_time(:millisecond)

    if remaining > 0 do
      {:ok, remaining}
    else
      {:error, :operation_deadline_exceeded}
    end
  end

  defp remaining_timeout(_), do: {:error, :operation_deadline_exceeded}

  @doc false
  def format_error(reason) when is_binary(reason), do: reason
  def format_error(reason), do: inspect(reason)

  @doc false
  @spec validation_infrastructure_error?(term()) :: boolean()
  def validation_infrastructure_error?({:validation_infrastructure_error, classification})
      when classification in [
             :dependency_baseline_mix_lock_invalid,
             :dependency_baseline_mix_lock_mismatch
           ],
      do: true

  def validation_infrastructure_error?(_), do: false

  @doc false
  @spec public_action_error(term(), String.t()) :: {:error, term()}
  def public_action_error(reason, prefix) when is_binary(prefix) do
    if validation_infrastructure_error?(reason) do
      {:error, reason}
    else
      {:error, prefix <> format_error(reason)}
    end
  end

  defp default_mix_env(["test" | _args]), do: %{"MIX_ENV" => "test"}
  defp default_mix_env(_args), do: %{}

  @doc false
  def shared_host_mix_env(path, opts \\ [])

  def shared_host_mix_env(path, opts) when is_binary(path) and is_list(opts), do: %{}

  def shared_host_mix_env(_path, _opts), do: %{}

  @doc false
  def scrub_caller_env(env) when is_map(env) do
    env
    |> Enum.reduce(%{}, fn {key, value}, acc ->
      string_key = env_key(key)

      cond do
        string_key in @module_owned_env_keys ->
          acc

        MapSet.member?(@safe_caller_env_keys, string_key) and is_binary(value) ->
          Map.put(acc, string_key, value)

        true ->
          acc
      end
    end)
  end

  def scrub_caller_env(_), do: %{}

  defp require_projections(nil, _revision, _wrapper), do: {:error, :validation_resource_required}

  defp require_projections(resource, revision, wrapper)
       when is_map(resource) and is_binary(wrapper),
       do: build_projections_for_resource(resource, revision, wrapper)

  defp require_projections(_, _, _), do: {:error, :invalid_validation_resource}

  # No production ephemeral execution roots: only owner-scoped validation
  # resources may supply path-bearing Mix env.
  defp resource_env_paths(nil, _revision, _project_path),
    do: {:error, :validation_resource_required}

  defp resource_env_paths(resource, revision, _project_path) when is_map(resource) do
    with {:ok, paths} <- revision_private_paths(resource, revision) do
      {:ok,
       %{
         home_path: paths.home_path,
         tmp_path: paths.tmp_path,
         build_path: paths.build_path,
         deps_path: paths.deps_path
       }, nil}
    end
  end

  defp resource_env_paths(_, _, _), do: {:error, :invalid_validation_resource}

  defp revision_private_paths(resource, :candidate) when is_map(resource) do
    build = resource_field(resource, :candidate_build_path)

    runtime =
      resource_field(resource, :candidate_runtime_path) ||
        if(is_binary(build), do: Path.dirname(build), else: nil)

    runner_dir =
      resource_field(resource, :candidate_runner_dir_path) ||
        if(is_binary(runtime), do: Path.join(runtime, "runner"), else: nil)

    result_dir =
      resource_field(resource, :candidate_result_dir_path) ||
        if(is_binary(runtime), do: Path.join(runtime, "result"), else: nil)

    paths = %{
      worktree_path: resource_field(resource, :candidate_path),
      runtime_path: runtime,
      home_path:
        resource_field(resource, :candidate_home_path) || resource_field(resource, :home_path),
      tmp_path:
        resource_field(resource, :candidate_tmp_path) || resource_field(resource, :tmp_path),
      build_path: build,
      deps_path: resource_field(resource, :candidate_deps_path),
      runner_dir_path: runner_dir,
      result_dir_path: result_dir
    }

    if Enum.all?(Map.values(paths), &(is_binary(&1) and &1 != "")) do
      {:ok, paths}
    else
      {:error, :invalid_validation_resource}
    end
  end

  defp revision_private_paths(resource, :base) when is_map(resource) do
    runtime = resource_field(resource, :base_runtime_path)

    runner_dir =
      resource_field(resource, :base_runner_dir_path) ||
        if(is_binary(runtime), do: Path.join(runtime, "runner"), else: nil)

    result_dir =
      resource_field(resource, :base_result_dir_path) ||
        if(is_binary(runtime), do: Path.join(runtime, "result"), else: nil)

    paths = %{
      worktree_path: resource_field(resource, :base_worktree_path),
      runtime_path: runtime,
      home_path: resource_field(resource, :base_home_path),
      tmp_path: resource_field(resource, :base_tmp_path),
      build_path: resource_field(resource, :base_build_path),
      deps_path: resource_field(resource, :base_deps_path),
      runner_dir_path: runner_dir,
      result_dir_path: result_dir
    }

    if Enum.all?(Map.values(paths), &(is_binary(&1) and &1 != "")) do
      {:ok, paths}
    else
      {:error, :invalid_validation_resource}
    end
  end

  defp revision_private_paths(_, _), do: {:error, :invalid_validation_resource}

  defp enforce_module_owned_keys(env, roots, resource_paths) do
    Map.merge(env, %{
      "ARBOR_MIX_CONTAINED" => "1",
      # Fixed guest path only — never derived from caller opts or host paths.
      # Shell plan also sets this; Actions sets it so any contained child that
      # inherits module-owned env can resolve the attested inventory.
      "ARBOR_SOURCE_INVENTORY_PATH" => @guest_source_inventory_path,
      "ARBOR_ERLANG_ROOT" => roots.erlang_root,
      "ARBOR_ELIXIR_ROOT" => roots.elixir_root,
      "PATH" => contained_path(roots),
      "HOME" => resource_paths.home_path,
      "TMPDIR" => resource_paths.tmp_path,
      "TMP" => resource_paths.tmp_path,
      "TEMP" => resource_paths.tmp_path,
      "MIX_HOME" => Path.join(resource_paths.home_path, ".mix"),
      # Archives are executable tooling, not mutable project state. Use only the
      # matching archive set shipped inside the already-projected Elixir root.
      "MIX_ARCHIVES" => Path.join(roots.elixir_root, ".mix/archives"),
      "HEX_HOME" => Path.join(resource_paths.home_path, ".hex"),
      "REBAR_CACHE_DIR" => Path.join(resource_paths.home_path, ".cache/rebar3"),
      "MIX_BUILD_PATH" => resource_paths.build_path,
      "MIX_BUILD_ROOT" => false,
      "MIX_DEPS_PATH" => resource_paths.deps_path,
      "ERL_LIBS" => false
    })
  end

  defp contained_path(roots) do
    Enum.join(
      [
        Path.join(roots.erlang_root, "bin"),
        Path.join(roots.elixir_root, "bin"),
        "/usr/bin",
        "/bin"
      ],
      ":"
    )
  end

  # Ephemeral private trees are no longer used for production Mix execution.
  # Keep enforcing cleanup helper above for any residual roots from older paths
  # or failure settlement. create_private_tree remains available for tests that
  # inject partial cleanup scenarios via the registry.

  defp validation_caller(context) when is_map(context) do
    %{
      task_id: Workspace.context_task_id(context),
      principal_id: Workspace.context_principal_id(context),
      cleanup_failures:
        Map.get(context, :cleanup_failures) || Map.get(context, "cleanup_failures"),
      force_cleanup_failure_once:
        Map.get(context, :force_cleanup_failure_once) == true ||
          Map.get(context, "force_cleanup_failure_once") == true,
      force_dependency_snapshot_failure:
        Map.get(context, :force_dependency_snapshot_failure) == true ||
          Map.get(context, "force_dependency_snapshot_failure") == true,
      force_partial_cleanup_failure_once:
        Map.get(context, :force_partial_cleanup_failure_once) == true ||
          Map.get(context, "force_partial_cleanup_failure_once") == true,
      server: Map.get(context, :server) || Map.get(context, "server")
    }
  end

  defp projection(path, mode, purpose)
       when is_binary(path) and is_atom(mode) and is_atom(purpose) do
    %{
      "path" => path,
      "mode" => Atom.to_string(mode),
      "purpose" => Atom.to_string(purpose)
    }
  end

  defp resource_field(resource, key) when is_map(resource) and is_atom(key) do
    Map.get(resource, key) || Map.get(resource, Atom.to_string(key))
  end

  defp env_key(key) when is_atom(key), do: Atom.to_string(key)
  defp env_key(key) when is_binary(key), do: key
  defp env_key(_), do: ""

  # Wrapper authority comes only from loaded application/module code roots.
  # Never bake a developer source path into the BEAM; a release layout without
  # a bundled reviewed wrapper fails closed.
  defp code_root_anchors do
    [
      safe_app_dir(:arbor_actions),
      safe_lib_dir(:arbor_actions),
      safe_module_dir(),
      safe_app_dir(:arbor_kernel_runtime),
      safe_lib_dir(:arbor_kernel_runtime)
    ]
    |> Enum.reject(&is_nil/1)
  end

  defp safe_app_dir(app) do
    Application.app_dir(app)
  rescue
    _ -> nil
  end

  defp safe_lib_dir(app) do
    case :code.lib_dir(app) do
      path when is_list(path) -> List.to_string(path)
      _ -> nil
    end
  end

  defp safe_module_dir do
    case :code.which(__MODULE__) do
      path when is_list(path) -> Path.dirname(List.to_string(path))
      _ -> nil
    end
  end

  defp ancestor_paths(nil), do: []

  defp ancestor_paths(path) when is_binary(path) do
    path = Path.expand(path)
    do_ancestors(path, [path])
  end

  defp do_ancestors(path, acc) do
    parent = Path.dirname(path)

    if parent == path do
      Enum.reverse(acc)
    else
      do_ancestors(parent, [parent | acc])
    end
  end

  defp verify_wrapper_at(root) when is_binary(root) do
    wrapper = Path.join(root, "bin/mix")

    with true <- umbrella_root?(root),
         true <- File.regular?(wrapper),
         true <- executable_file?(wrapper),
         {:ok, canonical} <- SafePath.resolve_real(wrapper),
         true <- File.regular?(canonical),
         true <- executable_file?(canonical),
         {:ok, canonical_root} <- SafePath.resolve_real(root),
         true <- path_under?(canonical, Path.join(canonical_root, "bin")) do
      {:ok, canonical}
    else
      _ -> {:error, :mix_wrapper_unavailable}
    end
  end

  defp umbrella_root?(path) do
    File.exists?(Path.join(path, "mix.exs")) and File.dir?(Path.join(path, "apps")) and
      File.dir?(Path.join(path, "bin"))
  end

  defp executable_file?(path) do
    case File.stat(path) do
      {:ok, %File.Stat{type: :regular, mode: mode}} ->
        Bitwise.band(mode, 0o111) != 0

      _ ->
        false
    end
  end

  defp path_under?(path, parent) do
    path == parent or String.starts_with?(path, parent <> "/")
  end

  defp resolve_erlang_root do
    root = :code.root_dir() |> to_string() |> Path.expand()
    erl = Path.join(root, "bin/erl")

    with {:ok, canonical} <- SafePath.resolve_real(root),
         erl_path = Path.join(canonical, "bin/erl"),
         true <- File.exists?(erl_path) or File.exists?(erl) do
      {:ok, canonical}
    else
      _ -> {:error, :erlang_root_unavailable}
    end
  end

  defp resolve_elixir_root do
    elixir_lib = :code.lib_dir(:elixir) |> to_string() |> Path.expand()
    root = elixir_lib |> Path.dirname() |> Path.dirname()

    with {:ok, canonical} <- SafePath.resolve_real(root),
         true <- executable_file?(Path.join(canonical, "bin/mix")),
         true <- executable_file?(Path.join(canonical, "bin/elixir")) do
      {:ok, canonical}
    else
      _ -> {:error, :elixir_root_unavailable}
    end
  end

  @doc false
  # Production Mix actions always require an owner-issued workspace lease.
  # There is no optional bypass: missing workspace_id fails closed before spawn.
  def run_with_required_workspace(path, args, params, context, base_opts) do
    case required_workspace_id(params) do
      {:ok, workspace_id} ->
        timeout = Keyword.get(base_opts, :timeout, mix_timeout())
        deadline_ms = absolute_deadline(timeout)
        bind_tree? = Keyword.get(base_opts, :bind_committable_tree, true)

        with_validation_resource(
          workspace_id,
          context || %{},
          fn resource ->
            case remaining_timeout(deadline_ms) do
              {:ok, remaining} ->
                run_mix(
                  path,
                  args,
                  base_opts
                  |> Keyword.put(:validation_resource, resource)
                  |> Keyword.put(:timeout, remaining)
                  |> Keyword.put(:deadline_ms, deadline_ms)
                  |> Keyword.put(:bind_committable_tree, bind_tree?)
                )

              {:error, reason} ->
                {:error, reason}
            end
          end,
          timeout: timeout,
          deadline_ms: deadline_ms
        )

      :error ->
        {:error, :workspace_id_required}
    end
  end

  # Back-compat alias used by older call sites/tests; behaves as required.
  @doc false
  def run_with_optional_workspace(path, args, params, context, base_opts) do
    run_with_required_workspace(path, args, params, context, base_opts)
  end

  @doc false
  def required_workspace_id(params) when is_map(params) do
    case Map.get(params, :workspace_id) || Map.get(params, "workspace_id") do
      id when is_binary(id) and id != "" -> {:ok, id}
      _ -> :error
    end
  end

  def required_workspace_id(_), do: :error

  @doc false
  def optional_workspace_id(params) do
    case required_workspace_id(params) do
      {:ok, id} -> id
      :error -> nil
    end
  end

  @doc false
  def timeout_opts(params) when is_map(params) do
    if params[:timeout], do: [timeout: params[:timeout]], else: []
  end

  def timeout_opts(_), do: []

  defmodule Compile do
    alias Arbor.Actions.Observations, as: ActionObservations

    @moduledoc """
    Run `mix compile`.

    Requires `Arbor.Actions.authorized_principal/2`. Direct `run/2` without
    the facade-issued envelope fails closed and does not launch mix. The
    authorized path is `Arbor.Actions.authorize_and_execute/4`, then
    `Arbor.Actions.Mix.run_with_required_workspace/5`. This surface never
    falls back to `Arbor.Shell.authorize_and_execute/3`.

    ## Parameters

    | Name | Type | Required | Description |
    |------|------|----------|-------------|
    | `path` | string | yes | Project root |
    | `workspace_id` | string | yes | Opaque workspace lease for owner-scoped validation resources |
    | `warnings_as_errors` | boolean | no | Pass `--warnings-as-errors` to the project compile |
    | `timeout` | integer | no | Command timeout in ms (default 5 min) |
    """

    use Jido.Action,
      name: "mix_compile",
      description:
        "Run `mix compile` in a project directory (Mix compiles attested dependencies)",
      category: "mix",
      tags: ["mix", "compile", "elixir"],
      schema: [
        path: [type: :string, required: true, doc: "Project root path"],
        workspace_id: [
          type: :string,
          required: true,
          doc: "Opaque workspace lease id for owner-scoped validation resources"
        ],
        warnings_as_errors: [
          type: :boolean,
          default: false,
          doc: "Treat compiler warnings as errors"
        ],
        timeout: [type: :non_neg_integer, doc: "Command timeout in ms"]
      ]

    alias Arbor.Actions
    alias Arbor.Actions.Mix, as: MixAction

    def taint_roles do
      %{
        path: {:control, requires: [:path_traversal]},
        workspace_id: :control,
        warnings_as_errors: :control,
        timeout: :control
      }
    end

    @impl true
    @spec run(map(), map()) :: {:ok, map()} | {:error, String.t() | tuple()}
    def run(%{path: path} = params, context) do
      case Actions.authorized_principal(context, __MODULE__) do
        {:ok, _principal_id} ->
          ActionObservations.emit_started(__MODULE__, params)

          args = build_args(params)

          # System-owned intensive containment for default-profile compile validation.
          # Not caller-controlled; Shell validates the closed `:intensive` profile.
          opts =
            MixAction.timeout_opts(params) ++
              [bind_committable_tree: true, resource_profile: :intensive]

          case MixAction.run_with_required_workspace(path, args, params, context || %{}, opts) do
            {:ok, result} ->
              proj = MixAction.project_shell_validation(result)
              feedback = MixAction.compile_feedback(result)

              output = %{
                path: path,
                exit_code: proj.exit_code,
                passed: proj.passed,
                reason: proj.reason,
                stdout: result.stdout,
                stderr: result.stderr,
                feedback: feedback,
                feedback_json: Jason.encode!(feedback),
                validated_tree_oid: Map.get(result, :validated_tree_oid),
                validated_head: Map.get(result, :validated_head),
                termination: proj.termination
              }

              ActionObservations.emit_completed(__MODULE__, %{
                path: path,
                passed: output.passed
              })

              {:ok, output}

            {:error, reason} ->
              ActionObservations.emit_failed(__MODULE__, reason)
              MixAction.public_action_error(reason, "mix compile failed to execute: ")
          end

        {:error, reason} ->
          {:error, Actions.unauthorized_message(reason)}
      end
    end

    defp build_args(params), do: MixAction.compile_argv(params)
  end

  defmodule Test do
    alias Arbor.Actions.Observations, as: ActionObservations

    @moduledoc """
    Run `mix test`.

    Requires `Arbor.Actions.authorized_principal/2`. Direct `run/2` without
    the facade-issued envelope fails closed and does not launch mix. The
    authorized path is `Arbor.Actions.authorize_and_execute/4`, then
    `Arbor.Actions.Mix.run_with_required_workspace/5`. This surface never
    falls back to `Arbor.Shell.authorize_and_execute/3`.

    ## Parameters

    | Name | Type | Required | Description |
    |------|------|----------|-------------|
    | `path` | string | yes | Project root |
    | `workspace_id` | string | yes | Opaque workspace lease for owner-scoped validation resources |
    | `test_paths` | list | no | Specific test files/dirs to run |
    | `tags` | string | no | `--only` tag filter (e.g. `"fast"`) |
    | `seed` | integer | no | Test seed for deterministic ordering |
    | `timeout` | integer | no | Command timeout in ms (default 5 min) |

    ## Returns

    - `path` — project path
    - `exit_code` — `mix test` exit code (0 = success)
    - `passed` — boolean derived from exit_code (no `?` suffix so this
      can be used directly in DOT edge conditions like
      `context.exec.<node>.passed=true`)
    - `stdout` — captured stdout
    - `stderr` — captured stderr
    - `feedback` — JSON-clean bounded output excerpts, truncation flags,
      and full-output SHA-256 hashes
    - `feedback_json` — JSON serialization of `feedback`
    """

    use Jido.Action,
      name: "mix_test",
      description: "Run `mix test` in a project directory",
      category: "mix",
      tags: ["mix", "test", "elixir"],
      schema: [
        path: [type: :string, required: true, doc: "Project root path"],
        workspace_id: [
          type: :string,
          required: true,
          doc: "Opaque workspace lease id for owner-scoped validation resources"
        ],
        test_paths: [type: {:list, :string}, doc: "Specific test paths to run"],
        tags: [type: :string, doc: "Tag filter for --only"],
        seed: [type: :non_neg_integer, doc: "Test seed"],
        timeout: [type: :non_neg_integer, doc: "Command timeout in ms"]
      ]

    alias Arbor.Actions
    alias Arbor.Actions.Mix, as: MixAction

    def taint_roles do
      %{
        path: {:control, requires: [:path_traversal]},
        workspace_id: :control,
        test_paths: {:control, requires: [:path_traversal]},
        tags: {:control, requires: [:command_injection]},
        seed: :data,
        timeout: :control
      }
    end

    @impl true
    @spec run(map(), map()) :: {:ok, map()} | {:error, String.t() | tuple()}
    def run(%{path: path} = params, context) do
      case Actions.authorized_principal(context, __MODULE__) do
        {:ok, _principal_id} ->
          ActionObservations.emit_started(__MODULE__, params)

          opts = MixAction.timeout_opts(params) ++ [bind_committable_tree: true]

          with {:ok, args} <- build_args(path, params),
               {:ok, result} <-
                 MixAction.run_with_required_workspace(path, args, params, context || %{}, opts) do
            proj = MixAction.project_shell_validation(result)
            feedback = MixAction.compile_feedback(result)

            output = %{
              path: path,
              exit_code: proj.exit_code,
              passed: proj.passed,
              reason: proj.reason,
              stdout: result.stdout,
              stderr: result.stderr,
              feedback: feedback,
              feedback_json: Jason.encode!(feedback),
              validated_tree_oid: Map.get(result, :validated_tree_oid),
              validated_head: Map.get(result, :validated_head),
              termination: proj.termination
            }

            ActionObservations.emit_completed(__MODULE__, %{
              path: path,
              passed: output.passed
            })

            {:ok, output}
          else
            {:error, {:invalid_test_path, _path} = reason} ->
              ActionObservations.emit_failed(__MODULE__, reason)
              {:error, "mix test rejected invalid test_paths: #{inspect(reason)}"}

            {:error, {:invalid_test_tag, _tag} = reason} ->
              ActionObservations.emit_failed(__MODULE__, reason)
              {:error, "mix test rejected invalid tag: #{inspect(reason)}"}

            {:error, reason} ->
              ActionObservations.emit_failed(__MODULE__, reason)
              MixAction.public_action_error(reason, "mix test failed to execute: ")
          end

        {:error, reason} ->
          {:error, Actions.unauthorized_message(reason)}
      end
    end

    defp build_args(path, params) do
      with :ok <- validate_tag(params[:tags]),
           {:ok, test_paths} <- validate_test_paths(path, params[:test_paths]) do
        args = ["test"]
        args = if params[:tags], do: args ++ ["--only", params[:tags]], else: args
        args = if params[:seed], do: args ++ ["--seed", to_string(params[:seed])], else: args

        if test_paths == [] do
          {:ok, args}
        else
          {:ok, args ++ ["--" | test_paths]}
        end
      end
    end

    defp validate_tag(nil), do: :ok

    defp validate_tag(tag) when is_binary(tag) do
      if Regex.match?(~r/\A[A-Za-z_][A-Za-z0-9_.-]*\z/, tag),
        do: :ok,
        else: {:error, {:invalid_test_tag, tag}}
    end

    defp validate_tag(tag), do: {:error, {:invalid_test_tag, tag}}

    defp validate_test_paths(_root, nil), do: {:ok, []}
    defp validate_test_paths(_root, []), do: {:ok, []}

    defp validate_test_paths(root, paths) when is_list(paths) do
      Enum.reduce_while(paths, {:ok, []}, fn test_path, {:ok, accepted} ->
        case validate_test_path(root, test_path) do
          :ok -> {:cont, {:ok, [test_path | accepted]}}
          {:error, reason} -> {:halt, {:error, reason}}
        end
      end)
      |> case do
        {:ok, accepted} -> {:ok, Enum.reverse(accepted)}
        error -> error
      end
    end

    defp validate_test_paths(_root, paths), do: {:error, {:invalid_test_path, paths}}

    defp validate_test_path(root, test_path) when is_binary(test_path) do
      path_without_line = Regex.replace(~r/:\d+\z/, test_path, "")
      expanded_root = Path.expand(root)
      expanded = Path.expand(path_without_line, expanded_root)

      valid_shape? =
        Regex.match?(
          ~r/\A(?:apps\/[A-Za-z0-9_.-]+\/)?test(?:\/[A-Za-z0-9_.()&+@ -]+)*(?::\d+)?\z/,
          test_path
        )

      contained? = canonical_test_path?(expanded_root, expanded)

      if valid_shape? and contained? and File.exists?(expanded) do
        :ok
      else
        {:error, {:invalid_test_path, test_path}}
      end
    end

    defp validate_test_path(_root, test_path), do: {:error, {:invalid_test_path, test_path}}

    defp canonical_test_path?(root, path) do
      with {:ok, canonical_root} <- SafePath.resolve_real(root),
           {:ok, canonical_path} <- SafePath.resolve_real(path) do
        canonical_path == canonical_root or
          String.starts_with?(canonical_path, canonical_root <> "/")
      else
        _ -> false
      end
    end
  end

  defmodule Quality do
    alias Arbor.Actions.Observations, as: ActionObservations

    @moduledoc """
    Run `mix quality` (the Arbor-wide format-check + credo --strict alias
    defined in the umbrella's mix.exs).

    Requires `Arbor.Actions.authorized_principal/2`. Direct `run/2` without
    the facade-issued envelope fails closed and does not launch mix. The
    authorized path is `Arbor.Actions.authorize_and_execute/4`, then
    `Arbor.Actions.Mix.run_with_required_workspace/5`. This surface never
    falls back to `Arbor.Shell.authorize_and_execute/3`.

    ## Parameters

    | Name | Type | Required | Description |
    |------|------|----------|-------------|
    | `path` | string | yes | Project root |
    | `workspace_id` | string | yes | Opaque workspace lease for owner-scoped validation resources |
    | `timeout` | integer | no | Command timeout in ms (default 5 min) |

    ## Returns

    - `path` — project path
    - `exit_code` — `mix quality` exit code (0 = passed all checks)
    - `passed` — boolean derived from exit_code
    - `stdout` / `stderr` — captured output
    """

    use Jido.Action,
      name: "mix_quality",
      description: "Run `mix quality` (format-check + credo)",
      category: "mix",
      tags: ["mix", "quality", "lint", "elixir"],
      schema: [
        path: [type: :string, required: true, doc: "Project root path"],
        workspace_id: [
          type: :string,
          required: true,
          doc: "Opaque workspace lease id for owner-scoped validation resources"
        ],
        timeout: [type: :non_neg_integer, doc: "Command timeout in ms"]
      ]

    alias Arbor.Actions
    alias Arbor.Actions.Mix, as: MixAction

    def taint_roles do
      %{
        path: {:control, requires: [:path_traversal]},
        workspace_id: :control,
        timeout: :control
      }
    end

    @impl true
    @spec run(map(), map()) :: {:ok, map()} | {:error, String.t() | tuple()}
    def run(%{path: path} = params, context) do
      case Actions.authorized_principal(context, __MODULE__) do
        {:ok, _principal_id} ->
          ActionObservations.emit_started(__MODULE__, params)

          opts = MixAction.timeout_opts(params) ++ [bind_committable_tree: true]

          case MixAction.run_with_required_workspace(
                 path,
                 ["quality"],
                 params,
                 context || %{},
                 opts
               ) do
            {:ok, result} ->
              proj = MixAction.project_shell_validation(result)

              output = %{
                path: path,
                exit_code: proj.exit_code,
                passed: proj.passed,
                reason: proj.reason,
                stdout: result.stdout,
                stderr: result.stderr,
                validated_tree_oid: Map.get(result, :validated_tree_oid),
                validated_head: Map.get(result, :validated_head),
                termination: proj.termination
              }

              ActionObservations.emit_completed(__MODULE__, %{
                path: path,
                passed: output.passed
              })

              {:ok, output}

            {:error, reason} ->
              ActionObservations.emit_failed(__MODULE__, reason)
              MixAction.public_action_error(reason, "mix quality failed to execute: ")
          end

        {:error, reason} ->
          {:error, Actions.unauthorized_message(reason)}
      end
    end
  end

  defmodule Format do
    alias Arbor.Actions.Observations, as: ActionObservations

    @moduledoc """
    Run `mix format`. Default mode rewrites files; `check_only: true` runs
    `mix format --check-formatted` and reports drift without writing.

    Requires `Arbor.Actions.authorized_principal/2`. Direct `run/2` without
    the facade-issued envelope fails closed and does not launch mix. The
    authorized path is `Arbor.Actions.authorize_and_execute/4`, then
    `Arbor.Actions.Mix.run_with_required_workspace/5`. This surface never
    falls back to `Arbor.Shell.authorize_and_execute/3`.

    ## Parameters

    | Name | Type | Required | Description |
    |------|------|----------|-------------|
    | `path` | string | yes | Project root |
    | `workspace_id` | string | yes | Opaque workspace lease for owner-scoped validation resources |
    | `check_only` | boolean | no | `--check-formatted` mode (default false) |
    | `files` | list | no | Existing project-relative files (no options or globs) |

    ## Returns

    - `path` — project path
    - `exit_code` — exit code (0 = clean / formatted, non-zero = drift in check_only mode)
    - `passed` — boolean derived from the formatter exit status
    - `stdout` / `stderr` — captured output
    """

    use Jido.Action,
      name: "mix_format",
      description: "Run `mix format` (write or check-only)",
      category: "mix",
      tags: ["mix", "format", "elixir"],
      schema: [
        path: [type: :string, required: true, doc: "Project root path"],
        workspace_id: [
          type: :string,
          required: true,
          doc: "Opaque workspace lease id for owner-scoped validation resources"
        ],
        check_only: [type: :boolean, default: false, doc: "Check-only mode"],
        files: [
          type: {:list, :string},
          doc: "Existing project-relative files (no options or globs)"
        ]
      ]

    alias Arbor.Actions
    alias Arbor.Common.SafePath
    alias Arbor.Actions.Mix, as: MixAction

    def taint_roles do
      %{
        path: {:control, requires: [:path_traversal]},
        workspace_id: :control,
        check_only: :control,
        files: {:control, requires: [:path_traversal]}
      }
    end

    @impl true
    @spec run(map(), map()) :: {:ok, map()} | {:error, String.t() | tuple()}
    def run(%{} = params, context) do
      case Actions.authorized_principal(context, __MODULE__) do
        {:ok, _principal_id} ->
          with {:ok, path, args} <- build_invocation(params) do
            ActionObservations.emit_started(__MODULE__, params)
            # Write mode intentionally mutates sources; check-only binds the tree.
            bind_tree? = Map.get(params, :check_only, false) == true
            opts = [bind_committable_tree: bind_tree?]

            case MixAction.run_with_required_workspace(path, args, params, context || %{}, opts) do
              {:ok, result} ->
                proj = MixAction.project_shell_validation(result)

                output = %{
                  path: path,
                  exit_code: proj.exit_code,
                  passed: proj.passed,
                  reason: proj.reason,
                  stdout: result.stdout,
                  stderr: result.stderr,
                  termination: proj.termination
                }

                ActionObservations.emit_completed(__MODULE__, %{
                  path: path,
                  passed: output.passed
                })

                {:ok, output}

              {:error, reason} ->
                ActionObservations.emit_failed(__MODULE__, reason)
                MixAction.public_action_error(reason, "mix format failed to execute: ")
            end
          else
            {:error, reason} ->
              {:error, "mix format rejected invalid invocation: #{inspect(reason)}"}
          end

        {:error, reason} ->
          {:error, Actions.unauthorized_message(reason)}
      end
    end

    def run(_params, _context),
      do: {:error, "mix format rejected invalid invocation: :invalid_format_params"}

    defp build_invocation(params) do
      with :ok <- validate_option_keys(params),
           {:ok, path} <- validate_root(params[:path]),
           {:ok, check_only} <- validate_check_only(Map.get(params, :check_only, false)),
           {:ok, files} <- validate_files(path, Map.get(params, :files)) do
        options = if check_only, do: ["--check-formatted"], else: []
        file_args = if files == [], do: [], else: ["--" | files]
        {:ok, path, ["format"] ++ options ++ file_args}
      end
    end

    defp validate_option_keys(params) do
      if Enum.all?(Map.keys(params), &(&1 in [:path, :workspace_id, :check_only, :files])),
        do: :ok,
        else: {:error, :unsupported_format_option}
    end

    defp validate_root(path) when is_binary(path) and path != "" do
      case SafePath.resolve_real(path) do
        {:ok, canonical} ->
          if File.dir?(canonical), do: {:ok, canonical}, else: {:error, :invalid_format_root}

        _other ->
          {:error, :invalid_format_root}
      end
    end

    defp validate_root(_path), do: {:error, :invalid_format_root}

    defp validate_check_only(value) when is_boolean(value), do: {:ok, value}
    defp validate_check_only(_value), do: {:error, :invalid_check_only}

    defp validate_files(_root, nil), do: {:ok, []}
    defp validate_files(_root, []), do: {:ok, []}

    defp validate_files(root, files) when is_list(files) do
      Enum.reduce_while(files, {:ok, []}, fn file, {:ok, accepted} ->
        case validate_file(root, file) do
          :ok -> {:cont, {:ok, [file | accepted]}}
          {:error, reason} -> {:halt, {:error, reason}}
        end
      end)
      |> case do
        {:ok, accepted} -> {:ok, Enum.reverse(accepted)}
        error -> error
      end
    end

    defp validate_files(_root, _files), do: {:error, :invalid_format_files}

    defp validate_file(root, file) when is_binary(file) do
      components = Path.split(file)

      valid_shape? =
        file != "" and byte_size(file) <= 4_096 and String.valid?(file) and
          not String.contains?(file, [<<0>>, "\n", "\r", "\\"]) and
          not Regex.match?(~r/[\x00-\x1F\x7F]/u, file) and
          not String.starts_with?(file, "-") and Path.type(file) == :relative and
          Enum.all?(components, &(&1 not in ["", ".", ".."])) and
          Regex.match?(~r/\A[A-Za-z0-9_.()&+@ -]+(?:\/[A-Za-z0-9_.()&+@ -]+)*\z/, file)

      candidate = Path.expand(file, root)

      with true <- valid_shape?,
           {:ok, canonical} <- SafePath.resolve_real(candidate),
           true <- canonical == root or String.starts_with?(canonical, root <> "/"),
           true <- File.regular?(canonical) do
        :ok
      else
        _other -> {:error, {:invalid_format_file, file}}
      end
    end

    defp validate_file(_root, file), do: {:error, {:invalid_format_file, file}}
  end

  defmodule Xref do
    alias Arbor.Actions.Observations, as: ActionObservations

    @moduledoc """
    Run bounded `mix xref` forms (graph / stats) under an owner-issued workspace.

    Requires `Arbor.Actions.authorized_principal/2`. Direct `run/2` without
    the facade-issued envelope fails closed and does not launch mix. The
    authorized path is `Arbor.Actions.authorize_and_execute/4`, then
    `Arbor.Actions.Mix.run_with_required_workspace/5`. This surface never
    falls back to `Arbor.Shell.authorize_and_execute/3`.

    Unsupported xref flags fail closed at the action/parser boundary rather than
    falling through to raw Shell.Execute.
    """

    use Jido.Action,
      name: "mix_xref",
      description: "Run bounded `mix xref` in a project directory",
      category: "mix",
      tags: ["mix", "xref", "elixir"],
      schema: [
        path: [type: :string, required: true, doc: "Project root path"],
        workspace_id: [
          type: :string,
          required: true,
          doc: "Opaque workspace lease id for owner-scoped validation resources"
        ],
        mode: [
          type: :string,
          default: "graph",
          doc: "xref mode (currently only graph)"
        ],
        format: [
          type: :string,
          doc: "Optional --format for graph mode (stats|cycles|linked)"
        ],
        timeout: [type: :non_neg_integer, doc: "Command timeout in ms"]
      ]

    alias Arbor.Actions
    alias Arbor.Actions.Mix, as: MixAction

    def taint_roles do
      %{
        path: {:control, requires: [:path_traversal]},
        workspace_id: :control,
        mode: :control,
        format: :control,
        timeout: :control
      }
    end

    @impl true
    @spec run(map(), map()) :: {:ok, map()} | {:error, String.t() | tuple()}
    def run(%{path: path} = params, context) do
      case Actions.authorized_principal(context, __MODULE__) do
        {:ok, _principal_id} ->
          ActionObservations.emit_started(__MODULE__, params)

          with {:ok, args} <- build_args(params) do
            opts = MixAction.timeout_opts(params) ++ [bind_committable_tree: true]

            case MixAction.run_with_required_workspace(path, args, params, context || %{}, opts) do
              {:ok, result} ->
                proj = MixAction.project_shell_validation(result)
                feedback = MixAction.compile_feedback(result)

                output = %{
                  path: path,
                  exit_code: proj.exit_code,
                  passed: proj.passed,
                  reason: proj.reason,
                  stdout: result.stdout,
                  stderr: result.stderr,
                  feedback: feedback,
                  feedback_json: Jason.encode!(feedback),
                  validated_tree_oid: Map.get(result, :validated_tree_oid),
                  validated_head: Map.get(result, :validated_head),
                  termination: proj.termination
                }

                ActionObservations.emit_completed(__MODULE__, %{
                  path: path,
                  passed: output.passed
                })

                {:ok, output}

              {:error, reason} ->
                ActionObservations.emit_failed(__MODULE__, reason)
                MixAction.public_action_error(reason, "mix xref failed to execute: ")
            end
          else
            {:error, reason} ->
              ActionObservations.emit_failed(__MODULE__, reason)
              {:error, "mix xref rejected invalid invocation: #{inspect(reason)}"}
          end

        {:error, reason} ->
          {:error, Actions.unauthorized_message(reason)}
      end
    end

    defp build_args(params) do
      mode = Map.get(params, :mode) || Map.get(params, "mode") || "graph"
      format = Map.get(params, :format) || Map.get(params, "format")

      cond do
        mode != "graph" ->
          {:error, :unsupported_xref_mode}

        is_binary(format) and format not in ["stats", "cycles", "linked"] ->
          {:error, :unsupported_xref_format}

        is_binary(format) ->
          {:ok, ["xref", "graph", "--format", format]}

        true ->
          {:ok, ["xref", "graph"]}
      end
    end
  end
end
