defmodule Arbor.Trust.Contracts.Observation do
  @moduledoc """
  Optional reports about Trust decisions, delivered by the host.

  A failed report never changes a policy, a persistence acknowledgement or a
  decision, with one exception: a report with `required: true` in its options is the
  record without which an approval must not take effect. For such a report the
  provider answers

    * `:ok` - it is stored and can be read after a restart
    * `:unstored` - this host keeps no such records at all
    * anything else - it should be stored and is not, so the approval is refused
  """
  @callback emit(atom(), atom(), map(), keyword()) :: term()
end
