defmodule Arbor.Security.UriCatalog do
  @moduledoc """
  Public URI prefix catalog for capability resources.

  `canonical_prefixes/0` returns the fixed prefix list without starting the
  registry. `registered_prefixes/0` adds prefixes admitted from configured
  providers. `register_provider/1` asks the registry owner to admit one
  configured provider's immutable prefix projection; callers cannot submit
  arbitrary prefix bytes.

  `Arbor.Security.uri_registered?/1` remains the authorization predicate for
  checking a resource URI against the active catalog. The registry itself is
  private in production.
  """

  alias Arbor.Security.UriRegistry

  @doc "Returns the fixed canonical URI prefixes."
  @spec canonical_prefixes() :: [String.t()]
  defdelegate canonical_prefixes(), to: UriRegistry

  @doc "Returns canonical and runtime-registered provider prefixes."
  @spec registered_prefixes() :: [String.t()]
  defdelegate registered_prefixes(), to: UriRegistry, as: :all_prefixes

  @doc "Registers the immutable URI projection of an admitted provider module."
  @spec register_provider(module()) :: :ok | {:error, term()}
  def register_provider(provider) when is_atom(provider),
    do: UriRegistry.register_provider(provider)

  def register_provider(_provider), do: {:error, :uri_mutation_unauthorized}
end
