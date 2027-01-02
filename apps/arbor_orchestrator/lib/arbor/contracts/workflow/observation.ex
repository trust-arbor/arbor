defmodule Arbor.Contracts.Workflow.Observation do
  @moduledoc """
  Host-owned naming, delivery and history for workflow observations.

  The workflow coerces pipeline event data before `emit/3`. The provider owns
  stream names and sinks. Delivery errors are returned unchanged by the port;
  the existing caller decides whether to ignore a result or rescue an exception.
  Throws and exits are never normalized by this contract.
  """

  @type taint_scope :: {:node, term()} | :no_node

  @callback stream_id(term()) :: String.t()

  @callback emit(atom(), map(), String.t()) :: term()

  @doc "Read the configured authority; backend errors, such as unavailable or not found, stay provider-owned."
  @callback read_events(String.t(), keyword()) ::
              {:ok, [Arbor.Persistence.Event.t()]} | {:error, term()}

  @doc "Emit the existing taint reduction; :no_node omits the node_id field entirely."
  @callback emit_taint_reduced(term(), term(), term(), taint_scope(), term()) :: term()
end
