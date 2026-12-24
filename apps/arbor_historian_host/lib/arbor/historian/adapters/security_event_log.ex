defmodule Arbor.Historian.Adapters.SecurityEventLog do
  @moduledoc """
  Historian-owned adapter for `Arbor.Security.Contracts.EventLogAdapter`.

  Security events go into Historian's sealed store and are read from there. The
  stream `security:events` holds the plain events from before 2026-12-23 and is
  neither written nor read here.
  """

  use Boundary,
    top_level?: true,
    deps: [Arbor.Historian, Arbor.Security],
    exports: []

  @behaviour Arbor.Security.Contracts.EventLogAdapter

  # The store works, but its answer would lack something. The caller can ask for less.
  @incomplete [:scan_limit_exceeded, :records_closed]

  @impl true
  def persist_security_event(event_type, data)
      when is_atom(event_type) and is_map(data),
      do: Arbor.Historian.persist_security_event(:security, event_type, data)

  def persist_security_event(_event_type, _data), do: {:error, :invalid_event}

  @impl true
  def read_security_events(opts) when is_list(opts) do
    case Arbor.Historian.read_security_events(Keyword.put_new(opts, :direction, :forward)) do
      {:ok, _events} = found -> found
      {:error, {reason, _details}} = error when reason in @incomplete -> error
      {:error, _reason} -> {:error, :event_log_unavailable}
    end
  end

  def read_security_events(_opts), do: {:error, :event_log_unavailable}
end
