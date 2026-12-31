defmodule Arbor.Memory.Test.SignalBusProvider do
  @moduledoc false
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
  defdelegate unsubscribe(id), to: Arbor.Signals
  @impl true
  defdelegate query(filters), to: Arbor.Signals
  @impl true
  defdelegate recent(opts), to: Arbor.Signals
  @impl true
  defdelegate interrupt(id, reason, opts), to: Arbor.Signals
  @impl true
  defdelegate interrupted?(id), to: Arbor.Signals
  @impl true
  defdelegate clear_interrupt(id), to: Arbor.Signals
  @impl true
  defdelegate durable_emit(category, type, data, opts), to: Arbor.Signals
  @impl true
  defdelegate delete_agent_content(id, opts), to: Arbor.Signals, as: :delete_memory_agent_content
  @impl true
  defdelegate agent_content_absent?(id, opts),
    to: Arbor.Signals,
    as: :memory_agent_content_absent?
end

defmodule Arbor.Memory.Test.DurableProvenanceProvider do
  @moduledoc false
  @behaviour Arbor.Memory.Ports.DurableProvenance

  @impl true
  defdelegate bind_durable_provenance(payload, taint), to: Arbor.Signals.Taint
  @impl true
  defdelegate resolve_durable_provenance(persisted, payload), to: Arbor.Signals.Taint
end
