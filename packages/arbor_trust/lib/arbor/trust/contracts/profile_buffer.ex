defmodule Arbor.Trust.Contracts.ProfileBuffer do
  @moduledoc """
  Optional supervised profile buffer supplied by a Trust host.

  Trust asks the configured provider for a child specification and starts it
  before its profile Store. The Store writes directly to the durable backend
  and acknowledges only that backend's result; the buffer does not decide
  authorization durability.
  """

  @callback child_spec(keyword()) :: Supervisor.child_spec()
end
