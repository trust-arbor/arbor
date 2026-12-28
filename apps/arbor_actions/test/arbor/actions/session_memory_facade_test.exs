defmodule Arbor.Actions.SessionMemoryFacadeTest do
  use ExUnit.Case, async: true

  @moduletag :fast

  @source Path.expand("../../../lib/arbor/actions/session_memory.ex", __DIR__)
  @goals_source Path.expand("../../../lib/arbor/actions/session_goals.ex", __DIR__)

  test "goals recall bridges through the named Goals facade" do
    ast = @source |> File.read!() |> Code.string_to_quoted!()

    {_ast, targets} =
      Macro.prewalk(ast, [], fn
        {{:., _, [{:__aliases__, _, [:Arbor, :Actions, :SessionMemory]}, :bridge]}, _,
         [{:__aliases__, _, target}, :get_active_goals, [_agent_id], []]} = node,
        targets ->
          {node, [target | targets]}

        node, targets ->
          {node, targets}
      end)

    assert targets == [[:Arbor, :Memory, :Goals]]
    refute [:Arbor, :Memory] in targets
    refute [:Arbor, :Memory, :GoalStore] in targets
  end

  test "identity consolidation bridges through IdentityOps" do
    routes = bridge_routes(@source)

    assert {[:Arbor, :Memory, :IdentityOps], :consolidate_identity, 2} in routes
    refute {[:Arbor, :Memory], :consolidate_identity, 2} in routes
    refute {[:Arbor, :Memory, :IdentityConsolidator], :consolidate, 2} in routes
  end

  test "knowledge graph consolidation bridges through the named KnowledgeOps surface" do
    ast = @source |> File.read!() |> Code.string_to_quoted!()

    {_ast, targets} =
      Macro.prewalk(ast, [], fn
        {:safe_consolidate, _, [{:__aliases__, _, target}, :consolidate, [_agent_id, []]]} =
            node,
        targets ->
          {node, [target | targets]}

        node, targets ->
          {node, targets}
      end)

    assert targets == [[:Arbor, :Memory, :KnowledgeOps]]
  end

  test "goal reads, progress, and creation use Goals" do
    routes = bridge_routes(@goals_source)

    assert {[:Arbor, :Memory, :Goals], :update_goal_progress, 3} in routes
    refute {[:Arbor, :Memory], :update_goal_progress, 3} in routes
    assert {[:Arbor, :Memory, :Goals], :get_active_goals, 1} in routes
    refute {[:Arbor, :Memory], :get_active_goals, 1} in routes
    assert {[:Arbor, :Memory, :Goals], :add_goal, 2} in routes
    refute {[:Arbor, :Memory], :add_goal, 2} in routes

    refute Enum.any?(routes, fn {target, _, _} ->
             target == [:Arbor, :Memory, :GoalStore]
           end)
  end

  defp bridge_routes(source) do
    ast = source |> File.read!() |> Code.string_to_quoted!()

    {_ast, bindings} =
      Macro.prewalk(ast, %{}, fn
        {:=, _, [{name, _, _}, {:__aliases__, _, target}]} = node, bindings
        when is_atom(name) ->
          {node, Map.put(bindings, name, target)}

        node, bindings ->
          {node, bindings}
      end)

    {_ast, routes} =
      Macro.prewalk(ast, [], fn
        {{:., _, [{:__aliases__, _, [:Arbor, :Actions, :SessionMemory]}, :bridge]}, _,
         [target, function, args, _default]} = node,
        routes
        when is_atom(function) and is_list(args) ->
          module =
            case target do
              {:__aliases__, _, parts} -> parts
              {name, _, _} when is_atom(name) -> Map.get(bindings, name)
              _ -> nil
            end

          {node, [{module, function, length(args)} | routes]}

        node, routes ->
          {node, routes}
      end)

    routes
  end
end
