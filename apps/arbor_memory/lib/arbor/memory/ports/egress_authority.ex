defmodule Arbor.Memory.Ports.EgressAuthority do
  @moduledoc """
  Host-supplied authorization before hybrid embedding and selector dispatch.

  Provider selection comes from trusted application configuration, never query
  arguments. Memory can start unbound; a search reaching an unavailable provider
  fails with `:hybrid_search_unavailable`. Each dispatch resolves the binding again.

  The host authorizes the caller, which may differ from the graph owner, for the
  supplied route and unchanged aggregate taint label. Only `:allow` admits a call.
  Other returns refuse egress; callback failures retain the search's existing
  unavailable result. Earlier validation and empty paths retain their precedence.
  """

  alias Arbor.Contracts.Security.Taint

  @type route :: %{
          required(:base_url) => String.t(),
          required(:provider) => String.t(),
          required(:model) => String.t(),
          optional(atom()) => term()
        }

  @callback authorize_egress(String.t(), route(), Taint.t()) ::
              :allow | {:requires_approval, :egress} | {:error, term()}
end
