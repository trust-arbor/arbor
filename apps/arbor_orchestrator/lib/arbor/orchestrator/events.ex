defmodule Arbor.Orchestrator.Events do
  @moduledoc """
  Pipeline observation through a host-owned stream and delivery provider.

  Pipeline data is coerced to JSON-safe terms before delivery. A host without
  observation may still execute workflows: emission is a no-op, reads return
  `{:error, :observation_unavailable}`, and stream naming raises `ArgumentError`.
  A configured provider retains its own errors, exceptions, throws and exits.
  """

  alias Arbor.Orchestrator.Engine.Context
  alias Arbor.Orchestrator.JsonSafe
  alias Arbor.Orchestrator.Observation
  alias Arbor.Persistence.Event, as: PersistenceEvent

  # --- Public API ---

  @doc """
  Dual-emit a pipeline engine event.

  The host supplies the stream and sink. Unbound emission returns before stream
  naming or coercion. A configured provider's return value is ignored, as before.
  """
  @spec dual_emit(map(), keyword()) :: :ok
  def dual_emit(%{type: event_type} = event, opts \\ []) do
    case Observation.provider() do
      nil ->
        :ok

      provider ->
        run_id = Keyword.get(opts, :run_id)
        stream_id = provider.stream_id(run_id)
        provider.emit(event_type, sanitize_data(event), stream_id)
        :ok
    end
  end

  @doc """
  Query pipeline events for a specific run.

  Reads the host's authority for the same stream used by emission.
  """
  @spec read_run_events(String.t(), keyword()) :: {:ok, [PersistenceEvent.t()]} | {:error, term()}
  def read_run_events(run_id, opts \\ []) do
    case Observation.provider() do
      nil -> {:error, :observation_unavailable}
      provider -> provider.read_events(provider.stream_id(run_id), opts)
    end
  end

  @doc "Returns the stream ID for a given pipeline run."
  @spec stream_id(String.t() | nil) :: String.t()
  def stream_id(run_id) do
    case Observation.provider() do
      nil -> raise ArgumentError, "workflow observation is unavailable"
      provider -> provider.stream_id(run_id)
    end
  end

  @doc """
  Deliver a taint-reduction observation through the configured provider.

  `{:node, id}` includes the node field; `:no_node` omits it. An absent provider
  returns before reading the context. Exceptions, throws and exits stay with
  the caller's existing handling.
  """
  @spec emit_taint_reduced(term(), term(), term(), {:node, term()} | :no_node, term()) ::
          term()
  def emit_taint_reduced(from, to, reason, scope, context) do
    # Keep dispatch across the configuration module boundary: local constant
    # propagation would otherwise turn a captured provider into a Host import.
    case Observation.provider() do
      nil ->
        :ok

      provider ->
        key = Observation.actor_key()
        actor = if is_nil(key), do: nil, else: Context.get(context, key)
        apply(provider, :emit_taint_reduced, [from, to, reason, scope, actor])
    end
  end

  # --- Private ---

  # Coerce event data into a JSON-encodable shape before persistence.
  # Engine events are plain maps, but enriched ones (e.g. stage_completed with a
  # node's context_updates) can carry typed structs, pids, tuples — which would
  # raise at the EventLog's Jason.encode / Ecto :map cast. JsonSafe.coerce/1
  # recursively flattens those (lossy is fine — this is an audit record), so the
  # durable persist boundary can never crash the run.
  defp sanitize_data(event) when is_map(event) do
    event
    |> Map.drop([:timestamp])
    |> JsonSafe.coerce()
  end
end
