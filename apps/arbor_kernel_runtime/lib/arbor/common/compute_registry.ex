defmodule Arbor.Common.ComputeRegistry do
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
    config_provider: Arbor.Common.Config,
    pg_scope: :arbor_registry,
    allow_test_mutations:
      Application.compile_env(:arbor_kernel_runtime, :expose_test_fixtures, false),
    table_name: :compute_registry
end
