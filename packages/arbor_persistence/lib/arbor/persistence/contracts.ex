defmodule Arbor.Persistence.Contracts do
  @moduledoc "Package-owned store, query, authorization, and event contracts."

  use Boundary,
    top_level?: true,
    deps: [Arbor.Contracts, Jason, {TypedStruct, :compile}],
    exports: [
      AppendOperation,
      Authorization,
      EventBus,
      Filter,
      Record,
      Revision,
      Store,
      VectorRequest
    ]
end
