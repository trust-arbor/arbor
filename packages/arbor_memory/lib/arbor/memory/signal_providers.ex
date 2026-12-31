defmodule Arbor.Memory.SignalProviders do
  @moduledoc false

  alias Arbor.Memory.Ports

  @spec validate() :: :ok | {:error, atom()}
  def validate do
    with {:ok, _bus} <- bus(),
         {:ok, _provenance} <- provenance(),
         do: :ok
  end

  @spec bus() :: {:ok, module()} | {:error, :invalid_signal_bus_provider}
  def bus,
    do: configured(:signal_bus_provider, Ports.SignalBus, :invalid_signal_bus_provider)

  @spec provenance() :: {:ok, module()} | {:error, :invalid_durable_provenance_provider}
  def provenance,
    do:
      configured(
        :durable_provenance_provider,
        Ports.DurableProvenance,
        :invalid_durable_provenance_provider
      )

  defp configured(key, contract, reason) do
    provider = Application.get_env(:arbor_memory, key)

    if is_atom(provider) and provider not in [nil, true, false] and
         Code.ensure_loaded?(provider) and
         Enum.all?(contract.behaviour_info(:callbacks), fn {name, arity} ->
           function_exported?(provider, name, arity)
         end) do
      {:ok, provider}
    else
      {:error, reason}
    end
  end
end
