defmodule Arbor.Historian.Host.RestrictedSink do
  @moduledoc "Signals consumer adapter: events of restricted categories go into Historian's sealed store."
  @behaviour Arbor.Signals.Contracts.RestrictedSink
  @impl true
  def persist_restricted_event(category, type, data, opts),
    do: Arbor.Historian.persist_security_event(category, type, data, opts)
end
