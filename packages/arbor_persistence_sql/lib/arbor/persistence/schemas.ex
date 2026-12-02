defmodule Arbor.Persistence.Schemas do
  @moduledoc """
  Database schemas supplied by the optional SQL persistence adapter.

  These names preserve existing Ecto struct identities. The product host owns
  its own sibling schemas and does not depend on this namespace for them.
  """

  use Boundary,
    top_level?: true,
    deps: [Arbor.Persistence.ContractProviders, Arbor.Persistence.Event, Ecto],
    exports: [Event, EventLogOperation, Record]
end
