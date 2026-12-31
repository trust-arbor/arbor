defmodule Arbor.Memory.Host.SignalBus do
  @moduledoc "The product's fixed Signals transport and exact-agent cleanup binding."
  @behaviour Arbor.Memory.Ports.SignalBus

  @impl true
  defdelegate bus_running?(), to: Arbor.Signals
  @impl true
  defdelegate healthy?(), to: Arbor.Signals
  @impl true
  defdelegate emit(category, type, data), to: Arbor.Signals
  @impl true
  defdelegate emit(category, type, data, opts), to: Arbor.Signals
  @impl true
  defdelegate subscribe(pattern, handler), to: Arbor.Signals
  @impl true
  defdelegate unsubscribe(subscription_id), to: Arbor.Signals
  @impl true
  defdelegate query(filters), to: Arbor.Signals
  @impl true
  defdelegate recent(opts), to: Arbor.Signals
  @impl true
  defdelegate interrupt(target_id, reason, opts), to: Arbor.Signals
  @impl true
  defdelegate interrupted?(target_id), to: Arbor.Signals
  @impl true
  defdelegate clear_interrupt(target_id), to: Arbor.Signals
  @impl true
  defdelegate durable_emit(category, type, data, opts), to: Arbor.Signals
  @impl true
  defdelegate delete_agent_content(agent_id, opts),
    to: Arbor.Signals,
    as: :delete_memory_agent_content

  @impl true
  defdelegate agent_content_absent?(agent_id, opts),
    to: Arbor.Signals,
    as: :memory_agent_content_absent?
end
