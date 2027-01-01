defmodule Arbor.Scheduler.Startup do
  @moduledoc false

  alias Arbor.Scheduler.Config
  alias Arbor.Scheduler.RunLease.JournalOwner

  @anchor {__MODULE__, :startup_contract}
  @schema :arbor_scheduler_startup_contract_v1
  @max_modules 256
  @max_beam_bytes 16 * 1024 * 1024

  # A sampled compatibility record, not continuous code attestation or authority.
  # The descriptor is captured once by Application.start and retained in its
  # existing child spec across rest_for_one restarts. It contains no credentials.
  def prepare do
    with :ok <- Config.validate_startup(),
         {:ok, spec} <- Config.host_spec(),
         {:ok, code_digest} <- code_digest() do
      {:ok,
       %{
         version: 1,
         profile: effective_profile(),
         policy_digest: digest(spec),
         code_digest: code_digest
       }}
    end
  end

  def open(descriptor) do
    Arbor.Custody.open_process_private_state(@anchor, @schema, descriptor, &valid_descriptor?/1)
  end

  def fetch do
    case Arbor.Custody.fetch_process_private_state(@anchor, @schema, &valid_descriptor?/1) do
      {:ok, descriptor} -> {:ok, descriptor}
      _ -> {:error, :scheduler_runtime_contract_unavailable}
    end
  end

  def validate_running do
    with {:ok, expected} <- prepare(),
         {:ok, owner} <- journal_owner(),
         {:ok, observed} <-
           Arbor.Custody.authenticated_call(owner, :scheduler_startup_contract_v1),
         true <- valid_descriptor?(observed) and observed == expected,
         {:ok, ^owner} <- journal_owner() do
      {:ok, owner}
    else
      false -> {:error, :scheduler_runtime_contract_mismatch}
      _ -> {:error, :scheduler_runtime_contract_unavailable}
    end
  rescue
    _ -> {:error, :scheduler_runtime_contract_unavailable}
  catch
    _, _ -> {:error, :scheduler_runtime_contract_unavailable}
  end

  defp journal_owner do
    Arbor.Custody.supervised_registered_child_pid(:arbor_scheduler, [JournalOwner], JournalOwner)
  end

  defp effective_profile do
    if Application.get_env(:arbor_scheduler, :start_children, true), do: :full, else: :passive
  end

  defp valid_descriptor?(
         %{
           version: 1,
           profile: profile,
           policy_digest: policy_digest,
           code_digest: code_digest
         } = descriptor
       )
       when map_size(descriptor) == 4 and profile in [:full, :passive] and
              is_binary(policy_digest) and byte_size(policy_digest) == 32 and
              is_binary(code_digest) and byte_size(code_digest) == 32,
       do: true

  defp valid_descriptor?(_), do: false

  defp code_digest do
    case Application.spec(:arbor_scheduler, :modules) do
      modules when is_list(modules) and length(modules) in 1..@max_modules ->
        if Enum.all?(modules, &is_atom/1) and length(Enum.uniq(modules)) == length(modules) do
          modules
          |> Enum.sort()
          |> Enum.reduce_while({:ok, []}, fn module, {:ok, identities} ->
            case module_identity(module) do
              {:ok, identity} -> {:cont, {:ok, [identity | identities]}}
              error -> {:halt, error}
            end
          end)
          |> case do
            {:ok, identities} -> {:ok, digest(identities)}
            error -> error
          end
        else
          {:error, :scheduler_code_identity_unavailable}
        end

      _ ->
        {:error, :scheduler_code_identity_unavailable}
    end
  end

  defp module_identity(module) do
    before = loaded_identity(module)

    with {^module, bytes, _path} <- :code.get_object_code(module),
         true <- byte_size(bytes) <= @max_beam_bytes,
         {:ok, {^module, md5}} <- :beam_lib.md5(bytes),
         true <- before in [:unloaded, {:loaded, md5}],
         true <- loaded_identity(module) == before,
         {^module, ^bytes, _path} <- :code.get_object_code(module) do
      {:ok, {module, :crypto.hash(:sha256, bytes), md5}}
    else
      _ -> {:error, :scheduler_code_identity_unavailable}
    end
  rescue
    _ -> {:error, :scheduler_code_identity_unavailable}
  end

  # The VM BIF does not autoload a module if it disappears after is_loaded.
  # Calling module.module_info/1 here would introduce that loading race.
  defp loaded_identity(module) do
    case :code.is_loaded(module) do
      false -> :unloaded
      {:file, _path} -> {:loaded, :erlang.get_module_info(module, :md5)}
    end
  rescue
    _ -> :transition
  end

  defp digest(value), do: :crypto.hash(:sha256, :erlang.term_to_binary(value, [:deterministic]))
end
