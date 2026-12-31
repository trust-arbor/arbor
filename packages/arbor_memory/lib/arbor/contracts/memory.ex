defmodule Arbor.Contracts.Memory do
  @moduledoc "Memory-owned goal, intent and percept values."

  use Boundary,
    top_level?: true,
    deps: [Jason, {TypedStruct, :compile}],
    exports: [Goal, Intent, Percept]
end
