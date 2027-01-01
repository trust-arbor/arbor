defmodule Arbor.Scheduler.Host.Application do
  @moduledoc false

  use Application

  alias Arbor.Scheduler.Host.StartPolicy

  @impl true
  def start(_start_type, _args) do
    with {:ok, restart_type} <- configured_restart_type(),
         {:ok, newly_started} <- Application.ensure_all_started(:arbor_scheduler, restart_type) do
      case start_host(restart_type) do
        {:ok, _supervisor} = started ->
          started

        error ->
          rollback(newly_started)
          error
      end
    end
  end

  defp start_host(restart_type) do
    with :ok <- verify_restart_type(restart_type) do
      Supervisor.start_link([], strategy: :one_for_one, name: Arbor.Scheduler.Host.Supervisor)
    end
  rescue
    _ -> {:error, :scheduler_host_start_failed}
  catch
    _, _ -> {:error, :scheduler_host_start_failed}
  end

  defp configured_restart_type do
    case Application.fetch_env(:arbor_scheduler_host, :core_restart_type) do
      {:ok, restart_type} when restart_type in [:permanent, :transient, :temporary] ->
        {:ok, restart_type}

      _ ->
        {:error, {:invalid_scheduler_core_restart_type, :core_restart_type}}
    end
  end

  defp verify_restart_type(expected) do
    # Pinned OTP exposes actual start policy here. A :started entry alone is
    # not liveness evidence; validate_running has just checked the exact live
    # custody-owned Core child and its sampled code/data/profile descriptor.
    with {:ok, owner} <- Arbor.Scheduler.validate_running(),
         started when is_list(started) <- :application_controller.info()[:started],
         true <- StartPolicy.compatible?(started, expected),
         {:ok, ^owner} <- Arbor.Scheduler.validate_running() do
      :ok
    else
      _ -> {:error, :scheduler_core_restart_type_mismatch}
    end
  rescue
    _ -> {:error, :scheduler_core_restart_type_unavailable}
  end

  defp rollback(newly_started) do
    # Ordinary Host stop deliberately leaves Core running. Only a failed
    # startup rolls back applications newly started by that same attempt.
    newly_started |> Enum.reverse() |> Enum.each(&Application.stop/1)
  end
end
