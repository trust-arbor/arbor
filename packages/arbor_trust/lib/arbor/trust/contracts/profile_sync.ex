defmodule Arbor.Trust.Contracts.ProfileSync do
  @moduledoc """
  Authority-sensitive cache invalidation. Configured transport failure prevents Store startup; nil explicitly selects single-node ownership. Transport implementations own subscription lifetime. Errors may expose underlying transport failure reasons.

  A transport delivers each subscribed signal to the subscriber as
  `{:signal_received, signal}`; `signal.data` carries the entries of the map
  given to `broadcast/2`. The transport must stamp `signal.origin_node` with
  the node the signal was published on, and a publisher must not be able to
  choose that value. `Arbor.Trust.Store` attributes a signal by that field
  alone. An `origin_node` inside `signal.data` is the publisher's own claim:
  the Store ignores a signal whose claim disagrees with the stamp, and a
  remote signal that carries no claim.
  """
  @callback subscribe(pid()) :: :ok | {:error, term()}
  @callback broadcast(atom(), map()) :: :ok | {:ok, term()} | {:error, term()}
end
