defmodule Arbor.Persistence.VectorBoundary do
  @moduledoc false

  alias Arbor.Contracts.Persistence.{VectorMatch, VectorReceipt, VectorRecord}
  alias Arbor.Persistence.Contracts.VectorRequest
  alias Arbor.Persistence.Host.Config

  @mutation_errors [:backend_failure, :closed, :conflict, :indeterminate, :unsupported]
  @read_errors [:backend_failure, :closed, :not_found, :unsupported]
  @collection_errors [:backend_failure, :closed, :unsupported]
  @destroy_errors [:backend_failure, :indeterminate, :unsupported]

  @type vector_error ::
          :backend_failure
          | :closed
          | :conflict
          | :indeterminate
          | :invalid_backend_result
          | :invalid_request
          | :not_found
          | :tenant_mismatch
          | :unsupported

  @spec execute(term(), term(), term()) ::
          {:ok, VectorReceipt.t()} | {:error, vector_error()}
  def execute(agent_id, operation, opts) do
    with {:ok, operation} <- VectorRequest.mutation(agent_id, operation, opts),
         {:ok, backend_result} <-
           dispatch(fn backend -> backend.execute(operation, []) end) do
      validate_mutation_result(backend_result, operation)
    end
  end

  @spec destroy(term(), term()) :: :ok | {:error, vector_error()}
  def destroy(agent_id, opts) do
    with :ok <- VectorRequest.destroy(agent_id, opts),
         {:ok, backend_result} <-
           dispatch(fn backend -> backend.destroy(agent_id, []) end) do
      validate_destroy_result(backend_result)
    end
  end

  @spec reconcile(term(), term(), term()) ::
          {:ok, VectorReceipt.t()} | {:ok, :absent} | {:error, vector_error()}
  def reconcile(agent_id, operation, opts) do
    with {:ok, operation} <- VectorRequest.mutation(agent_id, operation, opts),
         {:ok, backend_result} <-
           dispatch(fn backend -> backend.reconcile(operation, []) end) do
      validate_reconcile_result(backend_result, operation)
    end
  end

  @spec fetch(term(), term(), term(), term()) ::
          {:ok, VectorRecord.t()} | {:error, vector_error()}
  def fetch(agent_id, source_namespace, source_key, opts) do
    with {:ok, identity, backend_opts} <-
           VectorRequest.fetch(agent_id, source_namespace, source_key, opts),
         {:ok, backend_result} <-
           dispatch(fn backend -> backend.fetch(identity, backend_opts) end) do
      validate_fetch_result(backend_result, identity, backend_opts)
    end
  end

  @spec list(term(), term()) :: {:ok, [VectorRecord.t()]} | {:error, vector_error()}
  def list(agent_id, opts) do
    with {:ok, backend_opts} <- VectorRequest.list(agent_id, opts),
         {:ok, backend_result} <-
           dispatch(fn backend -> backend.list(agent_id, backend_opts) end) do
      validate_list_result(backend_result, agent_id, backend_opts)
    end
  end

  @spec search(term(), term(), term()) ::
          {:ok, [VectorMatch.t()]} | {:error, vector_error()}
  def search(agent_id, vector, opts),
    do: do_search(agent_id, vector, opts, :allow_nil_category)

  @doc false
  @spec search_exact_category(term(), term(), term()) ::
          {:ok, [VectorMatch.t()]} | {:error, vector_error()}
  def search_exact_category(agent_id, vector, opts),
    do: do_search(agent_id, vector, opts, :require_non_nil_category)

  defp do_search(agent_id, vector, opts, category_mode)
       when category_mode in [:allow_nil_category, :require_non_nil_category] do
    with {:ok, normalized_vector, backend_opts} <-
           VectorRequest.search(agent_id, vector, opts, category_mode),
         {:ok, backend_result} <-
           dispatch(fn backend -> backend.search(agent_id, normalized_vector, backend_opts) end) do
      validate_search_result(backend_result, agent_id, backend_opts)
    end
  end

  defp validate_mutation_result({:ok, %VectorReceipt{} = receipt}, operation) do
    case VectorReceipt.validate_for_operation(receipt, operation) do
      {:ok, receipt} -> {:ok, receipt}
      {:error, :invalid_vector_receipt} -> {:error, :invalid_backend_result}
    end
  end

  defp validate_mutation_result({:error, reason}, _operation)
       when reason in @mutation_errors,
       do: {:error, reason}

  defp validate_mutation_result({:error, _reason}, _operation), do: {:error, :backend_failure}
  defp validate_mutation_result(_result, _operation), do: {:error, :invalid_backend_result}

  defp validate_destroy_result(:ok), do: :ok

  defp validate_destroy_result({:error, reason}) when reason in @destroy_errors,
    do: {:error, reason}

  defp validate_destroy_result({:error, _reason}), do: {:error, :backend_failure}
  defp validate_destroy_result(_result), do: {:error, :invalid_backend_result}

  defp validate_reconcile_result({:ok, :absent}, _operation), do: {:ok, :absent}

  defp validate_reconcile_result({:ok, %VectorReceipt{} = receipt}, operation),
    do: validate_mutation_result({:ok, receipt}, operation)

  defp validate_reconcile_result({:error, reason}, _operation)
       when reason in @mutation_errors,
       do: {:error, reason}

  defp validate_reconcile_result({:error, _reason}, _operation), do: {:error, :backend_failure}
  defp validate_reconcile_result(_result, _operation), do: {:error, :invalid_backend_result}

  defp validate_fetch_result({:ok, %VectorRecord{} = record}, identity, opts) do
    include_tombstone = Keyword.fetch!(opts, :include_tombstone)

    with {:ok, record} <- VectorRecord.validate(record),
         true <- VectorRecord.identity(record) == identity,
         true <- include_tombstone or not record.tombstone do
      {:ok, record}
    else
      _invalid -> {:error, :invalid_backend_result}
    end
  end

  defp validate_fetch_result({:error, reason}, _identity, _opts)
       when reason in @read_errors,
       do: {:error, reason}

  defp validate_fetch_result({:error, _reason}, _identity, _opts),
    do: {:error, :backend_failure}

  defp validate_fetch_result(_result, _identity, _opts),
    do: {:error, :invalid_backend_result}

  defp validate_list_result({:ok, records}, agent_id, opts) do
    collect_records(records, agent_id, opts, [], MapSet.new(), 0)
  end

  defp validate_list_result({:error, reason}, _agent_id, _opts)
       when reason in @collection_errors,
       do: {:error, reason}

  defp validate_list_result({:error, _reason}, _agent_id, _opts),
    do: {:error, :backend_failure}

  defp validate_list_result(_result, _agent_id, _opts),
    do: {:error, :invalid_backend_result}

  defp collect_records([], _agent_id, _opts, records, _identities, _count),
    do: {:ok, Enum.reverse(records)}

  defp collect_records(
         [%VectorRecord{} = record | rest],
         agent_id,
         opts,
         records,
         identities,
         count
       ) do
    if count >= opts[:limit] do
      {:error, :invalid_backend_result}
    else
      with {:ok, record} <- VectorRecord.validate(record),
           true <- record.agent_id == agent_id,
           true <- is_nil(opts[:category]) or record.category == opts[:category],
           true <-
             is_nil(opts[:source_namespace]) or
               record.source_namespace == opts[:source_namespace],
           true <- opts[:include_tombstones] or not record.tombstone,
           identity = VectorRecord.identity(record),
           false <- MapSet.member?(identities, identity) do
        collect_records(
          rest,
          agent_id,
          opts,
          [record | records],
          MapSet.put(identities, identity),
          count + 1
        )
      else
        _invalid -> {:error, :invalid_backend_result}
      end
    end
  end

  defp collect_records(_improper, _agent_id, _opts, _records, _identities, _count),
    do: {:error, :invalid_backend_result}

  defp validate_search_result({:ok, matches}, agent_id, opts) do
    collect_matches(matches, agent_id, opts, [], MapSet.new(), 0)
  end

  defp validate_search_result({:error, reason}, _agent_id, _opts)
       when reason in @collection_errors,
       do: {:error, reason}

  defp validate_search_result({:error, _reason}, _agent_id, _opts),
    do: {:error, :backend_failure}

  defp validate_search_result(_result, _agent_id, _opts),
    do: {:error, :invalid_backend_result}

  defp collect_matches([], _agent_id, _opts, matches, _identities, _count),
    do: {:ok, Enum.reverse(matches)}

  defp collect_matches(
         [%VectorMatch{} = match | rest],
         agent_id,
         opts,
         matches,
         identities,
         count
       ) do
    if count >= opts[:limit] do
      {:error, :invalid_backend_result}
    else
      with {:ok, match} <- VectorMatch.validate(match),
           record = match.record,
           true <- record.agent_id == agent_id,
           true <- record.model_id == opts[:model_id],
           true <- record.dimensions == opts[:dimensions],
           true <- record.encoding == opts[:encoding],
           true <- is_nil(opts[:category]) or record.category == opts[:category],
           true <-
             is_nil(opts[:source_namespace]) or
               record.source_namespace == opts[:source_namespace],
           true <- is_nil(opts[:threshold]) or match.similarity >= opts[:threshold],
           identity = VectorRecord.identity(record),
           false <- MapSet.member?(identities, identity) do
        collect_matches(
          rest,
          agent_id,
          opts,
          [match | matches],
          MapSet.put(identities, identity),
          count + 1
        )
      else
        _invalid -> {:error, :invalid_backend_result}
      end
    end
  end

  defp collect_matches(_improper, _agent_id, _opts, _matches, _identities, _count),
    do: {:error, :invalid_backend_result}

  defp dispatch(callback) do
    with {:ok, backend} <- Config.vector_store_backend() do
      try do
        {:ok, callback.(backend)}
      rescue
        _error -> {:error, :backend_failure}
      catch
        _kind, _reason -> {:error, :backend_failure}
      end
    else
      {:error, :invalid_config} -> {:error, :backend_failure}
    end
  end
end
