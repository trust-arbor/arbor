defmodule Arbor.Memory.LegacyEmbeddingProvider do
  @moduledoc false

  @callbacks [
    validate_legacy_embedding: {4, :vector},
    store_legacy_embedding: {4, :id},
    search_legacy_embeddings: {3, :rows},
    delete_legacy_embedding: {2, :unit},
    count_legacy_embeddings: {1, :count},
    legacy_embedding_stats: {1, :stats},
    store_legacy_embedding_batch: {2, :count_result},
    store_legacy_embedding_batch_with_ids: {2, :ids},
    fetch_legacy_embedding: {2, :row},
    delete_all_legacy_embeddings: {1, :count_result}
  ]

  @type result_kind ::
          :vector
          | :id
          | :rows
          | :unit
          | :count
          | :stats
          | :count_result
          | :ids
          | :row

  @spec resolve() :: {:ok, module()} | {:error, :backend_failure}
  def resolve do
    case Application.fetch_env(:arbor_memory, :legacy_embedding_provider) do
      {:ok, provider} when is_atom(provider) and not is_nil(provider) ->
        if valid_provider?(provider), do: {:ok, provider}, else: {:error, :backend_failure}

      _missing_or_invalid ->
        {:error, :backend_failure}
    end
  end

  @spec call(module(), atom(), [term()], result_kind()) ::
          {:ok, term()} | :ok | non_neg_integer() | map() | {:error, term()}
  def call(provider, callback, args, kind)
      when is_atom(provider) and is_atom(callback) and is_list(args) do
    if Keyword.get(@callbacks, callback) == {length(args), kind} do
      try do
        provider
        |> apply(callback, args)
        |> validate_result(kind)
      rescue
        _error -> {:error, :backend_failure}
      catch
        _kind, _reason -> {:error, :backend_failure}
      end
    else
      {:error, :backend_failure}
    end
  end

  def call(_provider, _callback, _args, _kind), do: {:error, :backend_failure}

  defp validate_result({:error, reason}, _kind), do: {:error, reason}

  defp validate_result({:ok, vector}, :vector) when is_list(vector) and vector != [] do
    if Enum.all?(vector, &is_float/1),
      do: {:ok, vector},
      else: {:error, :backend_failure}
  end

  defp validate_result({:ok, id}, :id) do
    if valid_id?(id), do: {:ok, id}, else: {:error, :backend_failure}
  end

  defp validate_result({:ok, rows}, :rows) when is_list(rows) do
    if Enum.all?(rows, &valid_row?/1),
      do: {:ok, rows},
      else: {:error, :backend_failure}
  end

  defp validate_result({:ok, row}, :row) do
    if valid_row?(row), do: {:ok, row}, else: {:error, :backend_failure}
  end

  defp validate_result(:ok, :unit), do: :ok

  defp validate_result(count, :count) when is_integer(count) and count >= 0,
    do: count

  defp validate_result(stats, :stats) do
    if valid_stats?(stats), do: stats, else: {:error, :backend_failure}
  end

  defp validate_result({:ok, count}, :count_result)
       when is_integer(count) and count >= 0,
       do: {:ok, count}

  defp validate_result({:ok, ids}, :ids) when is_list(ids) do
    if Enum.all?(ids, &valid_id?/1),
      do: {:ok, ids},
      else: {:error, :backend_failure}
  end

  defp validate_result(_invalid, _kind), do: {:error, :backend_failure}

  defp valid_row?(row) when is_map(row) and not is_struct(row) do
    id = Map.get(row, :id) || Map.get(row, "id")
    content = Map.get(row, :content) || Map.get(row, "content")
    valid_id?(id) and is_binary(content)
  end

  defp valid_row?(_invalid), do: false

  defp valid_stats?(stats) when is_map(stats) and not is_struct(stats) do
    with {:ok, total} when is_integer(total) and total >= 0 <- Map.fetch(stats, :total),
         {:ok, by_type} when is_map(by_type) and not is_struct(by_type) <-
           Map.fetch(stats, :by_type),
         true <- Map.has_key?(stats, :oldest) and Map.has_key?(stats, :newest) do
      Enum.all?(by_type, fn {type, count} ->
        is_binary(type) and byte_size(type) > 0 and is_integer(count) and count >= 0
      end)
    else
      _invalid -> false
    end
  end

  defp valid_stats?(_invalid), do: false

  defp valid_id?(id), do: is_binary(id) and byte_size(id) > 0

  defp valid_provider?(provider) do
    Code.ensure_loaded?(provider) and
      Enum.all?(@callbacks, fn {callback, {arity, _kind}} ->
        function_exported?(provider, callback, arity)
      end)
  rescue
    _error -> false
  catch
    _kind, _reason -> false
  end
end
