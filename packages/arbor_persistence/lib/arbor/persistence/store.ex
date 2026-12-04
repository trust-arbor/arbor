defmodule Arbor.Persistence.Store do
  @moduledoc "In-process key-value backends implementing the package Store contract."

  use Boundary,
    top_level?: true,
    deps: [
      Arbor.Contracts,
      Arbor.Persistence.ContractProviders,
      Arbor.Persistence.Revision,
      Logger
    ],
    exports: [Agent, ETS]
end
