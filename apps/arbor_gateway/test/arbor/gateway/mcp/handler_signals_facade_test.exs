defmodule Arbor.Gateway.MCP.HandlerSignalsFacadeTest do
  use ExUnit.Case, async: true

  @moduletag :fast

  @handler_source Path.expand("../../../../lib/arbor/gateway/mcp/handler.ex", __DIR__)

  test "signals status bridges through the public facade" do
    {:ok, ast} = @handler_source |> File.read!() |> Code.string_to_quoted()

    {_ast, calls} =
      Macro.prewalk(ast, [], fn
        {:bridge_call, _, [{:__aliases__, _, module}, function, []]} = node, calls ->
          {node, [{module, function} | calls]}

        node, calls ->
          {node, calls}
      end)

    assert {[:Arbor, :Signals], :bus_stats} in calls
    refute {[:Arbor, :Signals, :Bus], :stats} in calls
  end
end
