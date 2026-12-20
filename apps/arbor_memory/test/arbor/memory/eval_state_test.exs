defmodule Arbor.Memory.EvalStateTest do
  @moduledoc """
  Evaluation cleanup owns Memory's ephemeral ETS projections while leaving
  the separate chat-history table to its caller.
  """

  use ExUnit.Case, async: false
  @moduletag :fast

  alias Arbor.Memory.EvalState

  @memory_tables [
    :arbor_memory_goals,
    :arbor_working_memory,
    :arbor_memory_proposals,
    :arbor_memory_thinking,
    :arbor_memory_intents
  ]
  @chat_table :arbor_chat_history

  test "clears only the requested agent's Memory projection rows" do
    agent_id = "agent_eval_owner_#{System.unique_integer([:positive])}"
    peer_id = "agent_eval_peer_#{System.unique_integer([:positive])}"
    tables = @memory_tables ++ [@chat_table]

    try do
      for table <- tables do
        if :ets.whereis(table) == :undefined do
          :ets.new(table, [:named_table, :public, :set])
        end

        :ets.insert(table, {{agent_id, :fixture}, {:fixture, table}})
        :ets.insert(table, {{peer_id, :fixture}, {:fixture, table}})
      end

      assert {:error, :invalid_agent_id} = EvalState.clear_for_agent(:_)

      for table <- @memory_tables do
        assert :ets.lookup(table, {agent_id, :fixture}) ==
                 [{{agent_id, :fixture}, {:fixture, table}}]

        assert :ets.lookup(table, {peer_id, :fixture}) ==
                 [{{peer_id, :fixture}, {:fixture, table}}]
      end

      assert :ok = EvalState.clear_for_agent(agent_id)
      assert :ok = EvalState.clear_for_agent(agent_id)

      for table <- @memory_tables do
        assert :ets.lookup(table, {agent_id, :fixture}) == []

        assert :ets.lookup(table, {peer_id, :fixture}) ==
                 [{{peer_id, :fixture}, {:fixture, table}}]
      end

      assert :ets.lookup(@chat_table, {agent_id, :fixture}) ==
               [{{agent_id, :fixture}, {:fixture, @chat_table}}]
    after
      for table <- tables, :ets.whereis(table) != :undefined do
        :ets.delete(table, {agent_id, :fixture})
        :ets.delete(table, {peer_id, :fixture})
      end
    end
  end
end
