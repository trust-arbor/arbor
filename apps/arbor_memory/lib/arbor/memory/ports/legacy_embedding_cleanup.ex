defmodule Arbor.Memory.Ports.LegacyEmbeddingCleanup do
  @moduledoc """
  Host-supplied durable legacy embedding cleanup for Memory.

  The provider must destroy rows for exactly the supplied agent and prove
  authoritative absence under the same legacy predicate. Memory calls this
  port before touching live Index ownership; it cannot prove durable cleanup
  from an Index result. A standalone Memory library may start without a
  provider, but both cleanup operations then fail with `:backend_failure`.
  """

  @callback destroy_legacy_embeddings(String.t(), keyword()) :: :ok | {:error, term()}

  @callback legacy_embeddings_absent?(String.t(), keyword()) ::
              {:ok, boolean()} | {:error, term()}
end
