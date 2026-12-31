defmodule Arbor.Memory.Host.DurableProvenance do
  @moduledoc "The product's fixed durable-provenance producer binding."
  @behaviour Arbor.Memory.Ports.DurableProvenance

  @impl true
  defdelegate bind_durable_provenance(payload, taint), to: Arbor.Signals.Taint

  @impl true
  defdelegate resolve_durable_provenance(persisted, payload), to: Arbor.Signals.Taint
end
