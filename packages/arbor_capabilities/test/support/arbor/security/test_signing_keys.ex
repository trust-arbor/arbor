defmodule Arbor.Security.TestSigningKeys do
  @moduledoc """
  Test-only signing key storage for consumers of Capabilities.

  This module compiles and is Boundary-exported only in test builds.
  """

  alias Arbor.Security.SigningKeyStore

  @doc "Store a test principal's signing and encryption private keys."
  @spec put_keypair(String.t(), binary(), binary()) :: :ok | {:error, term()}
  defdelegate put_keypair(agent_id, signing_private_key, encryption_private_key),
    to: SigningKeyStore,
    as: :put_keypair_fixture

  @doc "Store a test principal's signing private key."
  @spec store(String.t(), binary()) :: :ok | {:error, term()}
  defdelegate store(agent_id, private_key), to: SigningKeyStore, as: :put_fixture

  @doc "Delete a test principal's signing private key."
  @spec delete(String.t()) :: :ok | {:error, term()}
  defdelegate delete(agent_id), to: SigningKeyStore, as: :delete_fixture
end
