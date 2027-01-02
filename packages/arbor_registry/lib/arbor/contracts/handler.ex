defmodule Arbor.Contracts.Handler do
  @moduledoc "Consumer-owned backend ports and scoped values for typed registries."

  use Boundary,
    top_level?: true,
    deps: [],
    exports: [Composable, Computable, ComputePolicy, Readable, ScopedContext, Writeable]
end
