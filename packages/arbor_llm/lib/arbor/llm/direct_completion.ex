defmodule Arbor.LLM.DirectCompletion do
  @moduledoc """
  Complete an LLM request through this library's ReqLLM adapter.

  This forwards unchanged to the existing adapter without selecting a
  configured `Arbor.LLM.Client` or its middleware. The adapter retains its
  deadline and response boundary; its default pipeline performs dispatch and
  sensitivity checks. A host must supply the policy required for live transport.
  """

  alias Arbor.LLM.Request
  alias Arbor.LLM.Response

  @doc "Complete a request using the direct adapter path."
  @spec complete(Request.t(), keyword()) :: {:ok, Response.t()} | {:error, term()}
  def complete(request, opts \\ []), do: Arbor.LLM.Adapter.ReqLLM.complete(request, opts)
end
