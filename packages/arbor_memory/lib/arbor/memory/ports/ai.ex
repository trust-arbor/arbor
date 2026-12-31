defmodule Arbor.Memory.Ports.AI do
  @moduledoc """
  Host-supplied AI operations used by the Memory library.

  A host binds its AI implementation to this port. A standalone Memory library
  has no implicit AI provider; callers keep their existing local fallbacks
  when the port is unavailable.
  """

  @callback generate_text(String.t(), keyword()) ::
              {:ok, term()} | {:error, term()} | :unavailable
  @callback embed(String.t(), keyword()) :: {:ok, term()} | {:error, term()}
  @callback egress_tier_for(atom() | String.t(), String.t() | nil) ::
              Arbor.Contracts.Security.Classification.egress_tier()
end
