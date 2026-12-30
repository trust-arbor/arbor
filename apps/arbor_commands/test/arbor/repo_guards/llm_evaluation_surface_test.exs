defmodule Arbor.RepoGuards.LLMEvaluationSurfaceTest do
  use ExUnit.Case, async: true

  @moduletag :fast
  @operations [preflight: 1, preflight: 2, subject: 1, subject_names: 0]
  @retired [
    eval_subject: 1,
    eval_subject_names: 0,
    preflight_eval_provider: 1,
    preflight_eval_provider: 2
  ]

  test "evaluation has an exact named public surface and keeps its engines private" do
    assert Code.ensure_loaded?(Arbor.LLM.Eval)
    assert Arbor.LLM.Eval.__info__(:functions) == @operations
    [boundary] = Keyword.fetch!(Arbor.__info__(:attributes), Boundary)
    assert {LLM.Eval, []} in boundary.opts[:exports]
    assert {LLM.Eval.Subject, []} in boundary.opts[:exports]
    refute {LLM.Eval.ProviderResolver, []} in boundary.opts[:exports]
    refute {LLM.Eval.FixtureSet, []} in boundary.opts[:exports]
  end

  test "Root retires all evaluation names without forwarding aliases" do
    assert Code.ensure_loaded?(Arbor.LLM)

    for {function, arity} <- @retired do
      refute function_exported?(Arbor.LLM, function, arity)
    end
  end

  test "both production consumers use the named evaluation facade" do
    for {caller, function, arity} <- [
          {Arbor.Actions.EvalPipeline.RunEval, :subject, 1},
          {Mix.Tasks.Arbor.Eval, :preflight, 2}
        ] do
      assert Code.ensure_loaded?(caller)
      {:ok, {^caller, chunks}} = :beam_lib.chunks(:code.which(caller), [:imports])
      assert {Arbor.LLM.Eval, function, arity} in chunks[:imports]

      for {old_function, old_arity} <- @retired do
        refute {Arbor.LLM, old_function, old_arity} in chunks[:imports]
      end
    end
  end
end
