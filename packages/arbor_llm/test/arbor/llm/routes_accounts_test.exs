defmodule Arbor.LLM.RoutesAccountsTest do
  use ExUnit.Case, async: false

  @moduletag :fast

  alias Arbor.Contracts.AI.Capabilities
  alias Arbor.Contracts.LLM.OAuthHealth
  alias Arbor.LLM.{Accounts, ProviderRoutes}
  alias Arbor.LLM.OAuth.Login.{AuthorizationPrompt, DevicePrompt, LoopbackFlow, LoopbackPrompt}

  setup do
    keys = [
      :external_provider_adapters,
      :oauth_store_dir,
      :oauth_refresh_fun,
      :oauth_source_files,
      :oauth_cli_files
    ]

    previous = Map.new(keys, &{&1, Application.fetch_env(:arbor_llm, &1)})

    directory =
      Path.join(System.tmp_dir!(), "route-accounts-#{System.unique_integer([:positive])}")

    File.mkdir_p!(directory)
    Application.put_env(:arbor_llm, :external_provider_adapters, %{})
    Application.put_env(:arbor_llm, :oauth_store_dir, directory)

    sources = %{
      openai: Path.join(directory, "missing-openai.json"),
      xai: Path.join(directory, "missing-xai.json")
    }

    Application.put_env(:arbor_llm, :oauth_source_files, sources)
    Application.put_env(:arbor_llm, :oauth_cli_files, sources)

    Application.put_env(:arbor_llm, :oauth_refresh_fun, fn _, _, _ ->
      flunk("must not refresh")
    end)

    table = :arbor_provider_catalog
    created? = :ets.whereis(table) == :undefined
    if created?, do: :ets.new(table, [:named_table, :set, :public])
    old = :ets.lookup(table, {:catalog, %{}})
    :ets.insert(table, {{:catalog, %{}}, %{}, System.monotonic_time(:millisecond)})

    on_exit(fn ->
      for {key, value} <- previous do
        case value do
          {:ok, value} -> Application.put_env(:arbor_llm, key, value)
          :error -> Application.delete_env(:arbor_llm, key)
        end
      end

      if not created? and :ets.whereis(table) != :undefined do
        :ets.delete(table, {:catalog, %{}})
        Enum.each(old, &:ets.insert(table, &1))
      end

      File.rm_rf!(directory)
    end)

    :ok
  end

  test "registry identity does not consult catalogue readiness or OAuth accounts" do
    before = :ets.tab2list(:arbor_provider_catalog)
    assert "openai" in ProviderRoutes.registry_names()
    refute "openai_oauth" in ProviderRoutes.registry_names()
    refute "xai_oauth" in ProviderRoutes.registry_names()
    assert ProviderRoutes.normalize(:lmstudio) == "lm_studio"
    assert ProviderRoutes.normalize("opencode-free") == "opencode_zen"
    assert ProviderRoutes.normalize("future-route") == "future-route"
    assert ProviderRoutes.registry_member?("opencode-free")
    refute ProviderRoutes.registry_member?("future-route")
    assert_raise FunctionClauseError, fn -> ProviderRoutes.normalize(%{}) end
    assert :ets.tab2list(:arbor_provider_catalog) == before
  end

  test "the retired account operations remain absent from Root" do
    for {function, arity} <- [
          oauth_health: 1,
          oauth_external_auth_payload: 1,
          oauth_model_catalog: 1,
          oauth_model_catalog: 2,
          start_openai_login: 0,
          start_openai_login: 1,
          complete_openai_login: 3,
          start_openai_loopback_login: 0,
          start_openai_loopback_login: 1,
          await_openai_loopback_login: 1,
          await_openai_loopback_login: 2,
          start_xai_device_login: 0,
          complete_xai_device_login: 1
        ] do
      refute function_exported?(Arbor.LLM, function, arity)
    end
  end

  test "route readiness uses exact catalogue names rather than registry aliases" do
    seed_catalog(%{
      "lm_studio" => entry("lm_studio", true),
      "openai" => entry("openai", false),
      "custom-external" => entry("custom-external", true)
    })

    assert ProviderRoutes.ready?(:lm_studio)
    assert ProviderRoutes.status("lm_studio") == :available
    refute ProviderRoutes.ready?(:lmstudio)
    assert ProviderRoutes.status("lmstudio") == :unknown
    assert ProviderRoutes.status("openai") == :unavailable
    assert ProviderRoutes.status("custom-external") == :available
    refute ProviderRoutes.registry_member?("custom-external")
    assert ProviderRoutes.status("unregistered-adapter") == :unknown
    assert ProviderRoutes.ready_names() == ["custom-external", "lm_studio"]
  end

  test "account health accepts mixed-case exact route names while readiness stays exact" do
    for {input, canonical} <- [{"OpenAI_OAuth", "openai_oauth"}, {"XAI_OAUTH", "xai_oauth"}] do
      assert {:ok, %OAuthHealth{route: ^canonical, status: "login_required"}} =
               Accounts.health(input)

      refute ProviderRoutes.ready?(input)
      assert ProviderRoutes.status(input) == :unknown
      assert ProviderRoutes.status(canonical) == :unavailable
    end

    for input <- ["xai", "grok", :openai] do
      assert {:error, _} = Accounts.health(input)
    end

    refute ProviderRoutes.ready?(nil)
    assert ProviderRoutes.status(%{}) == :unknown
  end

  test "catalogue failure cannot turn a registry name into a known unavailable route" do
    seed_catalog(:malformed_catalog)
    assert ProviderRoutes.registry_member?("openai")
    refute ProviderRoutes.ready?("openai")
    assert ProviderRoutes.status("openai") == :unknown
    assert ProviderRoutes.status("openai_oauth") == :unavailable
    assert ProviderRoutes.ready_names() == []
  end

  test "subscription catalogues preserve public non-list option error precedence" do
    for route <- [:openai_oauth, "grok", %{}], options <- [%{}, nil, :invalid] do
      assert Accounts.subscription_catalog(route, options) == {:error, :keyword_options_required}
    end
  end

  test "external auth payload continues to reject every noncanonical atom route" do
    for route <- ["xai_oauth", :XAI_OAUTH, :xai, :openai_oauth, nil, %{}] do
      assert Accounts.external_auth_payload(route) ==
               {:error, :unsupported_oauth_external_auth_route}
    end
  end

  test "manual prompt and legacy completion handles keep the same closed failures" do
    prompt = %AuthorizationPrompt{
      authorize_url: "https://example.invalid",
      handle: "never-issued"
    }

    assert Accounts.complete_openai_login(prompt, "code", "state") ==
             Accounts.complete_openai_login("never-issued", "code", "state")

    assert {:error, _} = Accounts.complete_openai_login(prompt, "code", "state")

    device = %DevicePrompt{
      handle: "never-issued",
      user_code: "code",
      verification_uri: "url",
      verification_uri_complete: nil
    }

    assert Accounts.complete_xai_device_login(device) ==
             Accounts.complete_xai_device_login("never-issued")

    assert {:error, _} = Accounts.complete_xai_device_login(device)
  end

  test "await accepts the existing opaque flow and prompt without exporting the flow module" do
    flow = LoopbackFlow.new(make_ref())
    prompt = %LoopbackPrompt{authorize_url: "https://example.invalid", flow: flow}

    assert Accounts.await_openai_loopback_login(flow, timeout_ms: 1) ==
             Accounts.await_openai_loopback_login(prompt, timeout_ms: 1)

    assert {:error, _} = Accounts.await_openai_loopback_login(flow, timeout_ms: 1)
    assert Accounts.await_openai_loopback_login(:invalid) == {:error, :invalid_loopback_flow}

    assert Accounts.await_openai_loopback_login(flow, :invalid) ==
             {:error, :keyword_options_required}
  end

  defp entry(name, available?),
    do: %{provider: name, available?: available?, capabilities: %Capabilities{}}

  defp seed_catalog(catalog),
    do:
      :ets.insert(
        :arbor_provider_catalog,
        {{:catalog, %{}}, catalog, System.monotonic_time(:millisecond)}
      )
end
