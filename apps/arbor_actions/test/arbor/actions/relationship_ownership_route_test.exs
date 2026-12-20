defmodule Arbor.Actions.RelationshipOwnershipRouteTest do
  use ExUnit.Case, async: true

  @moduletag :fast

  alias Arbor.Actions.Relationship.{Browse, Get, Moment, Save, Summarize}

  @source Path.expand("../../../lib/arbor/actions/relationship.ex", __DIR__)

  @expected_imports %{
    Get => [{Arbor.Memory.Relationships, :get_relationship_by_name, 2}],
    Save => [
      {Arbor.Memory.Relationships, :get_relationship_by_name, 2},
      {Arbor.Memory.Relationships, :save_relationship, 2}
    ],
    Moment => [
      {Arbor.Memory.Relationships, :add_moment, 4},
      {Arbor.Memory.Relationships, :get_relationship_by_name, 2}
    ],
    Browse => [{Arbor.Memory.Relationships, :list_relationships, 2}],
    Summarize => [{Arbor.Memory.Relationships, :get_relationship_by_name, 2}]
  }

  test "compiled action calls use the Memory-owned relationship surface" do
    for {action, expected} <- @expected_imports do
      Code.ensure_loaded!(action)

      {:ok, {^action, [{:imports, imports}]}} =
        :beam_lib.chunks(:code.which(action), [:imports])

      relationship_imports =
        Enum.filter(imports, fn {module, _, _} ->
          module in [Arbor.Memory, Arbor.Memory.Relationships]
        end)

      assert Enum.sort(relationship_imports) == Enum.sort(expected)
    end
  end

  test "dynamic constructor and formatters resolve the relationship surface" do
    ast = @source |> File.read!() |> Code.string_to_quoted!()

    {_ast, targets} =
      Macro.prewalk(ast, [], fn
        {{:., _, [{:__aliases__, _, [:Module]}, :concat]}, _, [parts]} = node, targets
        when is_list(parts) ->
          {node, [parts | targets]}

        node, targets ->
          {node, targets}
      end)

    assert Enum.count(targets, &(&1 == [:Arbor, :Memory, :Relationships])) == 4
    refute [:Arbor, :Memory, :Relationship] in targets
  end

  test "relationship actions reject a parameter-supplied agent without a bound principal" do
    params = %{agent_id: "other_agent", name: "Alex", summary: "Met", format: "brief"}

    for action <- [Get, Save, Moment, Browse, Summarize] do
      assert {:error, :missing_agent_id} = action.run(params, %{})
    end
  end
end
