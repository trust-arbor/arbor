defmodule Arbor.Historian.SecurityEventGaps do
  @moduledoc false
  # Counts the security events that could not be stored. As soon as the store takes
  # events again, one record there says from when to when how many of which type are
  # missing. Until then, and if the node stops first, only the log shows the gap.

  use GenServer

  alias Arbor.Historian.SecurityEvents

  @retry_ms 30_000

  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @doc "Count one event. Without the process there is only the log."
  @spec missed(GenServer.server(), String.t(), DateTime.t()) :: :ok
  def missed(server \\ __MODULE__, name, %DateTime{} = at),
    do: GenServer.cast(server, {:missed, name, at})

  @impl true
  def init(opts), do: {:ok, %{gap: nil, retry_ms: Keyword.get(opts, :retry_ms, @retry_ms)}}

  @impl true
  def handle_cast({:missed, name, at}, %{gap: nil} = state) do
    retry_later(state)
    {:noreply, %{state | gap: %{from: at, to: at, missed: %{name => 1}}}}
  end

  def handle_cast({:missed, name, at}, %{gap: gap} = state) do
    missed = Map.update(gap.missed, name, 1, &(&1 + 1))
    {:noreply, %{state | gap: %{gap | to: at, missed: missed}}}
  end

  @impl true
  def handle_info(:store, %{gap: gap} = state) when gap != nil do
    case SecurityEvents.persist_gap(gap) do
      :ok ->
        {:noreply, %{state | gap: nil}}

      {:error, _reason} ->
        retry_later(state)
        {:noreply, state}
    end
  end

  def handle_info(_message, state), do: {:noreply, state}

  defp retry_later(state), do: Process.send_after(self(), :store, state.retry_ms)
end
