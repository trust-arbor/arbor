defmodule Arbor.Scheduler.RoutineCatalog do
  @moduledoc false

  alias Arbor.Scheduler.{CapsFile, Config, PipelinePaths}
  alias Arbor.Scheduler.Cores.RoutineCore

  # Only programs fixed in the compiled host catalogue are eligible. A signed
  # manifest still has to satisfy every graph, path, argument and grant check.
  def load(routine_id) do
    with {:ok, definition} <- Config.routine_definition(routine_id),
         {:ok, pipeline} <- Config.routine_pipeline(routine_id),
         {:ok, paths} <- PipelinePaths.resolve_pipeline(pipeline),
         {:ok, attestation} <- CapsFile.load(paths.caps_path),
         true <-
           attestation.pipeline_root == paths.root_id and
             attestation.pipeline_path == paths.relative_path,
         true <- definition.graph_hash == attestation.graph_hash,
         {:ok, actual_hash} <- PipelinePaths.hash_file(paths.path),
         true <- actual_hash == definition.graph_hash,
         true <- CapsFile.initial_args_match?(attestation.initial_args, definition.initial_args),
         {:ok, workdir} <- PipelinePaths.resolve_workdir(attestation.workdir),
         true <- workdir == attestation.workdir,
         true <-
           byte_size(workdir) <= 2048 and Regex.match?(~r/\A\/[A-Za-z0-9_\/.\-]+\z/, workdir),
         expected = resources(routine_id, workdir),
         true <- exact_capabilities?(attestation.capabilities, expected) do
      {:ok,
       %{
         paths: paths,
         attestation: attestation,
         resources: expected,
         digest: RoutineCore.digest(CapsFile.signing_payload(attestation))
       }}
    else
      {:error, _} = error -> error
      _ -> {:error, :routine_manifest_mismatch}
    end
  end

  def resources(routine_id, workdir) do
    definition = definition!(routine_id)

    directories =
      Enum.map(definition.resource_directories, fn {operation, segments} ->
        file_uri(operation, Path.join([workdir | segments]) <> "/**")
      end)

    [lobby_uri(), definition.action_resource | directories]
  end

  def file_uri(operation, path) do
    if String.ends_with?(path, "/**") do
      file_uri(operation, String.trim_trailing(path, "/**")) <> "/**"
    else
      prefix = Config.resource(:file_operations) |> Map.fetch!(operation)
      Arbor.Security.authorization_resource_uri(prefix, file_path: path)
    end
  end

  def action_uri(routine_id), do: Map.fetch!(definition!(routine_id), :action_resource)
  def lobby_uri, do: Config.resource(:invocation)

  defp definition!(routine_id) do
    case Config.routine_definition(routine_id) do
      {:ok, definition} -> definition
      {:error, _reason} -> raise ArgumentError, "scheduler routine is not configured or invalid"
    end
  end

  defp exact_capabilities?(caps, expected) do
    # RunIdentity adds the lobby itself; a manifest may repeat that exact lobby.
    actual = Enum.map(caps, & &1.resource_uri)

    Enum.all?(caps, &(&1.constraints == %{})) and
      length(actual) == length(Enum.uniq(actual)) and
      Enum.sort(Enum.uniq([lobby_uri() | actual])) == Enum.sort(expected)
  end
end
