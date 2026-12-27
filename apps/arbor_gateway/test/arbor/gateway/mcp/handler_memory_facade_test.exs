defmodule Arbor.Gateway.MCP.HandlerMemoryFacadeTest do
  use ExUnit.Case, async: true

  @moduletag :fast

  @handler_source Path.expand("../../../../lib/arbor/gateway/mcp/handler.ex", __DIR__)

  test "goals status bridges through the named Goals facade" do
    ast = @handler_source |> File.read!() |> Code.string_to_quoted!()

    {_ast, calls} =
      Macro.prewalk(ast, [], fn
        {:bridge_call, _, [{:__aliases__, _, module}, :get_active_goals, [_agent_id]]} = node,
        calls ->
          {node, [module | calls]}

        node, calls ->
          {node, calls}
      end)

    assert calls == [[:Arbor, :Memory, :Goals]]
    refute [:Arbor, :Memory] in calls
    refute [:Arbor, :Memory, :GoalStore] in calls
  end
end
