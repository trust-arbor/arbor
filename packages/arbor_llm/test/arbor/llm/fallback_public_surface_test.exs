defmodule Arbor.LLM.FallbackPublicSurfaceTest do
  use ExUnit.Case, async: true

  alias Arbor.LLM.Fallback

  @moduletag :fast

  test "the public facade exposes only the fallback operation and classifier" do
    assert Enum.sort(Fallback.__info__(:functions)) == [eligible?: 1, run: 3]
  end

  test "run preserves skipped entries and callback order" do
    parent = self()
    initial = %{model: "primary"}

    do_call = fn attempt ->
      send(parent, {:call, attempt.model})

      case attempt.model do
        "primary" -> {:error, :timeout}
        "fallback" -> {:ok, :served}
      end
    end

    apply_override = fn attempt, override ->
      send(parent, {:override, override})

      case override do
        %{model: model} -> {:ok, %{attempt | model: model}}
        _ -> :no_change
      end
    end

    on_fallback = fn _attempt, override, last_error ->
      send(parent, {:fallback, override.model, last_error})
    end

    assert {:ok, :served} =
             Fallback.run(initial, [%{unrelated: true}, %{model: "fallback"}],
               do_call: do_call,
               apply_override: apply_override,
               on_fallback: on_fallback
             )

    assert {:messages,
            [
              {:call, "primary"},
              {:override, %{unrelated: true}},
              {:override, %{model: "fallback"}},
              {:fallback, "fallback", {:error, :timeout}},
              {:call, "fallback"}
            ]} = Process.info(self(), :messages)
  end

  test "eligible? admits transient errors and refuses auth and oversized context" do
    assert Fallback.eligible?(:timeout)
    assert Fallback.eligible?({:http_status, 503})
    refute Fallback.eligible?(:bad_auth)

    refute Fallback.eligible?(%Arbor.LLM.ProviderError{
             message: "context too large",
             retryable: true,
             context_window_exceeded: true
           })
  end
end
