defmodule Arbor.RepoGuards.TrustLlmProbeUriCatalogTest do
  use ExUnit.Case, async: false

  alias Arbor.Contracts.Security.CapabilityUri
  alias Arbor.Security.{UriCatalog, UriRegistry}

  @moduletag :fast

  test "the probe is the only registered LLM prefix in the product composition" do
    providers = Application.fetch_env!(:arbor_capabilities, :uri_registration_providers)
    bootstrap = Application.fetch_env!(:arbor_capabilities, :uri_bootstrap_providers)

    unless Process.whereis(UriRegistry) do
      start_supervised!(
        {UriRegistry,
         start_profile: :full, registration_providers: providers, bootstrap_providers: bootstrap}
      )
    end

    assert is_pid(Process.whereis(UriRegistry))

    for provider <- providers do
      assert :ok = UriCatalog.register_provider(provider)
    end

    llm_prefixes =
      UriCatalog.registered_prefixes()
      |> Enum.filter(fn prefix ->
        match?({:ok, %CapabilityUri{domain: "llm"}}, CapabilityUri.parse(prefix))
      end)

    assert llm_prefixes == ["arbor://llm/opencode_zen/probe"]
  end
end
