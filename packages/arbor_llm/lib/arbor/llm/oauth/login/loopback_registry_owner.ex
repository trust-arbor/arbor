defmodule Arbor.LLM.OAuth.Login.LoopbackRegistryOwner do
  @moduledoc false

  use GenServer

  @registry Arbor.LLM.OAuth.Login.LoopbackRegistry
  @registry_options [keys: :unique, name: @registry, partitions: 1]
  @partition_exit_timeout 5_000

  def start_link(recovery_permit) do
    # A successful start permits one wait on its next restart. Repeated
    # failures must reach the supervisor's restart limit without resetting it.
    recovery_allowed? = :atomics.exchange(recovery_permit, 1, 0) == 1

    case GenServer.start_link(__MODULE__, {self(), recovery_allowed?}) do
      {:ok, _pid} = started ->
        :ok = :atomics.put(recovery_permit, 1, 1)
        started

      failure ->
        failure
    end
  end

  @impl true
  def init({parent, recovery_allowed?}) do
    Process.flag(:trap_exit, true)

    case start_registry(parent, recovery_allowed?) do
      {:ok, registry} -> {:ok, registry}
      {:error, reason} -> {:stop, reason}
    end
  end

  defp start_registry(parent, recovery_allowed?) do
    case Registry.start_link(@registry_options) do
      {:error, {:shutdown, {:failed_to_start_child, _partition, {:already_started, pid}}}} =
          error
      when recovery_allowed? ->
        # A killed registry can exit before its partition releases its name.
        # Wait for that process within the normal worker shutdown window.
        monitor = Process.monitor(pid)

        try do
          receive do
            {:DOWN, ^monitor, :process, ^pid, _reason} ->
              Registry.start_link(@registry_options)

            {:EXIT, ^parent, reason} ->
              {:error, reason}
          after
            @partition_exit_timeout -> error
          end
        after
          Process.demonitor(monitor, [:flush])
        end

      result ->
        result
    end
  end

  @impl true
  def handle_info({:EXIT, registry, _reason}, registry) do
    {:stop, {:registry_down, :closed}, registry}
  end

  def handle_info(_message, registry), do: {:noreply, registry}

  @impl true
  def terminate(_reason, registry) do
    if Process.alive?(registry), do: Process.exit(registry, :shutdown)
    :ok
  end
end
