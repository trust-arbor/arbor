defmodule Arbor.Persistence.BufferedStore.Client do
  @moduledoc """
  Named, validated operations for a caller-supervised BufferedStore.

  The store name is the first argument. BufferedStore retains its existing
  worker identity, backend acknowledgement and cache behavior.
  """

  alias Arbor.Persistence.BufferedStore

  @doc """
  Return the code-owned authority mode of a named BufferedStore.

  Callers cannot override whether the store is deliberate ETS-only state or a
  configured backend, nor the backend's durability classification.
  """
  @spec authority_mode(atom()) ::
          {:ok,
           :ephemeral
           | {:backend,
              :volatile | :process_lifetime | :application_restart | :node_restart | :unknown}}
          | {:error, atom()}
  def authority_mode(name) when is_atom(name) do
    BufferedStore.authority_mode(name: name)
  end

  def authority_mode(_name), do: {:error, :invalid_store}

  @doc """
  Return closed hydration health for a named BufferedStore.

  Status payload includes only status, loaded_count, configured_limit, and a
  stable reason atom.
  """
  @spec hydration_status(atom()) ::
          {:ok,
           %{
             status: :ready | :failed | :unavailable,
             loaded_count: non_neg_integer(),
             configured_limit: pos_integer(),
             reason: atom()
           }}
          | {:error, atom()}
  def hydration_status(name) when is_atom(name) do
    BufferedStore.hydration_status(name: name)
  end

  def hydration_status(_name), do: {:error, :invalid_store}

  @doc "Authoritatively read a key through a named BufferedStore."
  @spec authoritative_get(atom(), String.t()) ::
          {:ok, term()} | {:error, :not_found | atom()}
  def authoritative_get(name, key) when is_atom(name) and is_binary(key) do
    BufferedStore.authoritative_get(key, name: name)
  end

  def authoritative_get(_name, _key), do: {:error, :invalid_request}

  @doc "Return a bounded deterministic authoritative key inventory from a named BufferedStore."
  @spec authoritative_list(atom()) :: {:ok, [String.t()]} | {:error, atom()}
  def authoritative_list(name) when is_atom(name) do
    BufferedStore.authoritative_list(name: name)
  end

  def authoritative_list(_name), do: {:error, :invalid_store}

  @doc "Return a bounded deterministic authoritative key inventory matching a prefix."
  @spec authoritative_list_by_prefix(atom(), String.t()) ::
          {:ok, [String.t()]} | {:error, atom()}
  def authoritative_list_by_prefix(name, prefix)
      when is_atom(name) and is_binary(prefix) do
    BufferedStore.authoritative_list_by_prefix(prefix, name: name)
  end

  def authoritative_list_by_prefix(_name, _prefix),
    do: {:error, :invalid_request}

  @doc "Return a bounded deterministic authoritative key/value snapshot."
  @spec authoritative_entries(atom()) ::
          {:ok, [{String.t(), term()}]} | {:error, atom()}
  def authoritative_entries(name) when is_atom(name) do
    BufferedStore.authoritative_entries(name: name)
  end

  def authoritative_entries(_name), do: {:error, :invalid_store}

  @doc """
  Return the authoritative entries whose key or record ID has a given prefix.

  Several selectors form a union. Only matching entries count towards the limit.
  """
  @spec authoritative_entries_matching(atom(), [{:key | :id, String.t()}]) ::
          {:ok, [{String.t(), term()}]} | {:error, atom()}
  def authoritative_entries_matching(name, selectors) when is_atom(name) do
    BufferedStore.authoritative_entries_matching(selectors, name: name)
  end

  def authoritative_entries_matching(_name, _selectors), do: {:error, :invalid_store}

  @doc "Synchronously acknowledge a named BufferedStore put before cache projection."
  @spec acknowledged_put(atom(), String.t(), term()) ::
          {:ok, term()} | {:error, atom()}
  def acknowledged_put(name, key, value)
      when is_atom(name) and is_binary(key) do
    BufferedStore.acknowledged_put(key, value, name: name)
  end

  def acknowledged_put(_name, _key, _value),
    do: {:error, :invalid_request}

  @doc "Synchronously acknowledge a named BufferedStore delete before cache projection."
  @spec acknowledged_delete(atom(), String.t()) :: :ok | {:error, atom()}
  def acknowledged_delete(name, key) when is_atom(name) and is_binary(key) do
    BufferedStore.acknowledged_delete(key, name: name)
  end

  def acknowledged_delete(_name, _key), do: {:error, :invalid_request}

  @doc "Perform acknowledged CAS through a named BufferedStore and update its cache."
  @spec acknowledged_compare_and_swap(
          atom(),
          String.t(),
          :not_found | {:value, term()},
          term()
        ) :: {:ok, term()} | {:error, atom()}
  def acknowledged_compare_and_swap(name, key, expected, replacement)
      when is_atom(name) and is_binary(key) do
    BufferedStore.acknowledged_compare_and_swap(key, expected, replacement, name: name)
  end

  def acknowledged_compare_and_swap(_name, _key, _expected, _replacement),
    do: {:error, :invalid_request}

  @doc "Atomically compare-delete through a named BufferedStore and evict its cache on success."
  @spec acknowledged_compare_and_delete(atom(), String.t(), term()) ::
          :ok | {:error, atom()}
  def acknowledged_compare_and_delete(name, key, expected)
      when is_atom(name) and is_binary(key) do
    BufferedStore.acknowledged_compare_and_delete(key, expected, name: name)
  end

  def acknowledged_compare_and_delete(_name, _key, _expected),
    do: {:error, :invalid_request}
end
