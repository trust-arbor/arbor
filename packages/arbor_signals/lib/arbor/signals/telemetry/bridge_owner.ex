defmodule Arbor.Signals.Telemetry.BridgeOwner do
  @moduledoc false

  use GenServer

  alias Arbor.Signals.Telemetry

  @spec start_link(map()) :: GenServer.on_start()
  def start_link(spec), do: GenServer.start_link(__MODULE__, spec)

  @impl true
  def init(spec) do
    Process.flag(:trap_exit, true)

    with {:ok, id} <-
           Telemetry.attach_bridge(spec.events,
             id: spec.id,
             category: spec.category,
             durable: spec.durable,
             sample: spec.sample
           ) do
      {:ok, id}
    end
  end

  @impl true
  def terminate(_reason, id) do
    Telemetry.detach(id)
  end
end
