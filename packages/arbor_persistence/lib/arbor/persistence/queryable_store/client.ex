defmodule Arbor.Persistence.QueryableStore.Client do
  @moduledoc "Generic structured queries for a caller-selected backend."

  alias Arbor.Persistence.{BufferedStore, ContractProviders, Filter, Record}

  @doc "Query records using a Filter."
  @spec query(atom(), module(), Filter.t(), keyword()) ::
          {:ok, [Record.t()]} | {:error, term()}
  def query(name, backend, filter, opts \\ []) do
    if owner_validates_filter?(backend) or ContractProviders.filter?(filter),
      do: backend.query(filter, Keyword.put(opts, :name, name)),
      else: {:error, :invalid_filter}
  end

  @doc "Count records matching a Filter."
  @spec count(atom(), module(), Filter.t(), keyword()) ::
          {:ok, non_neg_integer()} | {:error, term()}
  def count(name, backend, filter, opts \\ []) do
    if owner_validates_filter?(backend) or ContractProviders.filter?(filter),
      do: backend.count(filter, Keyword.put(opts, :name, name)),
      else: {:error, :invalid_filter}
  end

  @doc "Aggregate a numeric field across matching records."
  @spec aggregate(atom(), module(), Filter.t(), atom(), atom(), keyword()) ::
          {:ok, number() | nil} | {:error, term()}
  def aggregate(name, backend, filter, field, operation, opts \\ []) do
    if owner_validates_filter?(backend) or ContractProviders.filter?(filter),
      do: backend.aggregate(filter, field, operation, Keyword.put(opts, :name, name)),
      else: {:error, :invalid_filter}
  end

  # These backends admit the exact Filter under their selected owner's binding.
  # Avoid checking the current global composition before they can select that owner.
  defp owner_validates_filter?(backend) do
    backend in [
      BufferedStore,
      Arbor.Persistence.QueryableStore.Agent,
      Arbor.Persistence.QueryableStore.ETS
    ]
  end
end
