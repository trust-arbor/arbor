defmodule Arbor.LLM.DirectCompletionPublicSurfaceTest do
  use ExUnit.Case, async: true

  alias Arbor.LLM.DirectCompletion
  alias Arbor.LLM.Request

  @moduletag :fast

  test "direct completion exposes one operation and keeps the adapter path" do
    assert Code.ensure_loaded?(DirectCompletion)
    assert DirectCompletion.__info__(:functions) == [complete: 1, complete: 2]

    {:ok, {DirectCompletion, [imports: imports]}} =
      DirectCompletion
      |> :code.which()
      |> :beam_lib.chunks([:imports])

    assert {Arbor.LLM.Adapter.ReqLLM, :complete, 2} in imports
    refute Enum.any?(imports, fn {module, _, _} -> module == Arbor.LLM.Client end)
  end

  test "invalid requests and deadlines fail before any transport" do
    assert {:error, :invalid_req_llm_completion_request} = DirectCompletion.complete(nil)

    assert {:error, {:invalid_timeout, {1, 900_000}}} =
             DirectCompletion.complete(%Request{receive_timeout: 0})
  end
end
