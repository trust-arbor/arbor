defmodule Arbor.Orchestrator.Host.Observation do
  @moduledoc "Arbor's workflow stream names, durable event delivery and history."
  @behaviour Arbor.Contracts.Workflow.Observation

  @impl true
  def stream_id(nil), do: "orchestrator:pipeline:unknown"
  def stream_id(run_id), do: "orchestrator:pipeline:#{run_id}"

  @impl true
  def emit(type, data, stream_id) do
    Arbor.Signals.durable_emit(:orchestrator, type, data, stream_id: stream_id)
  end

  @impl true
  def read_events(stream_id, opts) do
    Arbor.Historian.read_durable_event_stream(stream_id, opts)
  end

  @impl true
  def emit_taint_reduced(from, to, reason, scope, actor) do
    data = %{from_level: from, to_level: to, reason: reason, agent_id: actor}

    data =
      case scope do
        {:node, node_id} -> Map.put(data, :node_id, node_id)
        :no_node -> data
      end

    Arbor.Signals.durable_emit(:security, :taint_reduced, data)
  end
end
