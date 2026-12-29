defmodule Arbor.LLM.ProviderRoutes do
  @moduledoc """
  Provider identity and current route-readiness observations.

  `registry_names/0`, `normalize/1` and `registry_member?/1` use the provider
  registry without checking credentials or making network requests. Registry
  names exclude host-configured external adapters and subscription OAuth routes.

  `ready?/1`, `status/1` and `ready_names/0` combine the cached provider catalogue
  (including configured external adapters) with local subscription OAuth health.
  Readiness uses exact names rather than registry alias normalization. It is an
  observation for selection and fallback, not authorization or identity proof.
  Catalogue observations retain their five-minute cache and refresh behavior;
  results across providers are not an atomic snapshot or a promise of dispatch.
  """

  alias Arbor.LLM.OAuth
  alias Arbor.LLM.ProviderCatalog
  alias Arbor.LLM.ProviderRegistry

  @doc """
  All known provider names, without credential or availability filtering.

  This catalog performs no network calls and does not authorize model access.
  It includes the implicit catalog routes supported by Client adapter lookup.
  """
  @spec registry_names() :: [String.t()]
  def registry_names, do: ProviderRegistry.list()

  @doc """
  Fold a provider atom or string onto its canonical name.

  Unknown names pass through unchanged as strings. This does not check route
  availability or authorize a request.
  """
  @spec normalize(atom() | String.t()) :: String.t()
  defdelegate normalize(provider), to: ProviderRegistry, as: :normalize

  @doc """
  Whether a provider name is in the catalog, regardless of availability.

  Accepted aliases use the same normalization as `normalize/1`.
  """
  @spec registry_member?(atom() | String.t()) :: boolean()
  defdelegate registry_member?(provider), to: ProviderRegistry, as: :known?

  @doc """
  Whether a provider route can be called from this host right now.

  Two kinds of route exist: catalog providers (`"openai"`, `"xai"`, `"ollama"`,
  `"openrouter"`, `"acp"`, …) are available when `Arbor.LLM.ProviderCatalog`
  reports them so (key present / local server reachable / ACP agent installed),
  and the subscription OAuth routes (`"openai_oauth"`, `"xai_oauth"`) are
  available when `Arbor.LLM.Accounts.health/1` reports `status: "ready"`. Unknown names are
  unavailable. Never raises; a failing check is `false`.
  """
  @spec ready?(String.t() | atom()) :: boolean()
  def ready?(provider) when is_atom(provider) and not is_nil(provider),
    do: ready?(Atom.to_string(provider))

  def ready?(provider) when provider in ["openai_oauth", "xai_oauth"] do
    case OAuth.health(provider) do
      {:ok, %{status: "ready"}} -> true
      _other -> false
    end
  rescue
    _ -> false
  catch
    _, _ -> false
  end

  def ready?(provider) when is_binary(provider) do
    Enum.any?(ProviderCatalog.available(), fn {name, _caps} -> name == provider end)
  rescue
    _ -> false
  catch
    _, _ -> false
  end

  def ready?(_provider), do: false

  @doc """
  Route status for call-time fallback decisions: `:available`, `:unavailable`
  (a route this host knows about but cannot call right now), or `:unknown`
  (not a catalog or OAuth route at all — e.g. a caller-registered adapter).
  Fallback logic must leave `:unknown` routes alone: the catalog cannot vouch
  for them either way, and rerouting them breaks custom adapters.
  """
  @spec status(String.t() | atom()) :: :available | :unavailable | :unknown
  def status(provider) when is_atom(provider) and not is_nil(provider),
    do: status(Atom.to_string(provider))

  def status(provider) when is_binary(provider) do
    cond do
      ready?(provider) -> :available
      provider in ["openai_oauth", "xai_oauth"] -> :unavailable
      known_catalog_provider?(provider) -> :unavailable
      true -> :unknown
    end
  end

  def status(_provider), do: :unknown

  defp known_catalog_provider?(provider) do
    Enum.any?(ProviderCatalog.all(), fn
      %{provider: name} -> name == provider
      {name, _caps} -> name == provider
      _ -> false
    end)
  rescue
    _ -> false
  catch
    _, _ -> false
  end

  @doc "Names of every provider route `ready?/1` would accept right now."
  @spec ready_names() :: [String.t()]
  def ready_names do
    catalog =
      try do
        Enum.map(ProviderCatalog.available(), fn {name, _caps} -> name end)
      rescue
        _ -> []
      catch
        _, _ -> []
      end

    oauth = Enum.filter(["openai_oauth", "xai_oauth"], &ready?/1)
    Enum.sort(Enum.uniq(catalog ++ oauth))
  end
end
