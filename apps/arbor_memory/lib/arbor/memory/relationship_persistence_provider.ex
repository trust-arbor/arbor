defmodule Arbor.Memory.RelationshipPersistenceProvider do
  @moduledoc false

  @callbacks [
    put_relationship: 2,
    fetch_relationship: 2,
    fetch_relationship_by_name: 2,
    list_relationships: 2,
    update_relationship: 3,
    delete_relationship: 2,
    touch_relationship: 2,
    count_relationships: 1,
    fetch_primary_relationship: 1,
    delete_all_relationships: 1,
    relationships_absent?: 1
  ]

  @type result_kind :: :record | :records | :count | :boolean | :unit

  @spec resolve() :: {:ok, module()} | {:error, :backend_failure}
  def resolve do
    case Application.fetch_env(:arbor_memory, :relationship_provider) do
      {:ok, provider} when is_atom(provider) and not is_nil(provider) ->
        if valid_provider?(provider), do: {:ok, provider}, else: {:error, :backend_failure}

      _missing_or_invalid ->
        {:error, :backend_failure}
    end
  end

  @spec call(module(), atom(), [term()], result_kind()) ::
          {:ok, map() | [map()] | non_neg_integer() | boolean()} | :ok | {:error, term()}
  def call(provider, callback, args, kind)
      when is_atom(provider) and is_atom(callback) and is_list(args) do
    if Keyword.get(@callbacks, callback) == length(args) do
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

  defp validate_result({:ok, record}, :record) do
    if valid_record?(record), do: {:ok, record}, else: {:error, :backend_failure}
  end

  defp validate_result({:ok, records}, :records) when is_list(records) do
    if Enum.all?(records, &valid_record?/1),
      do: {:ok, records},
      else: {:error, :backend_failure}
  end

  defp validate_result({:ok, count}, :count) when is_integer(count) and count >= 0,
    do: {:ok, count}

  defp validate_result({:ok, value}, :boolean) when is_boolean(value), do: {:ok, value}
  defp validate_result(:ok, :unit), do: :ok
  defp validate_result(_invalid, _kind), do: {:error, :backend_failure}

  defp valid_record?(record) when is_map(record) and not is_struct(record) do
    id = Map.get(record, :id) || Map.get(record, "id")
    name = Map.get(record, :name) || Map.get(record, "name")
    is_binary(id) and byte_size(id) > 0 and is_binary(name) and byte_size(name) > 0
  end

  defp valid_record?(_invalid), do: false

  defp valid_provider?(provider) do
    Code.ensure_loaded?(provider) and
      Enum.all?(@callbacks, fn {callback, arity} ->
        function_exported?(provider, callback, arity)
      end)
  rescue
    _error -> false
  catch
    _kind, _reason -> false
  end
end
