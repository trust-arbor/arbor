defmodule Arbor.LLM.Fallback do
  @moduledoc """
  Runs an LLM attempt through an ordered fallback chain.

  `run/3` calls the primary attempt first. If it fails with an eligible
  error, each override is applied to the **original** attempt. An override
  that returns `:no_change` is skipped. The first success is returned;
  otherwise the most recent error is returned. Ineligible errors stop the
  chain without consuming another fallback.

  The required `:do_call` callback receives an attempt and returns
  `{:ok, value}` or `{:error, reason}`. The required `:apply_override`
  callback receives the original attempt and an override map and returns
  `{:ok, attempt}` or `:no_change`. Optional `:eligible?` overrides the
  default `eligible?/1` classifier; optional `:on_fallback` receives the
  original attempt, override and previous error immediately before each
  fallback call. Both callbacks run in the caller process.

  `eligible?/1` accepts transient provider, network, timeout and HTTP
  errors. Authentication, malformed input and context-window overflow
  remain ineligible. A host with additional route-specific errors can
  supply its own `:eligible?` callback to `run/3`.
  """

  @type attempt :: term()
  @type override :: map()
  @type result :: {:ok, term()} | {:error, term()}
  @type opts :: [
          do_call: (attempt() -> result()),
          apply_override: (attempt(), override() -> {:ok, attempt()} | :no_change),
          eligible?: (term() -> boolean()),
          on_fallback: (attempt(), override(), term() -> term())
        ]

  @doc "Runs the primary attempt and any eligible fallback overrides."
  @spec run(attempt(), [override()], opts()) :: result()
  def run(initial_attempt, chain, opts),
    do: Arbor.LLM.FallbackLoop.run(initial_attempt, chain, opts)

  @doc "Returns whether an error is eligible for the default fallback chain."
  @spec eligible?(term()) :: boolean()
  def eligible?(reason), do: Arbor.LLM.Retry.fallback_eligible?(reason)
end
