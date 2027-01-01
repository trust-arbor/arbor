defmodule Arbor.Scheduler.Test.Execution do
  @moduledoc false

  @behaviour Arbor.Scheduler.Contracts.Execution

  @impl true
  def run_file_as(_path, _principal, _credential, _opts),
    do: {:error, :scheduler_fixture_execution_unavailable}

  def result(status), do: {__MODULE__, status}

  @impl true
  def classify_run_result({__MODULE__, :success}), do: {:ok, :success}

  def classify_run_result({__MODULE__, status})
      when status in [:partial_success, :retry, :fail, :skipped],
      do: {:error, {:pipeline_outcome, status}}

  def classify_run_result(_result), do: {:error, :invalid_run_result}
end
