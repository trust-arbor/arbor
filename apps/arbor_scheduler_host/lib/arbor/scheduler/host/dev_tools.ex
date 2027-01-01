defmodule Arbor.Scheduler.Host.DevTools do
  @moduledoc false

  use Boundary,
    top_level?: true,
    deps: [Arbor.Scheduler, Arbor.Security, Arbor.Contracts.Security, Jason, Mix],
    check: [in: true, out: true, aliases: true, apps: [:arbor_kernel_runtime]],
    exports: []
end
