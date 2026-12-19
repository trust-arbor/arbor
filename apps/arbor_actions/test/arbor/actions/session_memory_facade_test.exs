defmodule Arbor.Actions.SessionMemoryFacadeTest do
  use ExUnit.Case, async: true

  @moduletag :fast

  @source Path.expand("../../../lib/arbor/actions/session_memory.ex", __DIR__)

  test "goals recall bridges through the public Memory facade" do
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

    assert [:Arbor, :Memory] in targets
    refute [:Arbor, :Memory, :GoalStore] in targets
  end
end
