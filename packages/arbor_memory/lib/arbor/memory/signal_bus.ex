defmodule Arbor.Memory.SignalBus do
  @moduledoc false

  alias Arbor.Memory.SignalProviders

  def bus_running?, do: invoke(:bus_running?, [], false)
  def healthy?, do: invoke(:healthy?, [], false)
  def emit(category, type, data), do: invoke(:emit, [category, type, data])
  def emit(category, type, data, opts), do: invoke(:emit, [category, type, data, opts])
  def subscribe(pattern, handler), do: invoke(:subscribe, [pattern, handler])
  def unsubscribe(subscription_id), do: invoke(:unsubscribe, [subscription_id])
  def query(filters), do: invoke(:query, [filters])
  def recent(opts), do: invoke(:recent, [opts])
  def interrupt(target_id, reason, opts), do: invoke(:interrupt, [target_id, reason, opts])
  def interrupted?(target_id), do: invoke(:interrupted?, [target_id], false)
  def clear_interrupt(target_id), do: invoke(:clear_interrupt, [target_id], :ok)

  def durable_emit(category, type, data, opts),
    do: invoke(:durable_emit, [category, type, data, opts])

  def delete_agent_content(agent_id, opts), do: invoke(:delete_agent_content, [agent_id, opts])
  def agent_content_absent?(agent_id, opts), do: invoke(:agent_content_absent?, [agent_id, opts])

  defp invoke(name, args, unavailable \\ {:error, :signals_not_available}) do
    case SignalProviders.bus() do
      {:ok, provider} -> apply(provider, name, args)
      {:error, _reason} -> unavailable
    end
  end
end
