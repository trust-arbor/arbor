defmodule Arbor.Memory.Ports.VectorPersistence do
  @moduledoc """
  Host-supplied strict-vector persistence operations used by Memory.

  The provider is a trusted security boundary. It must enforce the same tenant,
  scope, receipt, tombstone, collection, and result checks as the product's
  `Arbor.Persistence.VectorBoundary`. Memory validates requests before selecting
  a provider and checks receipt binding, result shape, and collection bounds
  before decoding. Those checks do not replace the provider's security checks.
  A host must not bind an arbitrary untrusted module to this port.

  A standalone Memory library has no implicit vector provider. Valid requests
  return `{:error, :unsupported}` when no provider is configured; an explicitly
  invalid configuration returns `{:error, :backend_failure}`.
  """

  alias Arbor.Contracts.Persistence.{VectorMatch, VectorOperation, VectorReceipt, VectorRecord}

  @callback execute_vector_operation(String.t(), VectorOperation.t(), keyword()) ::
              {:ok, VectorReceipt.t()} | {:error, atom()}

  @callback reconcile_vector_operation(String.t(), VectorOperation.t(), keyword()) ::
              {:ok, VectorReceipt.t() | :absent} | {:error, atom()}

  @callback fetch_vector_record(String.t(), String.t(), String.t(), keyword()) ::
              {:ok, VectorRecord.t()} | {:error, atom()}

  @callback list_vector_records(String.t(), keyword()) ::
              {:ok, [VectorRecord.t()]} | {:error, atom()}

  @callback search_vector_records(String.t(), term(), keyword()) ::
              {:ok, [VectorMatch.t()]} | {:error, atom()}

  @callback destroy_vector_agent(String.t(), keyword()) :: :ok | {:error, atom()}
end
