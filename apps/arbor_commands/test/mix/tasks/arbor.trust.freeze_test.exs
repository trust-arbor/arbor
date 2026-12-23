defmodule Mix.Tasks.Arbor.Trust.FreezeTest do
  use ExUnit.Case, async: true

  alias Mix.Tasks.Arbor.Trust.Freeze

  @moduletag :fast

  test "freezes the agent, and lifts the freeze only when told to" do
    assert {:ok, "Frozen: agent_a"} = Freeze.execute(["agent_a"], answer(:ok))
    assert_received {:called, :freeze_trust, ["agent_a", :frozen_by_person]}

    assert {:ok, "The freeze is lifted: agent_a"} =
             Freeze.execute(["agent_a", "--lift"], answer(:ok))

    assert_received {:called, :unfreeze_trust, ["agent_a"]}
  end

  # In a hurry, a typing error must not look like a freeze.
  test "changes nothing when it does not understand the arguments" do
    for args <- [[], ["agent_a", "agent_b"], ["agent_a", "--lfit"], ["--lift"]] do
      assert {:error, "Usage: " <> _} = Freeze.execute(args, answer(:ok))
    end

    refute_received {:called, _function, _arguments}
  end

  test "says so when the freeze did not happen" do
    assert {:error, "There is no trust profile for agent_a."} =
             Freeze.execute(["agent_a"], answer({:error, :not_found}))

    assert {:error, "Nothing is confirmed" <> _} =
             Freeze.execute(["agent_a"], answer({:error, :trust_profile_persist_failed}))
  end

  test "calls functions that exist" do
    Code.ensure_loaded!(Arbor.Trust)
    assert function_exported?(Arbor.Trust, :freeze_trust, 2)
    assert function_exported?(Arbor.Trust, :unfreeze_trust, 1)
  end

  defp answer(result) do
    test = self()

    fn function, arguments ->
      send(test, {:called, function, arguments})
      result
    end
  end
end
