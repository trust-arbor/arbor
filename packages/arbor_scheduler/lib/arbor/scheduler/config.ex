defmodule Arbor.Scheduler.Config do
  @moduledoc false

  require Arbor.Scheduler.HostSpec

  @host_spec Application.compile_env(:arbor_scheduler, :host_spec)
  @host_spec_result Arbor.Scheduler.HostSpec.validate(@host_spec)

  def host_spec, do: @host_spec_result

  case @host_spec_result do
    {:ok, spec} ->
      def host_spec!, do: unquote(Macro.escape(spec))

    {:error, _reason} ->
      def host_spec!, do: raise(ArgumentError, "scheduler host_spec is not configured or invalid")
  end

  def identity(key), do: host_spec!() |> Map.fetch!(:identity) |> Map.fetch!(key)
  def resource(key), do: host_spec!() |> Map.fetch!(:resources) |> Map.fetch!(key)
  def run_identity(key), do: host_spec!() |> Map.fetch!(:run_identity) |> Map.fetch!(key)
  def owned_run_id_prefix, do: Map.fetch!(host_spec!(), :owned_run_id_prefix)
  def routine_ids, do: host_spec!() |> Map.fetch!(:routines) |> Map.keys() |> Enum.sort()

  def routine_definition(id) do
    with {:ok, spec} <- host_spec(),
         {:ok, definition} <- Map.fetch(spec.routines, id) do
      {:ok, definition}
    else
      :error -> {:error, :unknown_routine}
      {:error, _reason} = error -> error
    end
  end

  def orchestrator,
    do: Application.get_env(:arbor_scheduler, :orchestrator_module)

  def validate_startup do
    with {:ok, _spec} <- host_spec() do
      provider = orchestrator()

      if is_atom(provider) and not is_nil(provider) and Code.ensure_loaded?(provider) and
           function_exported?(provider, :run_file_as, 4) and
           function_exported?(provider, :classify_run_result, 1) do
        :ok
      else
        {:error, {:invalid_scheduler_execution_provider, :orchestrator_module}}
      end
    end
  end

  def oban_name, do: Application.get_env(:arbor_scheduler, :oban_name, Oban)

  def repo do
    case Oban.config(oban_name()) do
      %{repo: repo, prefix: prefix} when prefix in [nil, false, "public"] -> repo
      _ -> raise ArgumentError, "owned routines require the default Oban SQL schema"
    end
  end

  def routine_logs_root do
    case Application.get_env(:arbor_scheduler, :routine_logs_root) do
      path when is_binary(path) and byte_size(path) > 0 -> path
      _ -> raise ArgumentError, "scheduler routine_logs_root is not configured"
    end
  end

  def routine_pipeline(id) do
    case Application.get_env(:arbor_scheduler, :routine_pipeline_paths) do
      paths when is_map(paths) ->
        case Map.fetch(paths, id) do
          {:ok, path} when is_binary(path) and byte_size(path) > 0 -> {:ok, path}
          _ -> {:error, :routine_pipeline_not_configured}
        end

      _ ->
        {:error, :routine_pipeline_not_configured}
    end
  end
end
