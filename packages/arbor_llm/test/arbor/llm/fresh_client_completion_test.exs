defmodule Arbor.LLM.FreshClientCompletionTest do
  use ExUnit.Case, async: false

  alias Arbor.LLM
  alias Arbor.LLM.{Client, Message, Request, Response}
  alias Arbor.LLM.TestSupport.TransportContract

  @moduletag :fast
  @moduletag :security_regression
  @provider "fresh_client_completion_fixture"
  @model "fixture-model"

  defmodule EnvironmentAdapter do
    @behaviour Arbor.LLM.ProviderAdapter

    @impl true
    def provider, do: "fresh_client_completion_fixture"

    def available?, do: true

    @impl true
    def complete(_request, opts) do
      send(Application.fetch_env!(:arbor_llm, :fresh_client_test_observer), {:environment, opts})
      {:ok, %Response{text: "environment", finish_reason: :stop, raw: %{}}}
    end
  end

  defmodule CachedAdapter do
    @behaviour Arbor.LLM.ProviderAdapter

    @impl true
    def provider, do: "fresh_client_completion_fixture"

    @impl true
    def complete(_request, _opts) do
      send(Application.fetch_env!(:arbor_llm, :fresh_client_test_observer), :cached)
      {:ok, %Response{text: "cached", finish_reason: :stop, raw: %{}}}
    end
  end

  setup do
    keys = [:external_provider_adapters, :fresh_client_test_observer]
    previous_env = Enum.map(keys, &{&1, Application.fetch_env(:arbor_llm, &1)})
    previous_client = :persistent_term.get({Client, :default_client}, :missing)

    on_exit(fn ->
      Enum.each(previous_env, fn
        {key, {:ok, value}} -> Application.put_env(:arbor_llm, key, value)
        {key, :error} -> Application.delete_env(:arbor_llm, key)
      end)

      case previous_client do
        :missing -> LLM.clear_provider_client()
        client -> :persistent_term.put({Client, :default_client}, client)
      end
    end)

    Application.put_env(:arbor_llm, :external_provider_adapters, %{
      @provider => EnvironmentAdapter
    })

    Application.put_env(:arbor_llm, :fresh_client_test_observer, self())
    TransportContract.setup([TransportContract.route(@provider, @model, :public, nil)])
    :ok
  end

  test "fresh completion selects the current environment adapter and forwards the timeout" do
    assert :ok =
             LLM.configure_provider_client(
               adapters: %{@provider => CachedAdapter},
               default_provider: @provider
             )

    assert {:ok, %Response{text: "environment"}} =
             LLM.complete_with_fresh_client(request(), 1_234)

    assert_receive {:environment, opts}
    assert opts[:timeout_ms] == 1_234
    assert opts[:receive_timeout] == 1_234
    refute_receive :cached
  end

  test "fresh completion still denies a destination outside the host policy" do
    denied = %{request() | model: "denied-model"}

    assert {:error, {:sensitivity_blocked, :destination_disallowed}} =
             LLM.complete_with_fresh_client(denied, 1_234)

    refute_receive {:environment, _opts}
  end

  defp request do
    %Request{
      provider: @provider,
      model: @model,
      messages: [%Message{role: :user, content: "fixture prompt"}]
    }
  end
end
