defmodule Arbor.Common.WriteableRegistry do
  use Boundary,
    top_level?: true,
    deps: [Arbor.Common.RegistryBase, Arbor.Contracts.Handler.Registry, Arbor.Custody],
    exports: []

  @moduledoc """
  Registry for write-destination backends.

  Maps destination names (e.g., "file", "accumulator") to handler modules
  that perform write operations. Used by `WriteHandler` to dispatch.

  ## Core Entries (locked at boot)

      "file"        → FileWriteHandler
      "accumulator" → AccumulatorHandler

  Phase 2 will wrap these in proper `Writeable` behaviour implementations.
  """

  use Arbor.Common.RegistryBase,
    config_provider: Application.compile_env(:arbor_registry, :config_provider, nil),
    pg_scope: :arbor_registry,
    allow_test_mutations: Application.compile_env(:arbor_registry, :expose_test_fixtures, false),
    table_name: :writeable_registry
end
