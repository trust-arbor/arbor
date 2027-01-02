defmodule Arbor.Common.PipelineResolver do
  use Boundary,
    top_level?: true,
    deps: [Arbor.Common.RegistryBase, Arbor.Contracts.Handler.Registry, Arbor.Custody],
    exports: []

  @moduledoc """
  Registry for pipeline composition backends.

  Maps composition mode names (e.g., "invoke", "pipeline", "session") to
  handler modules. Used by `ComposeHandler` to dispatch.

  ## Core Entries (locked at boot)

      "invoke"       → SubgraphHandler
      "compose"      → SubgraphHandler
      "pipeline"     → PipelineRunHandler
      "manager_loop" → ManagerLoopHandler
      "session"      → SessionHandler

  Phase 2 will wrap these in proper `Composable` behaviour implementations.
  """

  use Arbor.Common.RegistryBase,
    config_provider: Application.compile_env(:arbor_registry, :config_provider, nil),
    pg_scope: :arbor_registry,
    allow_test_mutations: Application.compile_env(:arbor_registry, :expose_test_fixtures, false),
    table_name: :pipeline_resolver
end
