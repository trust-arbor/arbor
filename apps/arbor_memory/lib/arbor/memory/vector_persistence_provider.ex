defmodule Arbor.Memory.VectorPersistenceProvider do
  @moduledoc false

  alias Arbor.Contracts.Persistence.{VectorMatch, VectorReceipt, VectorRecord}
  alias Arbor.Persistence.Contracts.VectorRequest

  @mutation_errors [
    :backend_failure,
    :closed,
    :conflict,
    :indeterminate,
    :invalid_backend_result,
    :unsupported
  ]
  @read_errors [:backend_failure, :closed, :invalid_backend_result, :not_found, :unsupported]
  @collection_errors [:backend_failure, :closed, :invalid_backend_result, :unsupported]
  @destroy_errors [:backend_failure, :indeterminate, :invalid_backend_result, :unsupported]

  @spec execute(term(), term(), term()) :: {:ok, VectorReceipt.t()} | {:error, atom()}
  def execute(agent_id, operation, opts) do
    with {:ok, operation} <- VectorRequest.mutation(agent_id, operation, opts),
         {:ok, result} <- dispatch(:execute_vector_operation, [agent_id, operation, opts]) do
      validate_mutation_result(result, operation)
    end
  end

  @spec reconcile(term(), term(), term()) ::
          {:ok, VectorReceipt.t() | :absent} | {:error, atom()}
  def reconcile(agent_id, operation, opts) do
    with {:ok, operation} <- VectorRequest.mutation(agent_id, operation, opts),
         {:ok, result} <- dispatch(:reconcile_vector_operation, [agent_id, operation, opts]) do
      validate_reconcile_result(result, operation)
    end
  end

  @spec fetch(term(), term(), term(), term()) ::
          {:ok, VectorRecord.t()} | {:error, atom()}
  def fetch(agent_id, namespace, key, opts) do
    with {:ok, _identity, _admitted_opts} <- VectorRequest.fetch(agent_id, namespace, key, opts),
         {:ok, result} <- dispatch(:fetch_vector_record, [agent_id, namespace, key, opts]) do
      validate_fetch_result(result)
    end
  end

  @spec list(term(), term()) :: {:ok, [VectorRecord.t()]} | {:error, atom()}
  def list(agent_id, opts) do
    with {:ok, admitted_opts} <- VectorRequest.list(agent_id, opts),
         {:ok, result} <- dispatch(:list_vector_records, [agent_id, opts]) do
      validate_list_result(result, admitted_opts[:limit])
    end
  end

  @spec search(term(), term(), term()) :: {:ok, [VectorMatch.t()]} | {:error, atom()}
  def search(agent_id, vector, opts) do
    with {:ok, _normalized_vector, admitted_opts} <-
           VectorRequest.search(agent_id, vector, opts, :allow_nil_category),
         {:ok, result} <- dispatch(:search_vector_records, [agent_id, vector, opts]) do
      validate_search_result(result, admitted_opts[:limit])
    end
  end

  @spec destroy(term(), term()) :: :ok | {:error, atom()}
  def destroy(agent_id, opts) do
    with :ok <- VectorRequest.destroy(agent_id, opts),
         {:ok, result} <- dispatch(:destroy_vector_agent, [agent_id, opts]) do
      validate_destroy_result(result)
    end
  end

  defp dispatch(callback, args) do
    with {:ok, provider} <- resolve(callback, length(args)) do
      try do
        {:ok, apply(provider, callback, args)}
      rescue
        _error -> {:error, :backend_failure}
      catch
        _kind, _reason -> {:error, :backend_failure}
      end
    end
  end

  defp resolve(callback, arity) do
    case Application.fetch_env(:arbor_memory, :vector_persistence_provider) do
      :error ->
        {:error, :unsupported}

      {:ok, provider} when is_atom(provider) and not is_nil(provider) ->
        if callback_available?(provider, callback, arity) do
          {:ok, provider}
        else
          {:error, :backend_failure}
        end

      {:ok, _invalid} ->
        {:error, :backend_failure}
    end
  end

  defp callback_available?(provider, callback, arity) do
    Code.ensure_loaded?(provider) and function_exported?(provider, callback, arity)
  rescue
    _error -> false
  catch
    _kind, _reason -> false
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

  defp validate_reconcile_result({:ok, :absent}, _operation), do: {:ok, :absent}

  defp validate_reconcile_result({:ok, %VectorReceipt{} = receipt}, operation),
    do: validate_mutation_result({:ok, receipt}, operation)

  defp validate_reconcile_result({:error, reason}, _operation)
       when reason in @mutation_errors,
       do: {:error, reason}

  defp validate_reconcile_result({:error, _reason}, _operation), do: {:error, :backend_failure}
  defp validate_reconcile_result(_result, _operation), do: {:error, :invalid_backend_result}

  defp validate_fetch_result({:ok, %VectorRecord{} = record}) do
    case VectorRecord.validate(record) do
      {:ok, record} -> {:ok, record}
      {:error, :invalid_vector_record} -> {:error, :invalid_backend_result}
    end
  end

  defp validate_fetch_result({:error, reason}) when reason in @read_errors,
    do: {:error, reason}

  defp validate_fetch_result({:error, _reason}), do: {:error, :backend_failure}
  defp validate_fetch_result(_result), do: {:error, :invalid_backend_result}

  defp validate_list_result({:ok, records}, limit),
    do: collect_records(records, limit, [], 0)

  defp validate_list_result({:error, reason}, _limit)
       when reason in @collection_errors,
       do: {:error, reason}

  defp validate_list_result({:error, _reason}, _limit), do: {:error, :backend_failure}
  defp validate_list_result(_result, _limit), do: {:error, :invalid_backend_result}

  defp collect_records([], _limit, records, _count), do: {:ok, Enum.reverse(records)}

  defp collect_records([%VectorRecord{} = record | rest], limit, acc, count)
       when count < limit do
    case VectorRecord.validate(record) do
      {:ok, record} -> collect_records(rest, limit, [record | acc], count + 1)
      {:error, :invalid_vector_record} -> {:error, :invalid_backend_result}
    end
  end

  defp collect_records(_improper_or_over_limit, _limit, _acc, _count),
    do: {:error, :invalid_backend_result}

  defp validate_search_result({:ok, matches}, limit),
    do: collect_matches(matches, limit, [], 0)

  defp validate_search_result({:error, reason}, _limit)
       when reason in @collection_errors,
       do: {:error, reason}

  defp validate_search_result({:error, _reason}, _limit), do: {:error, :backend_failure}
  defp validate_search_result(_result, _limit), do: {:error, :invalid_backend_result}

  defp collect_matches([], _limit, matches, _count), do: {:ok, Enum.reverse(matches)}

  defp collect_matches([%VectorMatch{} = match | rest], limit, acc, count)
       when count < limit do
    case VectorMatch.validate(match) do
      {:ok, match} -> collect_matches(rest, limit, [match | acc], count + 1)
      {:error, :invalid_vector_match} -> {:error, :invalid_backend_result}
    end
  end

  defp collect_matches(_improper_or_over_limit, _limit, _acc, _count),
    do: {:error, :invalid_backend_result}

  defp validate_destroy_result(:ok), do: :ok

  defp validate_destroy_result({:error, reason}) when reason in @destroy_errors,
    do: {:error, reason}

  defp validate_destroy_result({:error, _reason}), do: {:error, :backend_failure}
  defp validate_destroy_result(_result), do: {:error, :invalid_backend_result}
end
