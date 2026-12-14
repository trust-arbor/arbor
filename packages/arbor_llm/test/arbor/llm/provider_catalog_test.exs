defmodule Arbor.LLM.ProviderCatalogTest do
  use ExUnit.Case, async: false
  @moduletag :fast

  alias Arbor.Contracts.AI.{Capabilities, RuntimeContract}
  alias Arbor.LLM.ProviderCatalog

  defmodule InventoryFixture do
    import Plug.Conn

    def init(opts), do: opts

    def call(%{method: "GET", path_info: path} = conn, {owner, provider}) do
      send(owner, {:inventory_request, provider, path})

      case {provider, path} do
        {:ollama, ["api", "tags"]} ->
          conn
          |> put_resp_content_type("application/json")
          |> send_resp(200, ~s({"models":[{"name":"fixture:latest"}]}))

        {:ollama, ["v1", "models"]} ->
          send_resp(conn, 200, "")

        _ ->
          send_resp(conn, 404, "")
      end
    end

    def call(conn, _opts), do: send_resp(conn, 404, "")
  end

  # Clean ETS table between tests
  setup do
    if :ets.whereis(:arbor_provider_catalog) != :undefined do
      :ets.delete_all_objects(:arbor_provider_catalog)
    end

    :ok
  end

  describe "available/0" do
    test "returns list of {provider_string, capabilities} tuples" do
      results = ProviderCatalog.available()
      assert is_list(results)

      # Each entry should be a {string, Capabilities} tuple
      for {provider, caps} <- results do
        assert is_binary(provider)
        assert %Capabilities{} = caps
      end
    end

    test "only includes providers whose requirements are met" do
      ollama_url = start_inventory_fixture(:ollama)
      lm_studio_url = start_inventory_fixture(:lm_studio)
      put_llm_env(:ollama, base_url: ollama_url)
      put_llm_env(:lm_studio, base_url: lm_studio_url)

      put_llm_env(:trusted_proxy_endpoints, %{
        "ollama" => [ollama_url],
        "lm_studio" => [lm_studio_url]
      })

      results = ProviderCatalog.available()

      assert {"ollama", %Capabilities{}} = List.keyfind(results, "ollama", 0)
      refute List.keymember?(results, "lm_studio", 0)
      assert_receive {:inventory_request, :ollama, ["api", "tags"]}
      assert_receive {:inventory_request, :lm_studio, ["v1", "models"]}

      for {provider, _caps} <- results do
        assert {:ok, %RuntimeContract{} = contract} = ProviderCatalog.get_contract(provider)

        assert RuntimeContract.available?(contract),
               "#{provider} returned as available but contract check fails"
      end

      assert_receive {:inventory_request, :ollama, ["v1", "models"]}
    end
  end

  describe "all/0" do
    test "returns all known providers including unavailable ones" do
      results = ProviderCatalog.all()
      assert is_list(results)
      assert length(results) >= 9

      # Each entry should have the expected shape
      for entry <- results do
        assert is_binary(entry.provider)
        assert is_binary(entry.display_name)
        assert entry.type in [:api, :cli, :local]
        assert is_boolean(entry.available?)
      end
    end

    test "includes both available and unavailable providers" do
      results = ProviderCatalog.all()
      providers = Enum.map(results, & &1.provider)

      # Core providers should always be listed (even if not available)
      assert "anthropic" in providers
      assert "openai" in providers
      assert "ollama" in providers
      assert "opencode_zen" in providers
    end

    test "opencode_zen is available without an API key" do
      assert {:ok, contract} = ProviderCatalog.get_contract("opencode_zen")
      assert contract.type == :api
      assert contract.env_vars == []
      assert contract.display_name == "OpenCode Zen (free)"

      entry = Enum.find(ProviderCatalog.all(), &(&1.provider == "opencode_zen"))
      assert entry.available?
    end

    test "entries have capabilities" do
      results = ProviderCatalog.all()

      for entry <- results do
        assert %Capabilities{} = entry.capabilities
      end
    end
  end

  describe "get_contract/1" do
    test "returns contract for known provider" do
      assert {:ok, %RuntimeContract{} = contract} = ProviderCatalog.get_contract("anthropic")
      assert contract.provider == "anthropic"
      # Session 6.6 dropped per-provider display_name aliases (was
      # "Anthropic API"); names now come from a small override table
      # or get computed by capitalizing the atom string.
      assert contract.display_name == "Anthropic"
      assert contract.type == :api
    end

    test "returns :not_found for unknown provider" do
      assert {:error, :not_found} = ProviderCatalog.get_contract("nonexistent_provider")
    end

    test "ollama has HTTP probe requirement" do
      assert {:ok, contract} = ProviderCatalog.get_contract("ollama")
      assert contract.type == :local
      assert length(contract.probes) == 1
    end
  end

  describe "capabilities/1" do
    test "returns capabilities for known provider" do
      assert {:ok, %Capabilities{} = caps} = ProviderCatalog.capabilities("anthropic")
      assert caps.streaming == true
      assert caps.thinking == true
      assert caps.tool_calls == true
      assert caps.extended_thinking == true
    end

    test "returns :not_found for unknown provider" do
      assert {:error, :not_found} = ProviderCatalog.capabilities("nonexistent_provider")
    end

    test "ollama has embeddings capability" do
      assert {:ok, caps} = ProviderCatalog.capabilities("ollama")
      assert caps.embeddings == true
    end
  end

  describe "refresh/0" do
    test "forces a cache refresh" do
      # First call populates cache
      _results = ProviderCatalog.available()

      # Refresh should not error
      assert :ok = ProviderCatalog.refresh()

      # Results should still be available after refresh
      results = ProviderCatalog.available()
      assert is_list(results)
    end
  end

  describe "loaded_models/2" do
    test "queries the provider on every call rather than returning the cached catalog" do
      ollama_url = start_inventory_fixture(:ollama)
      put_llm_env(:trusted_proxy_endpoints, %{"ollama" => [ollama_url]})

      assert {:ok, ["fixture:latest"]} = ProviderCatalog.loaded_models(:ollama, ollama_url)
      assert_receive {:inventory_request, :ollama, ["api", "tags"]}

      assert {:ok, ["fixture:latest"]} = ProviderCatalog.loaded_models(:ollama, ollama_url)
      assert_receive {:inventory_request, :ollama, ["api", "tags"]}
    end

    test "passes through the untrusted-origin error without contacting the endpoint" do
      ollama_url = start_inventory_fixture(:ollama)
      put_llm_env(:trusted_proxy_endpoints, %{})

      assert {:error, :endpoint_origin_not_trusted} =
               ProviderCatalog.loaded_models(:ollama, ollama_url)

      refute_receive {:inventory_request, :ollama, ["api", "tags"]}
    end
  end

  describe "classify/3" do
    test "preserves local provider model and quant matching" do
      assert ProviderCatalog.classify(:ollama, "model", ["model:latest"]) == :ok
      assert ProviderCatalog.classify(:ollama, "model:other", ["model:latest"]) == :missing

      assert ProviderCatalog.classify(:lm_studio, "model@q4", ["model@q8"]) ==
               {:wrong_quant, "model@q8"}

      assert ProviderCatalog.classify(:lm_studio, "model@q4", ["model"]) ==
               :unverified_quant
    end
  end

  describe "caching" do
    test "subsequent calls return cached results" do
      # Two calls should return the same data
      results1 = ProviderCatalog.all()
      results2 = ProviderCatalog.all()
      assert results1 == results2
    end

    test "force_refresh bypasses cache" do
      _results1 = ProviderCatalog.all()
      results2 = ProviderCatalog.all(force_refresh: true)
      assert is_list(results2)
    end
  end

  defp start_inventory_fixture(provider) do
    ref = {__MODULE__, make_ref()}

    start_supervised!(
      {Plug.Cowboy,
       scheme: :http,
       plug: {InventoryFixture, {self(), provider}},
       ref: ref,
       ip: {127, 0, 0, 1},
       port: 0}
    )

    "http://127.0.0.1:#{:ranch.get_port(ref)}/v1"
  end

  defp put_llm_env(key, value) do
    original = Application.fetch_env(:arbor_llm, key)

    on_exit(fn ->
      case original do
        {:ok, value} -> Application.put_env(:arbor_llm, key, value)
        :error -> Application.delete_env(:arbor_llm, key)
      end
    end)

    Application.put_env(:arbor_llm, key, value)
  end
end
