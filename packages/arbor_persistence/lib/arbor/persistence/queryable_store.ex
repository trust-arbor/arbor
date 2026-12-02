defmodule Arbor.Persistence.QueryableStore do
  @moduledoc "In-process structured backends implementing the package Store contract."

  use Boundary,
    top_level?: true,
    deps: [
      Arbor.Persistence.ContractProviders,
      Arbor.Persistence.Contracts,
      Arbor.Persistence.Filter,
      Arbor.Persistence.Revision
    ],
    exports: [Agent, ETS]
end
