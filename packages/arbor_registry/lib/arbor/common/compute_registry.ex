defmodule Arbor.Common.ComputeRegistry do
  use Boundary,
    top_level?: true,
    deps: [Arbor.Common.RegistryBase, Arbor.Contracts.Handler.Registry, Arbor.Custody],
    exports: []

  @moduledoc """
  Registry for computation backends.

  Maps backend names (e.g., "llm", "routing") to handler modules
  that perform computation. Used by `ComputeHandler` to dispatch.

  ## Core Entries (locked at boot)

      "llm"     → LlmHandler
      "routing"  → RoutingHandler

  Phase 2 will wrap these in proper `Computable` behaviour implementations
  and add `select_best/1` for policy-based backend selection.
  """

  use Arbor.Common.RegistryBase,
    config_provider: Application.compile_env(:arbor_registry, :config_provider, nil),
    pg_scope: :arbor_registry,
    allow_test_mutations: Application.compile_env(:arbor_registry, :expose_test_fixtures, false),
    table_name: :compute_registry
end
