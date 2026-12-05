defmodule Arbor.Security.TestOIDC do
  @moduledoc """
  Test-only JWKS fixtures for consumers of Capabilities' OIDC verifier.

  The cache server remains private to Capabilities. This module is compiled
  and exported only in test builds.
  """

  alias Arbor.Security.OIDC.JwksCache

  @spec put_jwks(map(), map(), pos_integer()) :: :ok | {:error, atom()}
  def put_jwks(provider, jwks, ttl_ms \\ 60_000),
    do: JwksCache.put_fixture(provider, jwks, ttl_ms)

  @spec delete_jwks(map()) :: :ok
  def delete_jwks(provider), do: JwksCache.delete_fixture(provider)
end
