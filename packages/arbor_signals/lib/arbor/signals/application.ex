defmodule Arbor.Signals.Application do
  @moduledoc false

  use Application

  alias Arbor.Signals.Config

  @impl true
  def start(_type, _args) do
    with :ok <- Config.validate_security_sync_configuration(),
         {:ok, telemetry_bridge} <- Config.telemetry_bridge() do
      start_supervisor(telemetry_bridge)
    end
  end

  defp start_supervisor(telemetry_bridge) do
    runtime_children = if Config.start_children?(), do: runtime_children(), else: []
    children = runtime_children ++ telemetry_bridge_children(telemetry_bridge)

    opts = [strategy: :one_for_one, name: Arbor.Signals.Supervisor]
    Supervisor.start_link(children, opts)
  end

  defp runtime_children do
    [
      {Arbor.Signals.Store, []},
      {Arbor.Signals.TopicKeys, []},
      {Arbor.Signals.Channels, []},
      {Arbor.Signals.SubscriptionRegistry, []},
      {Arbor.Signals.TelemetryBridge, []},
      {Arbor.Signals.Bus, []},
      {Arbor.Signals.Relay, []}
    ]
  end

  defp telemetry_bridge_children(nil), do: []

  defp telemetry_bridge_children(spec),
    do: [{Arbor.Signals.Telemetry.BridgeOwner, spec}]
end
