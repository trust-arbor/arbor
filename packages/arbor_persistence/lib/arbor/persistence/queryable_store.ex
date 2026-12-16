defmodule Arbor.Persistence.QueryableStore do
  @moduledoc "Structured storage client and backends implementing the package Store contract."

  use Boundary,
    top_level?: true,
    deps: [
      Arbor.Contracts,
      Arbor.Persistence.BufferedStore,
      Arbor.Persistence.ContractProviders,
      Arbor.Persistence.Filter,
      Arbor.Persistence.Record,
      Arbor.Persistence.Revision
    ],
    exports: [Agent, Client, ETS]
end
