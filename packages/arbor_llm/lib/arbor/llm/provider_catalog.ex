defmodule Arbor.LLM.ProviderCatalog do
  @moduledoc """
  Cached provider catalogue, capabilities and local model inventory.

  This catalogue includes registry providers and configured external adapters,
  but not subscription OAuth routes. `Arbor.LLM.ProviderRoutes` combines its
  availability observations with local subscription health.

  Driven by `Arbor.LLM.ProviderRegistry`, which itself derives provider
  identity / env keys / base URLs from req_llm and per-provider
  capabilities from llm_db. The Catalog adds the availability-check +
  caching layer on top.

  ## Usage

      ProviderCatalog.available()
      # => [{"anthropic", %Capabilities{streaming: true, ...}}, ...]

      ProviderCatalog.get_contract("ollama")
      # => {:ok, %RuntimeContract{...}}

      ProviderCatalog.capabilities("anthropic")
      # => {:ok, %Capabilities{streaming: true, thinking: true, ...}}

      ProviderCatalog.loaded_models(:ollama, "http://localhost:11434")
      # => {:ok, ["granite4.1:3b", ...]}

      ProviderCatalog.classify(:ollama, "granite4.1:3b", ["granite4.1:3b"])
      # => :ok

      ProviderCatalog.refresh()

  Catalog results are cached in ETS with a 5-minute TTL. The check phase
  (env-var lookup / HTTP probe) is what's cached; availability can
  change minute-to-minute as keys are set/unset or servers come up.
  `loaded_models/2` is a separate live query and never uses that cache.
  """

  alias Arbor.Contracts.AI.{Capabilities, RuntimeContract}
  alias Arbor.LLM.{Config, ExternalTerm, Preflight, ProviderRegistry}

  require Logger

  @ets_table :arbor_provider_catalog
  @ttl_ms :timer.minutes(5)

  @doc """
  Returns all available providers as `{provider_string, %Capabilities{}}` tuples.

  Only includes providers whose runtime requirements are currently
  satisfied. Results are cached for #{div(@ttl_ms, 60_000)} minutes.
  """
  @spec available(keyword()) :: [{String.t(), Capabilities.t()}]
  def available(opts \\ []) do
    ensure_table()
    catalog = get_or_refresh(opts)

    catalog
    |> Enum.filter(fn {_provider, entry} -> entry.available? end)
    |> Enum.map(fn {provider, entry} -> {provider, entry.capabilities} end)
  end

  @doc """
  Returns all known providers (including unavailable ones) with their status.

  Useful for `mix arbor.doctor` style diagnostics.
  """
  @spec all(keyword()) :: [
          %{
            provider: String.t(),
            display_name: String.t(),
            type: RuntimeContract.provider_type(),
            available?: boolean(),
            capabilities: Capabilities.t() | nil,
            check_result: {:ok, map()} | {:error, term()}
          }
        ]
  def all(opts \\ []) do
    ensure_table()
    catalog = get_or_refresh(opts)

    Enum.map(catalog, fn {_provider, entry} -> entry end)
    |> Enum.sort_by(& &1.provider)
  end

  @doc """
  Get the RuntimeContract for a specific provider.
  """
  @spec get_contract(String.t()) :: {:ok, RuntimeContract.t()} | {:error, :not_found}
  def get_contract(provider) when is_binary(provider) do
    ensure_table()
    catalog = get_or_refresh([])

    case Map.get(catalog, provider) do
      nil -> {:error, :not_found}
      entry -> {:ok, entry.contract}
    end
  end

  @doc """
  Get capabilities for a specific provider.
  """
  @spec capabilities(String.t()) :: {:ok, Capabilities.t()} | {:error, :not_found}
  def capabilities(provider) when is_binary(provider) do
    ensure_table()
    catalog = get_or_refresh([])

    case Map.get(catalog, provider) do
      nil -> {:error, :not_found}
      entry -> {:ok, entry.capabilities}
    end
  end

  @doc """
  Query a local provider's loaded model IDs now, without using the catalog cache.

  This delegates to the bounded inventory query and returns its result or error
  unchanged. It returns `{:error, :preflight_unavailable}` when the inventory
  helper is not available. No inference request or prompt is sent.
  """
  @spec loaded_models(atom() | String.t(), String.t()) ::
          {:ok, [String.t()]} | {:error, term()}
  def loaded_models(provider, base_url) do
    if Code.ensure_loaded?(Preflight) and function_exported?(Preflight, :loaded_models, 2) do
      Preflight.loaded_models(provider, base_url)
    else
      {:error, :preflight_unavailable}
    end
  end

  @doc """
  Classify a configured local model against live loaded IDs from its provider.

  Ollama requires the configured name or its implicit `:latest` tag. LM Studio
  can report a bare base model, a different loaded quant, or an exact match.
  Returns `:ok`, `:missing`, `:unverified_quant`, or `{:wrong_quant, served}`.
  """
  @spec classify(atom(), String.t(), [String.t()]) :: Preflight.status()
  def classify(provider, model, loaded) do
    Preflight.classify(provider, model, loaded)
  end

  @doc """
  Force a refresh of the provider catalog cache.
  """
  @spec refresh() :: :ok
  def refresh do
    ensure_table()
    refresh_registry(Config.external_provider_adapters([]))
  end

  # ── Cache ──────────────────────────────────────────────────────────

  defp ensure_table do
    if :ets.whereis(@ets_table) == :undefined do
      :ets.new(@ets_table, [:named_table, :set, :public, read_concurrency: true])
    end
  rescue
    ArgumentError -> :ok
  end

  defp get_or_refresh(opts) do
    force = Keyword.get(opts, :force_refresh, false)
    registry = Config.external_provider_adapters(opts)
    key = {:catalog, registry}

    case :ets.lookup(@ets_table, key) do
      [{^key, catalog, timestamp}] when not force ->
        if expired?(timestamp), do: refresh_async(registry)
        catalog

      _ ->
        catalog = discover_all(registry)
        :ets.insert(@ets_table, {key, catalog, System.monotonic_time(:millisecond)})
        catalog
    end
  end

  defp expired?(timestamp) do
    System.monotonic_time(:millisecond) - timestamp > @ttl_ms
  end

  defp refresh_async(registry) do
    Task.start(fn -> refresh_registry(registry) end)
  end

  defp refresh_registry(registry) do
    ensure_table()
    catalog = discover_all(registry)
    :ets.insert(@ets_table, {{:catalog, registry}, catalog, System.monotonic_time(:millisecond)})
    :ok
  end

  # ── Discovery ──────────────────────────────────────────────────────

  defp discover_all(registry) do
    cloud = Enum.map(ProviderRegistry.list_cloud(), &build_cloud_entry/1)
    local = Enum.map(ProviderRegistry.list_local(), &build_local_entry/1)
    keyless = Enum.map(ProviderRegistry.list_keyless(), &build_keyless_entry/1)
    external = registry |> Enum.map(&build_external_entry/1) |> Enum.reject(&is_nil/1)
    entries = cloud ++ local ++ keyless ++ external
    Map.new(entries, fn entry -> {entry.provider, entry} end)
  end

  defp build_cloud_entry(provider) do
    env_key = ProviderRegistry.default_env_key(provider)
    capabilities = ProviderRegistry.capabilities(provider)

    {:ok, contract} =
      RuntimeContract.new(
        provider: provider,
        display_name: ProviderRegistry.display_name(provider),
        type: :api,
        env_vars: List.wrap(env_key && %{name: env_key, required: true}),
        capabilities: capabilities
      )

    check_result = RuntimeContract.check(contract)

    %{
      provider: provider,
      display_name: ProviderRegistry.display_name(provider),
      type: :api,
      available?: match?({:ok, _}, check_result),
      capabilities: capabilities,
      contract: contract,
      check_result: check_result,
      adapter_module: Arbor.LLM.Adapter.ReqLLM
    }
  end

  defp bounded_local_check(provider, base_url) do
    case Preflight.loaded_models(provider, base_url, timeout_ms: 2_000) do
      {:ok, models} -> {:ok, %{loaded_models: length(models)}}
      {:error, reason} -> {:error, ExternalTerm.sanitize(reason)}
    end
  rescue
    exception -> {:error, ExternalTerm.exception(exception)}
  catch
    kind, reason -> {:error, {kind, ExternalTerm.sanitize(reason)}}
  end

  defp build_keyless_entry(provider) do
    capabilities = ProviderRegistry.capabilities(provider)

    {:ok, contract} =
      RuntimeContract.new(
        provider: provider,
        display_name: ProviderRegistry.display_name(provider),
        type: :api,
        env_vars: [],
        capabilities: capabilities
      )

    check_result = RuntimeContract.check(contract)

    %{
      provider: provider,
      display_name: ProviderRegistry.display_name(provider),
      type: :api,
      available?: match?({:ok, _}, check_result),
      capabilities: capabilities,
      contract: contract,
      check_result: check_result,
      adapter_module: Arbor.LLM.Adapter.ReqLLM
    }
  end

  defp build_local_entry(provider) do
    base_url = ProviderRegistry.default_base_url(provider)
    capabilities = ProviderRegistry.capabilities(provider)

    {:ok, contract} =
      RuntimeContract.new(
        provider: provider,
        display_name: ProviderRegistry.display_name(provider),
        type: :local,
        probes: [%{type: :http, url: base_url <> "/models", timeout_ms: 2_000}],
        capabilities: capabilities
      )

    check_result = bounded_local_check(provider, base_url)

    %{
      provider: provider,
      display_name: ProviderRegistry.display_name(provider),
      type: :local,
      available?: match?({:ok, _}, check_result),
      capabilities: capabilities,
      contract: contract,
      check_result: check_result,
      adapter_module: Arbor.LLM.Adapter.ReqLLM
    }
  end

  defp build_external_entry({provider, adapter}) do
    Code.ensure_loaded(adapter)

    if function_exported?(adapter, :runtime_contract, 0) do
      case apply(adapter, :runtime_contract, []) do
        %RuntimeContract{provider: ^provider} = contract ->
          check_result = RuntimeContract.check(contract)

          %{
            provider: contract.provider,
            display_name: contract.display_name,
            type: contract.type,
            available?: match?({:ok, _}, check_result),
            capabilities: contract.capabilities || Capabilities.new(),
            contract: contract,
            check_result: check_result,
            adapter_module: adapter
          }

        _ ->
          nil
      end
    end
  rescue
    e ->
      Logger.warning(
        "ProviderCatalog: error discovering configured external adapter: " <>
          ExternalTerm.inspect(e)
      )

      nil
  catch
    _kind, _reason -> nil
  end
end
