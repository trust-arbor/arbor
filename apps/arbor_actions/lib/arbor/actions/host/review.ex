defmodule Arbor.Actions.Host.Review do
  @moduledoc "Product Review operations owned by the Actions host."

  alias Arbor.Actions.Coding.DesignCheckpoint

  @reviewed_pipelines %{
    "code_review_council" => "priv/pipelines/code-review-council.dot"
  }

  @type reviewed_pipeline :: %{
          id: String.t(),
          source_id: String.t(),
          path: String.t(),
          source: String.t()
        }

  @doc """
  Fetch an exact reviewed pipeline artifact owned by `arbor_actions`.

  The lookup is intentionally allowlisted: callers cannot select an arbitrary
  path or source. The returned `source_id` is stable across releases, while
  `path` is the package-local runtime location and `source` is the exact DOT
  bytes to bind into an execution manifest.
  """
  @spec reviewed_pipeline(String.t()) :: {:ok, reviewed_pipeline()} | {:error, term()}
  def reviewed_pipeline(id) when is_binary(id) do
    case Map.fetch(@reviewed_pipelines, id) do
      {:ok, relative_path} ->
        path = Application.app_dir(:arbor_actions, relative_path)

        case File.read(path) do
          {:ok, source} ->
            {:ok,
             %{
               id: id,
               source_id: "arbor_actions:#{relative_path}",
               path: path,
               source: source
             }}

          {:error, reason} ->
            {:error, {:reviewed_pipeline_unavailable, id, reason}}
        end

      :error ->
        {:error, {:unknown_reviewed_pipeline, id}}
    end
  end

  def reviewed_pipeline(_id), do: {:error, :invalid_reviewed_pipeline_id}

  @doc "Return the maximum admitted UTF-8 byte size for a coding design checkpoint."
  @spec coding_design_max_bytes() :: pos_integer()
  def coding_design_max_bytes, do: DesignCheckpoint.max_design_bytes()

  @doc "Return the maximum admitted UTF-8 byte size for a design-checkpoint task."
  @spec coding_design_checkpoint_max_task_bytes() :: pos_integer()
  def coding_design_checkpoint_max_task_bytes, do: DesignCheckpoint.max_task_bytes()

  @doc """
  Reviewed hard maximum for coding design-checkpoint Open timeout (ms).

  Orchestrator compiler + semantic preflight bind/pin `param.timeout` to this
  value. Plan `coding_budget.interaction_wait_ms` remains stage capacity and may
  be larger; ExecHandler still clamps via timeout_budget.
  """
  @spec coding_design_checkpoint_max_timeout_ms() :: pos_integer()
  def coding_design_checkpoint_max_timeout_ms, do: DesignCheckpoint.max_timeout_ms()
end
