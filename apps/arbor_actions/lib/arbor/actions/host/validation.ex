defmodule Arbor.Actions.Host.Validation do
  @moduledoc "Product Validation operations owned by the Actions host."

  alias Arbor.Actions.Coding.Workspace
  alias Arbor.Actions.Coding.WorkspaceLeaseRegistry
  alias Arbor.Actions.Coding.CodingResourceInventory
  alias Arbor.Actions.Coding.DependencyBaselineAdmission
  alias Arbor.Actions.Coding.ToolchainIdentityCore
  alias Arbor.Actions.Coding.ValidationRuntimeAdmissionCore
  alias Arbor.Actions.Config

  @doc "Return a bounded, read-only coding resource inventory for reconciliation."
  @spec coding_resource_inventory(keyword()) :: {:ok, map()} | {:error, term()}
  def coding_resource_inventory(opts \\ [])

  def coding_resource_inventory(opts) when is_list(opts) do
    if Keyword.keyword?(opts) and
         Enum.all?(Keyword.keys(opts), &(&1 in [:task_id, :principal_id, :max_items])) do
      CodingResourceInventory.snapshot(opts)
    else
      {:error, :invalid_coding_resource_inventory_options}
    end
  end

  def coding_resource_inventory(_opts),
    do: {:error, :invalid_coding_resource_inventory_options}

  @doc """
  Admit an operator security-regression review attestation for verification.

  Unused originals are returned. Claimed capacity-authorized leaves mint or
  reuse one successor. Admission may target a retained inactive workspace via
  exact `task_id` plus `principal_id`; opaque attestation and workspace ids are
  not authority. `proof` is `nil` or a closed host-archive map; a caller
  capacity boolean is never accepted.
  """
  @spec admit_security_regression_operator_attestation(String.t(), map() | nil, keyword()) ::
          {:ok, map()} | {:error, term()}
  def admit_security_regression_operator_attestation(attestation_id, proof, opts \\ [])

  def admit_security_regression_operator_attestation(attestation_id, proof, opts)
      when is_binary(attestation_id) and (is_map(proof) or is_nil(proof)) and is_list(opts) do
    WorkspaceLeaseRegistry.admit_security_regression_operator_attestation(
      attestation_id,
      proof,
      opts
    )
  end

  def admit_security_regression_operator_attestation(_attestation_id, _proof, _opts),
    do: {:error, :invalid_capacity_retry_proof}

  @doc """
  Point-in-time Linux dependency-baseline admission for a coding plan base_ref.

  Resolves `base_ref` with the same workspace resolver used by acquisition,
  then compares the exact commit's `mix.lock` through the same admission
  implementation as `coding_dependency_baseline_check`. Does not acquire a
  workspace and does not emit action lifecycle signals. Dispatch still reruns
  the post-acquisition action as the authoritative defense-in-depth gate.
  """
  @spec coding_dependency_baseline_admission(String.t(), String.t()) ::
          {:ok, %{required(String.t()) => true}}
          | {:error,
             :digest_mismatch
             | :baseline_unavailable
             | :mix_lock_unreadable_at_base_commit
             | :base_ref_unresolvable}
  def coding_dependency_baseline_admission(repo_path, base_ref)
      when is_binary(repo_path) and is_binary(base_ref) do
    try do
      with {:ok, repo_root} <- Workspace.resolve_repo_root(repo_path),
           {:ok, base_commit} <- Workspace.resolve_base_ref(repo_root, base_ref) do
        case DependencyBaselineAdmission.admit(repo_root, base_commit) do
          {:ok, %{"matched" => true} = result} when map_size(result) == 1 ->
            {:ok, result}

          {:error, {:dependency_baseline_admission_failed, reason}}
          when reason in [
                 :digest_mismatch,
                 :baseline_unavailable,
                 :mix_lock_unreadable_at_base_commit
               ] ->
            {:error, reason}

          _other ->
            {:error, :baseline_unavailable}
        end
      else
        {:error, _reason} ->
          {:error, :base_ref_unresolvable}
      end
    rescue
      _exception -> {:error, :baseline_unavailable}
    catch
      _kind, _reason -> {:error, :baseline_unavailable}
    end
  end

  def coding_dependency_baseline_admission(_repo_path, _base_ref),
    do: {:error, :base_ref_unresolvable}

  @doc """
  Point-in-time validation-runtime admission for live coding readiness.

  Calls the public `Arbor.Shell` facade (`validation_runtime_status/0` and,
  when pinned, `validation_runtime_readiness_probe/0`) and returns a
  JSON-clean envelope. Mix.lock comparison remains
  `coding_dependency_baseline_admission/2`. Never includes image digests or
  host paths.
  """
  @spec coding_validation_runtime_admission() ::
          {:ok, %{required(String.t()) => String.t()}} | {:error, :malformed}
  def coding_validation_runtime_admission do
    with {:ok, module} <- Config.validation_runtime_module(),
         status when is_map(status) <- module.validation_runtime_status(),
         probe <- maybe_validation_runtime_probe(module, status) do
      ValidationRuntimeAdmissionCore.observe(status, probe, validation_runtime_host_os())
    else
      _other -> {:error, :malformed}
    end
  rescue
    _exception -> {:error, :malformed}
  catch
    _kind, _reason -> {:error, :malformed}
  end

  @doc "Return the bounded identity of the reviewed Mix and loaded BEAM toolchain."
  @spec coding_toolchain_identity() ::
          {:ok, %{required(String.t()) => term()}}
          | {:error,
             :mix_wrapper_unavailable | :runtime_roots_unavailable | :invalid_toolchain_identity}
  def coding_toolchain_identity do
    with {:ok, wrapper_path} <- observe_mix_wrapper(),
         {:ok, runtime_roots} <- observe_runtime_roots(),
         {:ok, {platform, architecture}} <- observe_platform(),
         {:ok, otp_release} <- observe_otp_release(),
         {:ok, elixir_version} <- observe_elixir_version(),
         {:ok, identity} <-
           ToolchainIdentityCore.new(%{
             "schema_version" => ToolchainIdentityCore.schema_version(),
             "platform" => platform,
             "architecture" => architecture,
             "otp_release" => otp_release,
             "elixir_version" => elixir_version,
             "mix_wrapper_path" => wrapper_path,
             "runtime_roots" => runtime_roots
           }) do
      {:ok, identity}
    else
      {:error, reason}
      when reason in [
             :mix_wrapper_unavailable,
             :runtime_roots_unavailable,
             :invalid_toolchain_identity
           ] ->
        {:error, reason}

      _ ->
        {:error, :invalid_toolchain_identity}
    end
  end

  @doc "SHA-256 digest of the reviewed Mix wrapper bytes. Never returns a path."
  @spec coding_mix_wrapper_digest() ::
          {:ok, String.t()} | {:error, :mix_wrapper_unavailable | :invalid_toolchain_identity}
  def coding_mix_wrapper_digest do
    with {:ok, wrapper_path} <- observe_mix_wrapper(),
         {:ok, digest} <- hash_mix_wrapper(wrapper_path) do
      {:ok, digest}
    else
      {:error, :mix_wrapper_unavailable} = error -> error
      _ -> {:error, :invalid_toolchain_identity}
    end
  end

  @doc "Pinned Linux mix.lock digest from the public Shell facade."
  @spec coding_dependency_baseline_digest() ::
          {:ok, String.t()} | {:error, :baseline_unavailable}
  def coding_dependency_baseline_digest do
    case Arbor.Shell.linux_dependency_baseline_mix_lock_digest() do
      {:ok, digest} when is_binary(digest) ->
        if Regex.match?(~r/\A[0-9a-f]{64}\z/, digest),
          do: {:ok, digest},
          else: {:error, :baseline_unavailable}

      _other ->
        {:error, :baseline_unavailable}
    end
  rescue
    _ -> {:error, :baseline_unavailable}
  catch
    _, _ -> {:error, :baseline_unavailable}
  end

  defp hash_mix_wrapper(path) when is_binary(path) do
    max_bytes = 1_048_576

    with {:ok, %File.Stat{type: :regular, size: size}} <- File.lstat(path),
         true <- is_integer(size) and size > 0 and size <= max_bytes,
         {:ok, content} <- File.read(path),
         true <- byte_size(content) == size do
      {:ok, :crypto.hash(:sha256, content) |> Base.encode16(case: :lower)}
    else
      _ -> {:error, :mix_wrapper_unavailable}
    end
  rescue
    _ -> {:error, :mix_wrapper_unavailable}
  catch
    _, _ -> {:error, :mix_wrapper_unavailable}
  end

  defp maybe_validation_runtime_probe(module, %{"state" => state})
       when state in ["pinned", "available"] do
    module.validation_runtime_readiness_probe()
  end

  defp maybe_validation_runtime_probe(_module, _status), do: :skipped

  defp validation_runtime_host_os do
    case :os.type() do
      {:unix, :linux} -> "linux"
      {:unix, :darwin} -> "macos"
      _other -> "unknown"
    end
  end

  defp observe_mix_wrapper do
    try do
      case Arbor.Actions.Mix.resolve_mix_wrapper() do
        {:ok, path} when is_binary(path) -> {:ok, path}
        {:error, _reason} -> {:error, :mix_wrapper_unavailable}
        _other -> {:error, :invalid_toolchain_identity}
      end
    rescue
      _ -> {:error, :mix_wrapper_unavailable}
    catch
      _, _ -> {:error, :mix_wrapper_unavailable}
    end
  end

  defp observe_runtime_roots do
    try do
      case Arbor.Actions.Mix.runtime_roots() do
        {:ok, %{erlang_root: erlang_root, elixir_root: elixir_root} = roots}
        when map_size(roots) == 2 and is_binary(erlang_root) and is_binary(elixir_root) ->
          {:ok,
           %{
             "erlang_root" => erlang_root,
             "elixir_root" => elixir_root
           }}

        {:error, _reason} ->
          {:error, :runtime_roots_unavailable}

        _other ->
          {:error, :invalid_toolchain_identity}
      end
    rescue
      _ -> {:error, :runtime_roots_unavailable}
    catch
      _, _ -> {:error, :runtime_roots_unavailable}
    end
  end

  defp observe_platform do
    try do
      case {:os.type(), :erlang.system_info(:system_architecture)} do
        {{platform, name}, architecture}
        when is_atom(platform) and is_atom(name) and is_list(architecture) ->
          {:ok,
           {Atom.to_string(platform) <> ":" <> Atom.to_string(name), List.to_string(architecture)}}

        _other ->
          {:error, :invalid_toolchain_identity}
      end
    rescue
      _ -> {:error, :invalid_toolchain_identity}
    catch
      _, _ -> {:error, :invalid_toolchain_identity}
    end
  end

  defp observe_otp_release do
    try do
      case :erlang.system_info(:otp_release) do
        release when is_list(release) -> {:ok, List.to_string(release)}
        _other -> {:error, :invalid_toolchain_identity}
      end
    rescue
      _ -> {:error, :invalid_toolchain_identity}
    catch
      _, _ -> {:error, :invalid_toolchain_identity}
    end
  end

  defp observe_elixir_version do
    try do
      case System.version() do
        version when is_binary(version) -> {:ok, version}
        _other -> {:error, :invalid_toolchain_identity}
      end
    rescue
      _ -> {:error, :invalid_toolchain_identity}
    catch
      _, _ -> {:error, :invalid_toolchain_identity}
    end
  end

  @doc """
  Reviewed hard maximum for a security-regression per-revision Mix child timeout
  in milliseconds.

  Bound to the intensive Shell spawn-capable ceiling. Coding-plan profiles bind
  plan wall-clock against this Actions-owned value when compiling `param.timeout`.
  """
  @spec security_regression_maximum_timeout_ms() :: pos_integer()
  def security_regression_maximum_timeout_ms do
    Arbor.Actions.Coding.SecurityRegression.Core.maximum_timeout()
  end

  @doc """
  Reviewed hard maximum for the security-regression whole-validation stage budget
  in milliseconds.

  Derived as exactly two sequential intensive child ceilings (candidate then base).
  Coding-plan profiles bind plan wall-clock against this Actions-owned value when
  compiling `param.stage_timeout`; callers must not import
  `Arbor.Actions.Coding.SecurityRegression.Core` directly or restate the product.
  """
  @spec security_regression_maximum_stage_timeout_ms() :: pos_integer()
  def security_regression_maximum_stage_timeout_ms do
    Arbor.Actions.Coding.SecurityRegression.Core.maximum_stage_timeout()
  end

  @doc """
  Reviewed hard maximum for a contract-change per-child Mix timeout in
  milliseconds.

  Bound to the intensive Shell spawn-capable ceiling. Coding-plan profiles bind
  plan wall-clock against this Actions-owned value when compiling `param.timeout`.
  """
  @spec contract_change_maximum_timeout_ms() :: pos_integer()
  def contract_change_maximum_timeout_ms do
    Arbor.Actions.Coding.ContractChange.Core.maximum_timeout()
  end

  @doc """
  Reviewed hard maximum for the contract-change whole-validation stage budget
  in milliseconds.

  Derived as exactly two sequential intensive child ceilings (preflight then
  exact-file contract tests). Coding-plan profiles bind plan wall-clock against
  this Actions-owned value when compiling `param.stage_timeout`; callers must
  not import `Arbor.Actions.Coding.ContractChange.Core` directly or restate the
  product.
  """
  @spec contract_change_maximum_stage_timeout_ms() :: pos_integer()
  def contract_change_maximum_stage_timeout_ms do
    Arbor.Actions.Coding.ContractChange.Core.maximum_stage_timeout()
  end
end
