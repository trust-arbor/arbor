defmodule Arbor.Memory.Ports.PrivateAuthority do
  @moduledoc """
  Host-supplied authority for private conversation, goal, and relationship data.

  The host checks live read and write admission and signs or verifies durable
  provenance. Memory supplies no authority when this port is unbound. A caller
  cannot choose the provider through a private operation argument.

  Arbor binds `Arbor.Security.MemoryAccess` at the product host. A standalone Memory
  library can start without a provider; private operations then fail closed.
  """

  @type error_result :: {:error, term()}

  @callback authorize_private_memory_turn(term(), :read | :write) ::
              {:ok, map()} | error_result()

  @callback attest_private_memory_record(term(), map()) :: {:ok, map()} | error_result()
  @callback verify_private_memory_record(map(), map()) :: :ok | error_result()
  @callback attest_private_memory_source(term(), map()) :: {:ok, map()} | error_result()
  @callback verify_private_memory_source(map(), map()) :: :ok | error_result()

  @callback attest_private_memory_record_from_source(term(), map(), map(), map()) ::
              {:ok, map()} | error_result()

  @callback attest_private_goal_snapshot(term(), map()) :: {:ok, map()} | error_result()
  @callback verify_private_goal_snapshot(map(), map()) :: :ok | error_result()
  @callback attest_private_relationship_snapshot(term(), map()) ::
              {:ok, map()} | error_result()

  @callback verify_private_relationship_snapshot(map(), map()) :: :ok | error_result()
end
