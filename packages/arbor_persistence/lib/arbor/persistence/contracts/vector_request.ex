defmodule Arbor.Persistence.Contracts.VectorRequest do
  @moduledoc """
  Pure caller admission for strict vector operations.

  A host validates requests here before selecting a vector provider. The
  returned operation, identity, query, and options are the canonical values
  used for backend dispatch. This module does not start or call a backend.
  """

  alias Arbor.Contracts.Persistence.{VectorMatch, VectorOperation, VectorRecord}

  @default_list_limit 100
  @max_list_limit 1_000
  @default_search_limit 20
  @max_search_limit 1_000
  @fetch_option_keys [:include_tombstone]
  @list_option_keys [:category, :source_namespace, :include_tombstones, :limit]
  @search_option_keys [
    :model_id,
    :dimensions,
    :encoding,
    :category,
    :source_namespace,
    :threshold,
    :limit
  ]

  @type request_error :: :invalid_request | :tenant_mismatch
  @type search_category_mode :: :allow_nil_category | :require_non_nil_category

  @doc "Validate a mutation's caller, exact operation, tenant, and empty options."
  @spec mutation(term(), term(), term()) ::
          {:ok, VectorOperation.t()} | {:error, request_error()}
  def mutation(agent_id, operation, opts) do
    with {:ok, operation} <- validate_operation_for_agent(agent_id, operation),
         {:ok, %{}} <- normalize_options(opts, []) do
      {:ok, operation}
    end
  end

  @doc "Validate an exact-agent destruction request and empty options."
  @spec destroy(term(), term()) :: :ok | {:error, :invalid_request}
  def destroy(agent_id, opts) do
    with :ok <- validate_agent_id(agent_id),
         {:ok, %{}} <- normalize_options(opts, []) do
      :ok
    end
  end

  @doc "Validate a logical identity and normalize tombstone options."
  @spec fetch(term(), term(), term(), term()) ::
          {:ok, VectorRecord.identity(), keyword()} | {:error, :invalid_request}
  def fetch(agent_id, source_namespace, source_key, opts) do
    with {:ok, identity} <- validate_identity(agent_id, source_namespace, source_key),
         {:ok, backend_opts} <- normalize_fetch_options(opts) do
      {:ok, identity, backend_opts}
    end
  end

  @doc "Validate a list caller and normalize filters, tombstone mode, and limit."
  @spec list(term(), term()) :: {:ok, keyword()} | {:error, :invalid_request}
  def list(agent_id, opts) do
    with :ok <- validate_agent_id(agent_id),
         {:ok, backend_opts} <- normalize_list_options(opts) do
      {:ok, backend_opts}
    end
  end

  @doc """
  Validate a vector search and normalize its query and options.

  The exact-category mode requires a non-nil category after the usual search
  normalization, preserving the ordinary validation order.
  """
  @spec search(term(), term(), term(), search_category_mode()) ::
          {:ok, [float()], keyword()} | {:error, :invalid_request}
  def search(agent_id, vector, opts, category_mode \\ :allow_nil_category)

  def search(agent_id, vector, opts, category_mode)
      when category_mode in [:allow_nil_category, :require_non_nil_category] do
    with :ok <- validate_agent_id(agent_id),
         {:ok, normalized_vector} <- normalize_query_vector(vector),
         {:ok, backend_opts} <- normalize_search_options(opts, category_mode) do
      {:ok, normalized_vector, backend_opts}
    end
  end

  def search(_agent_id, _vector, _opts, _category_mode), do: {:error, :invalid_request}

  defp validate_operation_for_agent(agent_id, operation) do
    with :ok <- validate_agent_id(agent_id),
         {:ok, operation} <- VectorOperation.validate(operation),
         true <- VectorOperation.agent_id(operation) == agent_id do
      {:ok, operation}
    else
      false -> {:error, :tenant_mismatch}
      {:error, :invalid_vector_operation} -> {:error, :invalid_request}
      {:error, :invalid_request} = error -> error
    end
  end

  defp validate_identity(agent_id, source_namespace, source_key) do
    case VectorRecord.validate_identity(agent_id, source_namespace, source_key) do
      {:ok, identity} -> {:ok, identity}
      {:error, :invalid_vector_identity} -> {:error, :invalid_request}
    end
  end

  defp validate_agent_id(agent_id) do
    max_bytes = VectorRecord.limits().agent_id_bytes

    if valid_text?(agent_id, max_bytes), do: :ok, else: {:error, :invalid_request}
  end

  defp normalize_query_vector(vector) do
    case VectorRecord.normalize_vector(vector) do
      {:ok, normalized} -> {:ok, normalized}
      {:error, :invalid_vector} -> {:error, :invalid_request}
    end
  end

  defp normalize_fetch_options(opts) do
    with {:ok, values} <- normalize_options(opts, @fetch_option_keys),
         include_tombstone = Map.get(values, :include_tombstone, false),
         true <- is_boolean(include_tombstone) do
      {:ok, [include_tombstone: include_tombstone]}
    else
      _invalid -> {:error, :invalid_request}
    end
  end

  defp normalize_list_options(opts) do
    with {:ok, values} <- normalize_options(opts, @list_option_keys),
         category = Map.get(values, :category),
         source_namespace = Map.get(values, :source_namespace),
         include_tombstones = Map.get(values, :include_tombstones, false),
         limit = Map.get(values, :limit, @default_list_limit),
         true <- valid_optional_text?(category, VectorRecord.limits().category_bytes),
         true <-
           valid_optional_text?(source_namespace, VectorRecord.limits().source_namespace_bytes),
         true <- is_boolean(include_tombstones),
         true <- valid_limit?(limit, @max_list_limit) do
      {:ok,
       [
         category: category,
         source_namespace: source_namespace,
         include_tombstones: include_tombstones,
         limit: limit
       ]}
    else
      _invalid -> {:error, :invalid_request}
    end
  end

  defp normalize_search_options(opts, category_mode)
       when category_mode in [:allow_nil_category, :require_non_nil_category] do
    with {:ok, values} <- normalize_options(opts, @search_option_keys),
         {:ok, model_id} <- Map.fetch(values, :model_id),
         {:ok, dimensions} <- Map.fetch(values, :dimensions),
         {:ok, encoding} <- Map.fetch(values, :encoding),
         category = Map.get(values, :category),
         source_namespace = Map.get(values, :source_namespace),
         threshold = Map.get(values, :threshold),
         limit = Map.get(values, :limit, @default_search_limit),
         true <- valid_limit?(limit, @max_search_limit),
         {:ok, {model_id, dimensions, encoding, category}} <-
           VectorRecord.validate_search_descriptor(model_id, dimensions, encoding, category),
         true <-
           valid_optional_text?(source_namespace, VectorRecord.limits().source_namespace_bytes),
         {:ok, threshold} <- normalize_search_threshold(threshold),
         backend_opts =
           [
             model_id: model_id,
             dimensions: dimensions,
             encoding: encoding,
             category: category,
             source_namespace: source_namespace,
             threshold: threshold,
             limit: limit
           ],
         :ok <- require_category_mode(backend_opts, category_mode) do
      {:ok, backend_opts}
    else
      _invalid -> {:error, :invalid_request}
    end
  end

  defp require_category_mode(_backend_opts, :allow_nil_category), do: :ok

  defp require_category_mode(backend_opts, :require_non_nil_category) do
    case Keyword.fetch!(backend_opts, :category) do
      category when is_binary(category) -> :ok
      _nil_or_invalid -> :error
    end
  end

  defp normalize_search_threshold(nil), do: {:ok, nil}

  defp normalize_search_threshold(threshold) do
    case VectorMatch.normalize_similarity(threshold) do
      {:ok, normalized} -> {:ok, normalized}
      {:error, :invalid_similarity} -> {:error, :invalid_request}
    end
  end

  defp normalize_options(opts, allowed_keys) when is_list(opts) do
    collect_options(opts, allowed_keys, %{}, 0)
  end

  defp normalize_options(_opts, _allowed_keys), do: {:error, :invalid_request}

  defp collect_options([], _allowed_keys, values, _count), do: {:ok, values}

  defp collect_options(_remaining, allowed_keys, _values, count)
       when count >= length(allowed_keys),
       do: {:error, :invalid_request}

  defp collect_options([{key, value} | rest], allowed_keys, values, count)
       when is_atom(key) and not is_nil(key) do
    if key in allowed_keys and not Map.has_key?(values, key) do
      collect_options(rest, allowed_keys, Map.put(values, key, value), count + 1)
    else
      {:error, :invalid_request}
    end
  end

  defp collect_options(_improper, _allowed_keys, _values, _count),
    do: {:error, :invalid_request}

  defp valid_optional_text?(nil, _max_bytes), do: true
  defp valid_optional_text?(value, max_bytes), do: valid_text?(value, max_bytes)

  defp valid_text?(value, max_bytes) when is_binary(value) do
    byte_size(value) > 0 and byte_size(value) <= max_bytes and String.valid?(value) and
      String.trim(value) != ""
  end

  defp valid_text?(_value, _max_bytes), do: false

  defp valid_limit?(limit, max), do: is_integer(limit) and limit > 0 and limit <= max
end
