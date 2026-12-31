defmodule Arbor.Memory.Ports.LegacyEmbeddings do
  @moduledoc """
  Host-supplied operations for ordinary durable legacy embeddings.

  The host owns tenant isolation, durable storage, and legacy input validation.
  Records cross this boundary as plain maps. Strict vector operations and
  exact-agent content cleanup use separate Memory ports.

  Standalone Memory can start without a provider. When the provider is absent
  or invalid, all ten operations return `{:error, :backend_failure}`, including
  validation, count, and statistics. Arbor binds its provider explicitly at
  the product host.
  """

  @type result_error :: {:error, term()}

  @callback validate_legacy_embedding(String.t(), String.t(), term(), term()) ::
              {:ok, [float()]} | result_error()

  @callback store_legacy_embedding(String.t(), String.t(), [float()], map()) ::
              {:ok, String.t()} | result_error()

  @callback search_legacy_embeddings(String.t(), [float()], keyword()) ::
              {:ok, [map()]} | result_error()

  @callback delete_legacy_embedding(String.t(), String.t()) :: :ok | result_error()
  @callback count_legacy_embeddings(String.t()) :: non_neg_integer() | result_error()
  @callback legacy_embedding_stats(String.t()) :: map() | result_error()

  @callback store_legacy_embedding_batch(String.t(), [{String.t(), [float()], map()}]) ::
              {:ok, non_neg_integer()} | result_error()

  @callback store_legacy_embedding_batch_with_ids(
              String.t(),
              [{String.t(), [float()], map()}]
            ) :: {:ok, [String.t()]} | result_error()

  @callback fetch_legacy_embedding(String.t(), String.t()) :: {:ok, map()} | result_error()
  @callback delete_all_legacy_embeddings(String.t()) ::
              {:ok, non_neg_integer()} | result_error()
end
