defmodule Arbor.Security.TestSigningKeys do
  @moduledoc """
  Test-only signing keypair storage for consumers of Capabilities.

  This module compiles and is Boundary-exported only in test builds.
  """

  alias Arbor.Security.SigningKeyStore

  @doc "Store a test principal's signing and encryption private keys."
  @spec put_keypair(String.t(), binary(), binary()) :: :ok | {:error, term()}
  defdelegate put_keypair(agent_id, signing_private_key, encryption_private_key),
    to: SigningKeyStore,
    as: :put_keypair_fixture
end
