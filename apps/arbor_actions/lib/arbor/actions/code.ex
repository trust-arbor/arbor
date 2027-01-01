defmodule Arbor.Actions.Code do
  @moduledoc """
  Code verification operations as Jido actions.

  This module provides Jido-compatible actions for code compilation, testing,
  and hot-loading. These let agents verify fixes before proposing them.

  ## Actions

  | Action | Description |
  |--------|-------------|
  | `CompileAndTest` | Compile and run tests in agent worktree (safe) |
  | `HotLoad` | Hot-load a module with auto-rollback (heavily gated) |

  ## Safety Levels

  - **CompileAndTest**: Safe — runs in agent's own worktree, nothing touches the running VM
  - **HotLoad**: Powerful — requires the exact
    `arbor://code/hot_load/{module}` capability and an allowing granular trust policy

  ## Examples

      # Safe: compile and test in worktree (requires authorized_principal)
      {:ok, result} = Arbor.Actions.authorize_and_execute(
        "agent_caller",
        Arbor.Actions.Code.CompileAndTest,
        %{file: "lib/my_module.ex", test_files: ["test/my_module_test.exs"]},
        %{agent_id: "agent_caller", worktree_path: "/path/to/agent/worktree"}
      )

      # Powerful: hot-load with rollback through the authorization facade
      {:ok, result} = Arbor.Actions.authorize_and_execute(
        "agent_caller",
        Arbor.Actions.Code.HotLoad,
        %{
          module: "MyModule",
          source: "defmodule MyModule do ... end",
          verify_fn: "MyModule.health_check/0"
        },
        %{agent_id: "agent_caller"}
      )

  ## Authorization

  - CompileAndTest: `arbor://code/compile`. `run/2` requires
    `Arbor.Actions.authorized_principal/2` and must go through
    `Arbor.Actions.authorize_and_execute/4`. Compilation and tests use
    the Mix TCB (`Arbor.Actions.Mix.run_with_required_workspace/5`) after
    this action's envelope, never `Mix.Compile.run` / `Mix.Test.run`, and
    never trusted-system `Shell.execute/2` or `execute_direct/3`.
  - HotLoad: `arbor://code/hot_load/{module}` (requires an allowing trust policy)
  """

  defmodule CompileAndTest do
    alias Arbor.Actions.Observations, as: ActionObservations

    @moduledoc """
    Compile and run tests in the agent's worktree.

    This is the safe verification path — nothing touches the running VM.
    The agent compiles in its own worktree and runs `mix test` there.

    Requires `Arbor.Actions.authorized_principal/2`. Direct `run/2` without
    the facade-issued envelope fails closed. The authorized path is
    `Arbor.Actions.authorize_and_execute/4`, then the Mix TCB
    (`Arbor.Actions.Mix.run_with_required_workspace/5`). This surface never
    calls `Mix.Compile.run` / `Mix.Test.run` or trusted-system
    `Shell.execute/2` or `execute_direct/3`.

    ## Parameters

    | Name | Type | Required | Description |
    |------|------|----------|-------------|
    | `file` | string | yes | Path to the modified file (relative to worktree) |
    | `test_files` | list | no | Test files to run (relative paths) |
    | `compile_only` | boolean | no | Only compile, don't run tests (default: false) |
    | `worktree_path` | string | no | Path to worktree (uses context if not specified) |

    ## Returns

    - `compiled` - Whether compilation succeeded
    - `tests_passed` - Whether all tests passed (nil if compile_only)
    - `test_output` - Test output (if tests were run)
    - `warnings` - List of compilation warnings
    - `errors` - List of compilation errors (if failed)
    """

    use Jido.Action,
      name: "code_compile_and_test",
      description: "Compile and run tests in the agent's worktree",
      category: "code",
      tags: ["code", "compile", "test", "verify"],
      schema: [
        file: [
          type: :string,
          required: true,
          doc: "Path to the modified file (relative to worktree)"
        ],
        test_files: [
          type: {:list, :string},
          default: [],
          doc: "Test files to run (relative paths)"
        ],
        compile_only: [
          type: :boolean,
          default: false,
          doc: "Only compile, don't run tests"
        ],
        worktree_path: [
          type: :string,
          doc: "Path to worktree (uses context if not specified)"
        ]
      ]

    alias Arbor.Actions
    alias Arbor.Actions.Mix, as: MixAction

    @impl true
    @spec run(map(), map()) :: {:ok, map()} | {:error, term()}
    def run(%{file: file} = params, context) do
      with {:ok, _principal_id} <- Actions.authorized_principal(context, __MODULE__) do
        worktree = params[:worktree_path] || Map.get(context, :worktree_path)

        if is_nil(worktree) do
          {:error, "worktree_path required in params or context"}
        else
          do_run(file, params, worktree, context)
        end
      else
        {:error, reason} -> {:error, format_error(reason)}
      end
    end

    defp do_run(file, params, worktree, context) do
      compile_only = params[:compile_only] || false
      test_files = params[:test_files] || []

      # H11: Validate test files upfront before doing any work
      if test_files != [] do
        case validate_test_files(test_files) do
          :ok -> :ok
          {:error, reason} -> throw({:invalid_test_files, reason})
        end
      end

      ActionObservations.emit_started(__MODULE__, %{file: file, worktree: worktree})

      # First, compile the project
      compile_result = run_compile(worktree, context)

      case compile_result do
        {:ok, warnings} ->
          if compile_only do
            result = %{
              compiled: true,
              tests_passed: nil,
              test_output: nil,
              warnings: warnings,
              errors: []
            }

            ActionObservations.emit_completed(__MODULE__, %{compiled: true})
            {:ok, result}
          else
            # Run tests
            run_tests(worktree, test_files, warnings, context)
          end

        {:compile_failed, errors, warnings} ->
          result = %{
            compiled: false,
            tests_passed: nil,
            test_output: nil,
            warnings: warnings,
            errors: errors
          }

          ActionObservations.emit_failed(__MODULE__, "Compilation failed")
          {:ok, result}

        {:error, reason} ->
          ActionObservations.emit_failed(__MODULE__, reason)
          {:error, format_error(reason)}
      end
    catch
      {:invalid_test_files, reason} ->
        {:error, reason}
    end

    defp run_compile(worktree, context) do
      # Host Mix TCB after this action's envelope — never Mix.Compile.run.
      mix_params =
        %{path: worktree, warnings_as_errors: true, timeout: 120_000}
        |> maybe_put_workspace(context)

      opts =
        MixAction.timeout_opts(mix_params) ++
          [bind_committable_tree: true, resource_profile: :intensive]

      case MixAction.run_with_required_workspace(
             worktree,
             MixAction.compile_argv(%{warnings_as_errors: true}),
             mix_params,
             context || %{},
             opts
           ) do
        {:ok, result} ->
          proj = MixAction.project_shell_validation(result)
          output = Map.get(result, :stdout, "")

          if proj.passed do
            {:ok, extract_warnings(output)}
          else
            {:compile_failed, extract_errors(output), extract_warnings(output)}
          end

        {:error, reason} ->
          {:error, reason}
      end
    end

    defp run_tests(worktree, test_files, warnings, context) do
      mix_params =
        %{path: worktree, timeout: 300_000}
        |> maybe_put_workspace(context)
        |> maybe_put_test_paths(test_files)

      opts = MixAction.timeout_opts(mix_params) ++ [bind_committable_tree: true]

      case MixAction.run_with_required_workspace(
             worktree,
             test_args(test_files),
             mix_params,
             context || %{},
             opts
           ) do
        {:ok, result} ->
          proj = MixAction.project_shell_validation(result)
          output = Map.get(result, :stdout, "")

          if proj.passed do
            mapped = %{
              compiled: true,
              tests_passed: true,
              test_output: truncate(output || "", 5000),
              warnings: warnings,
              errors: []
            }

            ActionObservations.emit_completed(__MODULE__, %{
              compiled: true,
              tests_passed: true
            })

            {:ok, mapped}
          else
            mapped = %{
              compiled: true,
              tests_passed: false,
              test_output: truncate(output, 5000),
              warnings: warnings,
              errors: []
            }

            ActionObservations.emit_completed(__MODULE__, %{
              compiled: true,
              tests_passed: false
            })

            {:ok, mapped}
          end

        {:error, reason} ->
          mapped = %{
            compiled: true,
            tests_passed: false,
            test_output: inspect(reason),
            warnings: warnings,
            errors: [inspect(reason)],
            execution_failed: true
          }

          ActionObservations.emit_failed(
            __MODULE__,
            "Test execution failed: #{inspect(reason)}"
          )

          {:ok, mapped}
      end
    end

    defp test_args([]), do: ["test"]
    defp test_args(test_files), do: ["test", "--" | test_files]

    defp maybe_put_workspace(params, context) do
      case context[:workspace_id] || context["workspace_id"] do
        id when is_binary(id) and id != "" -> Map.put(params, :workspace_id, id)
        _ -> params
      end
    end

    defp maybe_put_test_paths(params, []), do: params
    defp maybe_put_test_paths(params, files), do: Map.put(params, :test_paths, files)

    # H11: Validate test file paths — reject metacharacters and non-test files
    defp validate_test_files(files) do
      shell_metacharacters = [";", "&&", "||", "|", "`", "$(", ">", "<", "\n", "\r"]

      Enum.reduce_while(files, :ok, fn file, :ok ->
        cond do
          not String.ends_with?(file, "_test.exs") ->
            {:halt, {:error, {:invalid_test_file, file, "must end with _test.exs"}}}

          String.contains?(file, "..") ->
            {:halt, {:error, {:invalid_test_file, file, "path traversal not allowed"}}}

          Enum.any?(shell_metacharacters, &String.contains?(file, &1)) ->
            {:halt, {:error, {:invalid_test_file, file, "shell metacharacters not allowed"}}}

          true ->
            {:cont, :ok}
        end
      end)
    end

    defp extract_warnings(output) do
      output
      |> String.split(~r/\r?\n/)
      |> Enum.filter(&String.contains?(&1, "warning:"))
      |> Enum.take(20)
    end

    defp extract_errors(output) do
      output
      |> String.split(~r/\r?\n/)
      |> Enum.filter(&(String.contains?(&1, "error:") or String.contains?(&1, "** (")))
      |> Enum.take(20)
    end

    defp truncate(str, max) when byte_size(str) > max do
      String.slice(str, 0, max - 3) <> "..."
    end

    defp truncate(str, _max), do: str

    defp format_error(:action_principal_authority_required),
      do: Actions.unauthorized_message(:action_principal_authority_required)

    defp format_error({:unauthorized, reason}), do: Actions.unauthorized_message(reason)
    defp format_error(reason) when is_binary(reason), do: reason
    defp format_error(reason) when is_atom(reason), do: inspect(reason)
    defp format_error(reason), do: inspect(reason)
  end

  defmodule HotLoad do
    alias Arbor.Actions.Observations, as: ActionObservations

    @moduledoc """
    Hot-load a module into the running VM with automatic rollback.

    This is a powerful action that requires an allowing trust policy and a
    module-specific capability.
    It saves the current module beam binary, compiles new source, runs a
    verification function, and rolls back if verification fails.

    ## Security

    - Requires `arbor://code/hot_load/{module}` capability
    - Requires an allowing granular trust policy
    - Cannot hot-load protected modules (security, persistence, kernel)
    - The source is validated by `Arbor.Sandbox.Code` at the `:hot_load`
      level (no OS processes, no dynamic code loading, no cluster access,
      no dynamic dispatch) before it is compiled
    - The source must define exactly the authorized `module` — one
      `defmodule`, no nested modules. This is checked statically before
      compilation and again against the modules `Code.compile_string/1`
      actually produced; on a mismatch every compiled module is evicted
      (F-007: a capability for `Foo` must not let the source redefine `Bar`)
    - `verify_fn` must be a 0-arity function on the authorized module
    - All attempts are logged to EventLog permanently

    ## Parameters

    | Name | Type | Required | Description |
    |------|------|----------|-------------|
    | `module` | string | yes | Module name to hot-load |
    | `source` | string | yes | New source code (or path to file) |
    | `verify_fn` | string | no | MFA string to call after loading (e.g., "MyModule.health_check/0") |
    | `rollback_timeout_ms` | integer | no | Auto-rollback timeout (default: 30000) |

    ## Returns

    - `loaded` - Whether the module was loaded
    - `verification_passed` - Whether verify_fn succeeded
    - `rolled_back` - Whether rollback occurred
    - `output` - Any output from compilation or verification
    """

    use Jido.Action,
      name: "code_hot_load",
      description: "Hot-load a module with automatic rollback on failure",
      category: "code",
      tags: ["code", "hot_load", "dangerous", "rollback"],
      schema: [
        module: [
          type: :string,
          required: true,
          doc: "Module name to hot-load (e.g., 'MyApp.SomeModule')"
        ],
        source: [
          type: :string,
          required: true,
          doc: "New source code string or path to source file"
        ],
        verify_fn: [
          type: :string,
          doc: "MFA to call after loading (e.g., 'MyModule.health_check/0')"
        ],
        rollback_timeout_ms: [
          type: :integer,
          default: 30_000,
          doc: "Auto-rollback timeout in milliseconds"
        ]
      ]

    alias Arbor.Actions
    alias Arbor.Common.SafeAtom

    @doc """
    Declares taint roles for Code.HotLoad parameters.

    Control parameters:
    - `module` - Which module to load is a critical control decision
    - `verify_fn` - The verification function affects what code runs
    - `source` - The source IS the code that will run in the VM; untrusted
      or hostile provenance must not reach the compiler (F-007)

    Data parameters:
    - `rollback_timeout_ms` - Numeric timeout doesn't affect security
    """
    @spec taint_roles() :: %{atom() => :control | :data}
    def taint_roles do
      %{
        module: :control,
        verify_fn: :control,
        source: :control,
        rollback_timeout_ms: :data
      }
    end

    # Modules that cannot be hot-loaded under any circumstances
    @protected_modules [
      Arbor.Persistence,
      Arbor.Persistence.EventLog,
      Arbor.Contracts
    ]

    @impl true
    @spec run(map(), map()) :: {:ok, map()} | {:error, term()}
    def run(%{module: module_str, source: source} = params, context) do
      verify_fn = params[:verify_fn]
      timeout = params[:rollback_timeout_ms] || 30_000

      ActionObservations.emit_started(__MODULE__, %{module: module_str})

      with {:ok, module} <- parse_module(module_str),
           :ok <- check_not_protected(module),
           {:ok, _principal_id} <- Actions.authorized_principal(context, __MODULE__),
           {:ok, ast} <- validate_source_safety(source),
           :ok <- check_declared_modules(ast, module),
           {:ok, original_binary} <- save_original(module),
           {:ok, compiled_modules} <- compile_source(source),
           :ok <- bind_compiled_modules(compiled_modules, module, original_binary) do
        # Load the new module
        {:ok, result} = load_module(module, verify_fn, timeout, original_binary)

        ActionObservations.emit_completed(__MODULE__, %{
          module: module_str,
          loaded: result.loaded,
          verification_passed: result.verification_passed,
          rolled_back: result.rolled_back
        })

        {:ok, result}
      else
        {:error, reason} ->
          ActionObservations.emit_failed(__MODULE__, reason)
          {:error, format_error(reason)}
      end
    end

    @doc false
    @spec authorization_resource(map()) :: {:ok, String.t()} | {:error, term()}
    def authorization_resource(params) when is_map(params) do
      module_str = Map.get(params, :module) || Map.get(params, "module")

      with {:ok, module} <- parse_module(module_str),
           :ok <- check_not_protected(module) do
        normalized_module = module |> Module.split() |> Enum.join(".")
        {:ok, "arbor://code/hot_load/#{normalized_module}"}
      end
    end

    def authorization_resource(_params), do: {:error, :invalid_hot_load_params}

    defp parse_module(module_str) when is_binary(module_str) do
      module_str =
        if String.starts_with?(module_str, "Elixir."),
          do: module_str,
          else: "Elixir.#{module_str}"

      case SafeAtom.to_existing(module_str) do
        {:ok, atom} ->
          {:ok, atom}

        {:error, _} ->
          # Module doesn't exist as an atom yet — reject it.
          # HotLoad should only load modules that already exist in the VM.
          # For truly new modules, the atom must be created through compilation first.
          {:error, {:unknown_module, module_str}}
      end
    end

    defp parse_module(_module_str), do: {:error, :invalid_module}

    defp check_not_protected(module) do
      if module in @protected_modules or Arbor.Security.protected_runtime_module?(module) do
        {:error, {:protected_module, module}}
      else
        :ok
      end
    end

    defp save_original(module) do
      case :code.get_object_code(module) do
        {^module, binary, _filename} ->
          {:ok, binary}

        :error ->
          # Module doesn't exist yet - that's okay for new modules
          {:ok, nil}
      end
    end

    # F-007: hot-loaded source is validated at the :hot_load level — :limited
    # minus OS exec, dynamic code loading, cluster access and dynamic dispatch.
    defp validate_source_safety(source) do
      case Code.string_to_quoted(source) do
        {:ok, ast} ->
          case Arbor.Sandbox.Code.validate(ast, :hot_load) do
            :ok -> {:ok, ast}
            {:error, _} = error -> error
          end

        {:error, {_meta, message, _token}} ->
          {:error, {:parse_error, message}}
      end
    end

    # F-007: the source must declare exactly one module, by literal name, and
    # it must be the authorized module. This runs BEFORE compilation so a
    # protected or unauthorized module is never redefined even momentarily.
    # `bind_compiled_modules/3` re-checks against what the compiler produced.
    defp check_declared_modules(ast, module) do
      declared = declared_modules(ast)

      cond do
        declared == [module] ->
          :ok

        Enum.any?(declared, &(&1 == :__dynamic__)) ->
          {:error,
           {:module_mismatch,
            authorized: module, declared: declared, reason: :dynamic_module_name}}

        true ->
          {:error, {:module_mismatch, authorized: module, declared: declared}}
      end
    end

    defp declared_modules(ast) do
      {_, declared} =
        Macro.prewalk(ast, [], fn
          {:defmodule, _, [name_ast | _]} = node, acc ->
            {node, [resolve_declared_name(name_ast) | acc]}

          node, acc ->
            {node, acc}
        end)

      Enum.reverse(declared)
    end

    defp resolve_declared_name({:__aliases__, _, parts}) when is_list(parts) do
      if Enum.all?(parts, &is_atom/1), do: Module.concat(parts), else: :__dynamic__
    end

    defp resolve_declared_name(name) when is_atom(name) and not is_nil(name), do: name
    defp resolve_declared_name(_), do: :__dynamic__

    defp compile_source(source) do
      # Source is always treated as a source string, never a file path.
      # Reading arbitrary files is a path traversal risk — the caller
      # should read the file and pass the content as a string.
      source_code = source

      try do
        # credo:disable-for-next-line Credo.Check.Security.UnsafeCodeEval
        case Code.compile_string(source_code) do
          [] -> {:error, :no_module_compiled}
          compiled -> {:ok, Enum.map(compiled, &elem(&1, 0))}
        end
      rescue
        e ->
          {:error, {:compile_error, Exception.message(e)}}
      end
    end

    # F-007: `Code.compile_string/1` has already loaded every module the source
    # defined. The capability and the protected-module check are bound to
    # `module` only, so the compiled set must be exactly `[module]`. Anything
    # else is evicted (original restored from the code path when available,
    # otherwise purged + deleted) and the call is refused.
    defp bind_compiled_modules([module], module, _original_binary) do
      check_not_protected(module)
    end

    defp bind_compiled_modules(compiled, module, original_binary) do
      Enum.each(compiled, fn
        ^module -> restore_original(module, original_binary)
        other -> evict_module(other)
      end)

      {:error, {:module_mismatch, authorized: module, compiled: compiled}}
    end

    defp evict_module(module) do
      case :code.get_object_code(module) do
        {^module, binary, filename} ->
          # Pre-existing module with a .beam on the code path — put it back.
          :code.load_binary(module, filename, binary)

        :error ->
          :code.purge(module)
          :code.delete(module)
      end

      :ok
    end

    defp load_module(module, verify_fn, timeout, original_binary) do
      # The module is already loaded by Code.compile_string
      # Now run verification if provided
      if verify_fn do
        task =
          Task.async(fn ->
            run_verification(module, verify_fn)
          end)

        case Task.yield(task, timeout) || Task.shutdown(task) do
          {:ok, :ok} ->
            {:ok,
             %{
               loaded: true,
               verification_passed: true,
               rolled_back: false,
               output: "Module loaded and verified"
             }}

          {:ok, {:error, reason}} ->
            # Verification failed, rollback
            restore_original(module, original_binary)

            {:ok,
             %{
               loaded: true,
               verification_passed: false,
               rolled_back: true,
               output: "Verification failed: #{inspect(reason)}"
             }}

          nil ->
            # Timeout, rollback
            restore_original(module, original_binary)

            {:ok,
             %{
               loaded: true,
               verification_passed: false,
               rolled_back: true,
               output: "Verification timed out after #{timeout}ms"
             }}
        end
      else
        {:ok,
         %{
           loaded: true,
           verification_passed: nil,
           rolled_back: false,
           output: "Module loaded (no verification)"
         }}
      end
    end

    # F-007: the verification function may only live on the authorized module.
    # Without this, `verify_fn` was an "apply any 0-arity function on any
    # module" primitive behind a capability for an unrelated module.
    defp run_verification(module, verify_fn_str) do
      with {:ok, {m, f, a}} <- parse_mfa(verify_fn_str),
           :ok <- check_verify_module(m, module) do
        try do
          m |> apply(f, a) |> interpret_verification_result()
        rescue
          e -> {:error, Exception.message(e)}
        end
      end
    end

    defp check_verify_module(module, module), do: :ok

    defp check_verify_module(other, module) do
      {:error,
       "Verification function must be on the authorized module #{inspect(module)}, " <>
         "got #{inspect(other)}"}
    end

    defp interpret_verification_result(false), do: {:error, :verification_returned_false}
    defp interpret_verification_result({:error, reason}), do: {:error, reason}
    defp interpret_verification_result(_), do: :ok

    defp parse_mfa(mfa_str) do
      # Parse "Module.function/arity" format
      with [_, module_str, func_str, arity_str] <-
             Regex.run(~r/^(.+)\.([^.\/]+)\/(\d+)$/, mfa_str),
           {:ok, module} <- resolve_module_atom(module_str, mfa_str),
           {:ok, func} <- resolve_func_atom(func_str, mfa_str),
           :ok <- validate_arity(arity_str) do
        {:ok, {module, func, []}}
      else
        nil -> {:error, "Invalid MFA format. Use 'Module.function/0'"}
        {:error, _} = error -> error
      end
    end

    defp resolve_module_atom(str, mfa_str) do
      fqn = if String.starts_with?(str, "Elixir."), do: str, else: "Elixir.#{str}"

      case SafeAtom.to_existing(fqn) do
        {:ok, _} = ok -> ok
        {:error, _} -> {:error, "Unknown module or function: #{mfa_str}"}
      end
    end

    defp resolve_func_atom(str, mfa_str) do
      case SafeAtom.to_existing(str) do
        {:ok, _} = ok -> ok
        {:error, _} -> {:error, "Unknown module or function: #{mfa_str}"}
      end
    end

    defp validate_arity(arity_str) do
      if String.to_integer(arity_str) == 0,
        do: :ok,
        else: {:error, "Verification function must have arity 0"}
    end

    defp restore_original(module, nil) do
      # Module didn't exist before, purge it
      :code.purge(module)
      :code.delete(module)
      :ok
    end

    defp restore_original(module, binary) do
      # Restore the original binary
      case :code.load_binary(module, ~c"#{module}", binary) do
        {:module, ^module} -> :ok
        {:error, reason} -> {:error, {:rollback_failed, reason}}
      end
    end

    defp format_error({:protected_module, module}) do
      "Cannot hot-load protected module: #{inspect(module)}"
    end

    defp format_error(:action_principal_authority_required),
      do: Actions.unauthorized_message(:action_principal_authority_required)

    defp format_error({:compile_error, msg}), do: "Compilation error: #{msg}"
    defp format_error({:parse_error, msg}), do: "Compilation error: #{msg}"

    defp format_error({:module_mismatch, details}) do
      authorized = Keyword.fetch!(details, :authorized)
      found = Keyword.get(details, :compiled) || Keyword.get(details, :declared)

      "Hot-load refused (module_mismatch): source must define exactly " <>
        "#{inspect(authorized)}, but it defines #{inspect(found)}"
    end

    defp format_error({:code_violations, violations}) do
      summary = Enum.map_join(violations, "; ", & &1.description)
      "Hot-load refused (code_violations): #{summary}"
    end

    defp format_error(reason), do: "Hot-load failed: #{inspect(reason)}"
  end
end
