defmodule Arbor.Persistence.SQL.TestSupport do
  @moduledoc false

  use Boundary,
    top_level?: true,
    deps: [Arbor.Persistence.SQL, Ecto.Adapters.SQL, ExUnit],
    exports: [DatabaseCase, PostgresDelayProxy]
end
