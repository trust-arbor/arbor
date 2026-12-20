defmodule Arbor.Memory.Views do
  @moduledoc """
  Read views over Memory's named projections and goal owner.

  Graph prompt text and agent IDs come from the current ETS projections only;
  neither view loads durable graph authority. Goal lists are different: the
  goals projection gates availability, then the existing GoalStore owner
  performs the authoritative read. Missing projections and unavailable owners
  yield empty results for these best-effort consumers.
  """

  alias Arbor.Memory.{GoalStore, KnowledgeGraph}

  @graph_table :arbor_memory_graphs
  @working_table :arbor_working_memory
  @goals_table :arbor_memory_goals

  @doc "Return a cached graph's raw prompt text, or `nil` when unavailable."
  @spec cached_graph_prompt(String.t(), keyword()) :: String.t() | nil
  def cached_graph_prompt(agent_id, opts) do
    if :ets.whereis(@graph_table) != :undefined do
      case :ets.lookup(@graph_table, agent_id) do
        [{_id, graph}] -> format_cached_graph(graph, opts)
        _ -> nil
      end
    end
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end

  @doc "Return binary agent IDs found in the graph and working-memory caches."
  @spec available_agent_ids() :: [String.t()]
  def available_agent_ids do
    graph_ids = cached_ids_from(@graph_table)
    working_ids = cached_ids_from(@working_table)

    (graph_ids ++ working_ids)
    |> MapSet.new()
    |> MapSet.to_list()
  end

  @doc "Return goals from GoalStore when its projection is available, else `[]`."
  @spec get_all_goals_if_available(String.t()) :: [Arbor.Contracts.Memory.Goal.t()]
  def get_all_goals_if_available(agent_id) do
    if :ets.whereis(@goals_table) != :undefined do
      GoalStore.get_all_goals(agent_id)
    else
      []
    end
  rescue
    _ -> []
  catch
    :exit, _ -> []
  end

  defp format_cached_graph(graph, opts) do
    # The caller owns its formatting options. The current formatter ignores
    # :max_nodes; imposing a cap here would change the prompt's content.
    case KnowledgeGraph.to_prompt_text(graph, opts) do
      text when is_binary(text) and text != "" -> text
      _ -> nil
    end
  end

  defp cached_ids_from(table) do
    if :ets.whereis(table) != :undefined do
      for {agent_id, _value} <- :ets.tab2list(table), is_binary(agent_id), do: agent_id
    else
      []
    end
  rescue
    _ -> []
  catch
    :exit, _ -> []
  end
end
