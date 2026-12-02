defmodule Arbor.Persistence.Contracts.EventBus do
  @moduledoc """
  Optional, best-effort event transport selected by the composing application.

  A provider implements `emit/4` and `subscribe/2`. The host selects one with
  `config :arbor_persistence, event_bus: MyProvider`; this dispatch module
  cannot be its own provider. Calls through this module
  return `:ok` for emission and `{:error, :unavailable}` for subscription when
  no valid provider is configured or the provider fails. Transport delivery is
  not an acknowledgement of a durable persistence operation.
  """

  @callback emit(atom(), atom(), map(), keyword()) :: term()
  @callback subscribe(String.t(), function()) :: term()

  @doc "Whether a complete provider is configured and loadable."
  @spec available?() :: boolean()
  def available?, do: not is_nil(provider())

  @doc "Emit through the configured provider, best-effort."
  @spec emit(atom(), atom(), map(), keyword()) :: :ok
  def emit(category, type, data, opts \\ []) do
    if provider = provider(), do: apply(provider, :emit, [category, type, data, opts])
    :ok
  rescue
    _ -> :ok
  catch
    _, _ -> :ok
  end

  @doc "Subscribe through the configured provider, or report unavailability."
  @spec subscribe(String.t(), function()) :: term()
  def subscribe(topic, callback) do
    if provider = provider(),
      do: apply(provider, :subscribe, [topic, callback]),
      else: {:error, :unavailable}
  rescue
    _ -> {:error, :unavailable}
  catch
    _, _ -> {:error, :unavailable}
  end

  defp provider do
    provider = Application.get_env(:arbor_persistence, :event_bus)

    if is_atom(provider) and provider not in [nil, true, false, __MODULE__] and
         Code.ensure_loaded?(provider) and function_exported?(provider, :emit, 4) and
         function_exported?(provider, :subscribe, 2),
       do: provider,
       else: nil
  end
end
