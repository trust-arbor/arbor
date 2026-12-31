defmodule Arbor.Memory.Host do
  @moduledoc "Product bindings for the canonical Memory application."

  use Boundary,
    top_level?: true,
    deps: [
      Arbor.Contracts.AI.MemoryProvider,
      Arbor.Common,
      Arbor.Memory,
      Arbor.Security,
      Arbor.Signals,
      Arbor.Trust
    ],
    exports: [
      AIProvider,
      DurableProvenance,
      EgressAuthority,
      ResourceAuthority,
      SignalBus,
      SkillManifest
    ]
end
