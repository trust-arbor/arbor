defmodule Arbor.Historian.Adapters.SecurityEventLog do
  @moduledoc """
  Historian-owned adapter for `Arbor.Security.Contracts.EventLogAdapter`.

  Translates Security event envelopes onto the existing `security:events`
  EventLog stream used by the live host, and reads that same stream back.
  """

  use Boundary,
    top_level?: true,
    deps: [Arbor.Historian, Arbor.Security],
    exports: []

  @behaviour Arbor.Security.Contracts.EventLogAdapter

  @stream_id "security:events"

  @impl true
  def persist_security_event(event_type, data)
      when is_atom(event_type) and is_map(data) do
    case Arbor.Historian.persist_durable_event(@stream_id, event_type, data, []) do
      :ok -> :ok
      {:error, :persist_failed} = error -> error
      _other -> {:error, :persist_failed}
    end
  rescue
    _error -> {:error, :persist_failed}
  catch
    _kind, _reason -> {:error, :persist_failed}
  end

  def persist_security_event(_event_type, _data), do: {:error, :invalid_event}

  @impl true
  def read_security_events(opts),
    do: Arbor.Historian.read_authoritative_event_stream(@stream_id, opts)
end
