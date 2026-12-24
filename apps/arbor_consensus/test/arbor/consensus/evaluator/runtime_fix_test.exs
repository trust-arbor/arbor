defmodule Arbor.Consensus.Evaluator.RuntimeFixTest do
  use ExUnit.Case, async: true

  alias Arbor.Consensus.Evaluator.RuntimeFix
  alias Arbor.Consensus.TestHelpers
  alias Arbor.Contracts.Consensus.Evaluation

  @moduletag :fast

  test "keeps the vote, and what the model wrote as texts" do
    for {fields, reasoning, concerns} <- [
          {~s("reasoning": "Safe", "concerns": ["loops"]), "Safe", ["loops"]},
          {~s("reasoning": "Safe", "concerns": "None"), "Safe", ["None"]},
          {~s("reasoning": null, "concerns": null), "", []},
          {~s("reasoning": ["a"], "concerns": ["loops", 3]), ~s(["a"]), ["loops", "3"]}
        ] do
      answer = ~s({"vote": "approve", #{fields}})
      proposal = TestHelpers.build_proposal(%{description: answer})

      assert {:ok, evaluation} =
               RuntimeFix.evaluate(proposal, :security, ai_module: TestHelpers.EchoAI)

      assert Evaluation.valid?(evaluation)
      assert %{vote: :approve, reasoning: ^reasoning, concerns: ^concerns} = evaluation
      assert :ok = Evaluation.verify_seal(evaluation)
    end
  end
end
