defmodule Arbor.LLM.OAuth.Login.LoopbackRegistryOwner do
  @moduledoc false

  use GenServer

  @registry Arbor.LLM.OAuth.Login.LoopbackRegistry
  @registry_options [keys: :unique, name: @registry, partitions: 1]
  @partition_exit_timeout_ms 5_000

  def start_link(_opts), do: GenServer.start_link(__MODULE__, self())

  @impl true
  def init(parent) do
    Process.flag(:trap_exit, true)

    case start_registry(parent) do
      {:ok, registry} -> {:ok, registry}
      {:error, reason} -> {:stop, reason}
    end
  end

  defp start_registry(parent) do
    case Registry.start_link(@registry_options) do
      {:error, {:shutdown, {:failed_to_start_child, _partition, {:already_started, pid}}}} =
          failure ->
        # A killed Registry can leave its named partition alive while the
        # supervisor restarts this owner. Let that process finish exiting.
        monitor = Process.monitor(pid)

        receive do
          {:DOWN, ^monitor, :process, ^pid, _reason} ->
            Registry.start_link(@registry_options)

          {:EXIT, ^parent, reason} ->
            Process.demonitor(monitor, [:flush])
            {:error, reason}
        after
          @partition_exit_timeout_ms ->
            Process.demonitor(monitor, [:flush])
            failure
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
