defmodule Arbor.Memory.Ports.RelationshipPersistence do
  @moduledoc """
  Host-supplied durable relationship operations for Memory.

  Records cross this boundary as plain maps, with no Persistence schema or Repo
  values. The host provider owns tenant isolation, bounded reads, and durable
  deletion. Memory checks returned shapes before converting records to its own
  relationship type.

  A standalone Memory library can start without a provider. Relationship
  operations then fail with `{:error, :backend_failure}`. Arbor binds its
  Persistence facade explicitly at the product host.
  """

  @type result_error :: {:error, term()}

  @callback put_relationship(String.t(), map()) :: {:ok, map()} | result_error()
  @callback fetch_relationship(String.t(), String.t()) :: {:ok, map()} | result_error()
  @callback fetch_relationship_by_name(String.t(), String.t()) ::
              {:ok, map()} | result_error()

  @callback list_relationships(String.t(), keyword()) :: {:ok, [map()]} | result_error()
  @callback update_relationship(String.t(), String.t(), map()) :: {:ok, map()} | result_error()
  @callback delete_relationship(String.t(), String.t()) :: :ok | result_error()
  @callback touch_relationship(String.t(), String.t()) :: {:ok, map()} | result_error()
  @callback count_relationships(String.t()) :: {:ok, non_neg_integer()} | result_error()
  @callback fetch_primary_relationship(String.t()) :: {:ok, map()} | result_error()
  @callback delete_all_relationships(String.t()) :: :ok | result_error()
  @callback relationships_absent?(String.t()) :: {:ok, boolean()} | result_error()
end
