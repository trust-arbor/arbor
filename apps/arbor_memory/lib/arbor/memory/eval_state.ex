defmodule Arbor.Memory.EvalState do
  @moduledoc """
  Clears ephemeral Memory projection rows for an evaluation agent.

  The caller performs its normal agent cleanup first. This sweep preserves
  the existing best-effort deletion of composite-key ETS rows, including the
  optional legacy proposal table. It does not delete durable Memory content
  or the separate chat-history table.
  """

  @projection_tables [
    :arbor_memory_goals,
    :arbor_working_memory,
    :arbor_memory_proposals,
    :arbor_memory_thinking,
    :arbor_memory_intents
  ]

  @doc "Clear an agent's rows from Memory's evaluation projections. Rejects non-binary IDs."
  @spec clear_for_agent(term()) :: :ok | {:error, :invalid_agent_id}
  def clear_for_agent(agent_id) when is_binary(agent_id) do
    Enum.each(@projection_tables, &clear_table(&1, agent_id))
    :ok
  end

  def clear_for_agent(_agent_id), do: {:error, :invalid_agent_id}

  defp clear_table(table, agent_id) do
    if :ets.whereis(table) != :undefined do
      :ets.match_delete(table, {{agent_id, :_}, :_})
    end
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end
end
