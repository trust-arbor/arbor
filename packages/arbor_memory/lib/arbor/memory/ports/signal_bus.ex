defmodule Arbor.Memory.Ports.SignalBus do
  @moduledoc """
  Host signal transport, historical reads and exact-agent content cleanup.

  The trusted host supplies `:signal_bus_provider`. Every callback is required;
  startup validates the interface without probing running services. Records are
  signal maps. Handlers, filters, options, interrupt data and producer outcomes
  retain their existing shapes; a provider must not widen the selected agent or
  report successful deletion/absence while a required store is unavailable.
  """

  @callback bus_running?() :: boolean()
  @callback healthy?() :: boolean()
  @callback emit(atom(), atom(), map()) :: :ok | {:error, term()}
  @callback emit(atom(), atom(), map(), keyword()) :: :ok | {:error, term()}
  @callback subscribe(String.t(), (map() -> :ok | {:error, term()})) ::
              {:ok, String.t()} | {:error, term()}
  @callback unsubscribe(String.t()) :: :ok | {:error, term()}
  @callback query(keyword()) :: {:ok, [map()]} | {:error, term()}
  @callback recent(keyword()) :: {:ok, [map()]} | {:error, term()}
  @callback interrupt(String.t(), atom(), keyword()) :: :ok
  @callback interrupted?(String.t()) :: map() | false
  @callback clear_interrupt(String.t()) :: :ok
  @callback durable_emit(atom(), atom(), map(), keyword()) :: :ok | {:error, term()}
  @callback delete_agent_content(String.t(), keyword()) :: :ok | {:error, term()}
  @callback agent_content_absent?(String.t(), keyword()) ::
              {:ok, boolean()} | {:error, term()}
end
