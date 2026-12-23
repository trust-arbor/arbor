defmodule Arbor.Dashboard.EventParam do
  @moduledoc "Reads an event parameter that has to name one of a control's choices."

  alias Arbor.Common.SafeAtom

  @doc """
  `SafeAtom.to_allowed/2` for an event parameter.

  A browser can send any JSON value with an event, whatever the page offers, so
  this also turns down a value that is not a string.
  """
  @spec to_allowed(term(), [atom()]) :: {:ok, atom()} | {:error, {:not_allowed, term()}}
  def to_allowed(value, allowed) when is_binary(value), do: SafeAtom.to_allowed(value, allowed)
  def to_allowed(value, _allowed), do: {:error, {:not_allowed, value}}
end
