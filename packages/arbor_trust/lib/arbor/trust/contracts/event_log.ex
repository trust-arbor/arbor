defmodule Arbor.Trust.Contracts.EventLog do
  @moduledoc """
  Optional event log supplied to Trust by its caller.

  The provider constructs an event from Trust's stream and payload, then
  appends it to a named backend the caller has started. Trust treats the
  provider's event value and append acknowledgement as opaque.
  """

  @callback new_event(stream_id :: String.t(), type :: String.t(), map(), keyword()) :: term()
  @callback append(
              name :: atom(),
              backend :: module(),
              stream_id :: String.t(),
              term(),
              keyword()
            ) ::
              {:ok, term()} | {:error, term()}
end
