defmodule Arbor.Agent.CouncilAgentTest do
  @moduledoc "The agents that research for the advisers of `Arbor.Consensus`."
  use ExUnit.Case, async: false

  alias Arbor.Agent.{Character, Profile, ProfileStore}
  alias Arbor.Consensus.Evaluators.AdvisoryLLM
  alias Arbor.Contracts.Consensus.Proposal
  alias Arbor.Persistence.BufferedStore

  @moduletag :fast

  @tag :capture_log
  test "an adviser answers without its agent if that one ends while it is asked" do
    start_supervised!(
      {BufferedStore, name: :arbor_agent_profiles, backend: nil, write_mode: :sync}
    )

    :ok =
      ProfileStore.store_profile(%Profile{
        agent_id: "agent_council",
        display_name: "council-brainstorming",
        character: Character.new(name: "Council"),
        created_at: DateTime.utc_now(),
        version: 1
      })

    test = self()

    start_supervised!(
      {Task,
       fn ->
         {:ok, _} = Registry.register(Arbor.Agent.ExecutorRegistry, {:host, "agent_council"}, nil)
         send(test, :ready)
         assert_receive {:"$gen_call", _from, {:query, _prompt, _opts}}, 30_000
         send(test, :asked)
       end}
    )

    assert_receive :ready, 5_000

    {:ok, proposal} =
      Proposal.new(%{
        proposer: "test",
        topic: :advisory,
        description: "ETS or Redis?",
        context: %{}
      })

    assert {:ok, %{reasoning: "Use ETS"}} =
             AdvisoryLLM.evaluate(proposal, :brainstorming,
               research: true,
               llm_fn: fn _system_prompt, _user_prompt -> {:ok, "Use ETS"} end
             )

    assert_received :asked
  end
end
