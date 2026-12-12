defmodule Arbor.LLM.DispatcherTest do
  @moduledoc """
  Unit tests for the host-configured dispatcher port.
  """

  use ExUnit.Case, async: false
  @moduletag :fast

  alias Arbor.LLM.Dispatcher

  setup do
    previous = Application.fetch_env(:arbor_llm, :llm_dispatcher)

    on_exit(fn ->
      case previous do
        {:ok, implementation} ->
          Application.put_env(:arbor_llm, :llm_dispatcher, implementation)

        :error ->
          Application.delete_env(:arbor_llm, :llm_dispatcher)
      end
    end)

    :ok
  end

  defmodule FakeDispatcher do
    @moduledoc false
    @behaviour Arbor.LLM.Dispatcher

    @impl true
    def dispatch(_request, opts) do
      {:ok, %Arbor.LLM.Response{text: "fake from dispatcher", raw: %{opts: opts}}}
    end
  end

  describe "impl/0" do
    test "respects Application env override" do
      Application.put_env(:arbor_llm, :llm_dispatcher, FakeDispatcher)

      assert Dispatcher.impl() == FakeDispatcher
    end
  end

  describe "dispatch/2 — convenience wrapper" do
    test "fails closed without a configured implementation" do
      Application.delete_env(:arbor_llm, :llm_dispatcher)

      request = %Arbor.LLM.Request{model: "any", messages: []}
      assert Dispatcher.impl() == nil
      assert Dispatcher.dispatch(request) == {:error, :llm_dispatcher_unavailable}
    end

    test "fails closed when the configured module lacks dispatch/2" do
      Application.put_env(:arbor_llm, :llm_dispatcher, String)

      request = %Arbor.LLM.Request{model: "any", messages: []}
      assert Dispatcher.dispatch(request) == {:error, :llm_dispatcher_unavailable}
    end

    test "routes through the configured implementation" do
      Application.put_env(:arbor_llm, :llm_dispatcher, FakeDispatcher)

      request = %Arbor.LLM.Request{model: "any", messages: []}
      assert {:ok, response} = Dispatcher.dispatch(request, foo: :bar)
      assert response.text == "fake from dispatcher"
      assert response.raw.opts == [foo: :bar]
    end
  end

  # Host implementations own their behaviour-conformance tests.
end
