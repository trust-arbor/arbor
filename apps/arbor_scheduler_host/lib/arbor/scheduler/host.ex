defmodule Arbor.Scheduler.Host do
  @moduledoc "Product startup coordination and operator assets for Scheduler."

  use Boundary,
    top_level?: true,
    deps: [Arbor.Scheduler, Arbor.Common, Arbor.Security, Arbor.Contracts.Security, Jason],
    exports: []
end
