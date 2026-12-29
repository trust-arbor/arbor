defmodule Arbor.Memory.IndexOps do
  @moduledoc """
  Semantic indexing, recall, statistics, and index liveness.

  Operations use the agent's configured index backend. Existing authorized
  entry points retain their admission checks before calling this surface.
  Recalled results carry taint and provenance labels for their consumers.
  """

  alias Arbor.Memory.IndexOps.Core

  @doc "True when this agent's semantic index process is alive."
  @spec index_running?(String.t()) :: boolean()
  defdelegate index_running?(agent_id), to: Core

  @doc """
  Index content for semantic retrieval using the agent's running index.

  `metadata` defaults to `%{}` and carries fields such as `:type` and `:source`.
  Options default to `[]`; `:embedding` supplies a precomputed vector and skips
  embedding generation. `:taint` carries the source-owned label; omitted labels
  retain the existing untrusted/unverified treatment. Metadata cannot supply
  authoritative taint or provenance.

  Returns `{:ok, entry_id}` or the existing backend error, including
  `{:error, :index_not_initialized}` when no index is running.
  """
  @spec index(String.t(), String.t(), map(), keyword()) :: {:ok, String.t()} | {:error, term()}
  defdelegate index(agent_id, content, metadata \\ %{}, opts \\ []), to: Core

  @doc """
  Recall content similar to the query, retaining taint and provenance labels.

  Options include `:limit` (default 10), `:threshold` (default 0.3), `:type`, and
  `:types`. `:embedding` supplies a precomputed query vector; `:taint` carries
  the source-owned query label through embedding generation. Consumers preserve
  returned labels when using recalled content.
  The existing recall path may start and rehydrate an absent index when durable
  indexed content is present; otherwise it returns `{:error, :index_not_initialized}`.
  """
  @spec recall(String.t(), String.t(), keyword()) :: {:ok, [map()]} | {:error, term()}
  defdelegate recall(agent_id, query, opts \\ []), to: Core

  @doc "Read statistics for the agent's running index."
  @spec index_stats(String.t()) :: {:ok, map()} | {:error, term()}
  defdelegate index_stats(agent_id), to: Core
end
