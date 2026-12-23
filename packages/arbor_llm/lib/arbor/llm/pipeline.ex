defmodule Arbor.LLM.Pipeline do
  @moduledoc """
  Compose a list of `Arbor.LLM.Plug` modules into a single
  transformation of an `Arbor.LLM.Call`.

  `Arbor.LLM.Adapter.ReqLLM` runs every call through this list:

      [
        Arbor.LLM.Plugs.ResponseLimit,
        Arbor.LLM.Plugs.EvalReplay,
        Arbor.LLM.Plugs.Dispatch,
        Arbor.LLM.Plugs.RateLimitBackoff,
        Arbor.LLM.Plugs.EvalRecord,
        Arbor.LLM.Plugs.Usage
      ]

  `config :arbor_llm, :pipeline` replaces the whole list, for operator
  overrides and test-specific compositions. Two plugs are easy to lose that way:

  - `ResponseLimit`, before `Dispatch`, applies a caller's own
    `:max_response_bytes`. Without it only the 16 MiB default holds.
  - `Usage`, at the end, reports the call's tokens and cost.
  """

  alias Arbor.LLM.Call

  @doc """
  Run `call` through `plugs`, returning the final call.

  Each plug's `call/1` is invoked in order — `through/2` does NOT
  short-circuit on `halted: true`. Halted is a per-plug signal:
  mutating plugs (Replay, Dispatch, Record) match it and pass
  through; observability plugs (StalenessWarn, telemetry) ignore
  it and run. This lets a single pipeline serve both "do the
  work" and "warn me about how this call resolved" without
  needing two passes.
  """
  @spec through(Call.t(), [module()]) :: Call.t()
  def through(%Call{} = call, plugs) when is_list(plugs) do
    Enum.reduce(plugs, call, fn plug, acc -> plug.call(acc) end)
  end
end
