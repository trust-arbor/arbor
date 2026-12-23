defmodule Mix.Tasks.Arbor.DoctorLocalProviderTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO

  alias Mix.Tasks.Arbor.Doctor

  defmodule FixtureAdapter do
    @behaviour Arbor.LLM.ProviderAdapter

    @impl true
    def provider, do: "acp"

    @impl true
    def complete(_request, _opts), do: {:error, :fixture_only}
  end

  setup do
    previous_shell = Mix.shell()
    keys = [:lm_studio, :ollama, :external_provider_adapters]
    previous_config = Enum.map(keys, &{&1, Application.fetch_env(:arbor_llm, &1)})
    {:ok, socket} = :socket.open(:inet, :stream, :tcp)

    on_exit(fn ->
      _ = :socket.close(socket)
      Mix.shell(previous_shell)

      Enum.each(previous_config, fn
        {key, {:ok, value}} -> Application.put_env(:arbor_llm, key, value)
        {key, :error} -> Application.delete_env(:arbor_llm, key)
      end)
    end)

    # A bound socket without a listener makes the real provider probe fail on a private port.
    :ok = :socket.bind(socket, %{family: :inet, addr: {127, 0, 0, 1}, port: 0})
    {:ok, %{port: port}} = :socket.sockname(socket)
    server_root = "http://127.0.0.1:#{port}"

    for provider <- [:lm_studio, :ollama] do
      Application.put_env(:arbor_llm, provider, base_url: server_root <> "/v1")
    end

    # Refresh under a fixture registry so the normal catalog keeps its own cache.
    Application.put_env(:arbor_llm, :external_provider_adapters, %{"acp" => FixtureAdapter})
    Mix.shell(Mix.Shell.IO)
    {:ok, server_root: server_root}
  end

  test "unavailable local provider prints an actionable server hint", %{server_root: root} do
    output = capture_io(fn -> Doctor.run(["--refresh"]) end)

    assert output =~ "LM Studio: Start the local server at #{root}"
    refute output =~ root <> "/v1"
    refute output =~ "LM Studio: \n"
  end

  test "verbose output handles a scalar local-provider failure", %{server_root: root} do
    output = capture_io(fn -> Doctor.run(["--refresh", "--verbose"]) end)

    assert output =~ "availability: FAILED"
    assert output =~ "LM Studio: Start the local server at #{root}"
    refute output =~ root <> "/v1"
  end

  test "a ready provider is not enough while its paid calls wait for a budget" do
    budget = Application.fetch_env(:arbor_llm, Arbor.LLM.Plugs.Usage)
    variables = ~w(OPENROUTER_API_KEY ARBOR_DEFAULT_PROVIDER ARBOR_LLM_USAGE_BUDGET_USD)
    variables = Enum.map(variables, &{&1, System.get_env(&1)})

    on_exit(fn ->
      with {:ok, value} <- budget,
           do: Application.put_env(:arbor_llm, Arbor.LLM.Plugs.Usage, value)

      Enum.each(variables, fn
        {name, nil} -> System.delete_env(name)
        {name, value} -> System.put_env(name, value)
      end)
    end)

    Application.delete_env(:arbor_llm, Arbor.LLM.Plugs.Usage)
    System.delete_env("ARBOR_LLM_USAGE_BUDGET_USD")
    System.put_env("OPENROUTER_API_KEY", "fixture-key")

    doctor = fn in_use ->
      System.put_env("ARBOR_DEFAULT_PROVIDER", in_use)
      capture_io(fn -> Doctor.run(["--refresh", "--provider", "openrouter"]) end)
    end

    assert doctor.("openrouter") =~ "Set ARBOR_LLM_USAGE_BUDGET_USD to an amount in US dollars"
    refute doctor.("ollama") =~ "ARBOR_LLM_USAGE_BUDGET_USD"

    System.put_env("ARBOR_LLM_USAGE_BUDGET_USD", "5")
    refute doctor.("openrouter") =~ "ARBOR_LLM_USAGE_BUDGET_USD"
  end
end
