defmodule Arbor.RepoGuards.MemoryGoalMutationsPublicSurfaceTest do
  use ExUnit.Case, async: true

  @moduletag :fast
  @root Path.expand("../../../../..", __DIR__)
  @goals Arbor.Memory.Goals
  @mutations [{:update_goal_progress, 3}, {:update_goal_metadata, 3}]
  @callers [
    {Arbor.Agent.Eval.TrialRunner, :update_goal_progress, 3},
    {Arbor.Agent.AgentSeed, :update_goal_metadata, 3}
  ]

  test "compiled Agent callers import the two named goal mutations" do
    imports = production_imports()

    for {caller, function, arity} <- @callers do
      assert {@goals, function, arity} in Map.fetch!(imports, caller)
    end

    bypasses =
      for {caller, caller_imports} <- imports,
          {target, function, arity} = import <- caller_imports,
          target in [Arbor.Memory, Arbor.Memory.GoalIntentOps],
          {function, arity} in @mutations,
          do: {caller, import}

    assert bypasses == []
  end

  test "Goals delegates both mutations directly to GoalStore without old aliases" do
    for module <- [Arbor.Memory, Arbor.Memory.GoalIntentOps, @goals] do
      assert Code.ensure_loaded?(module)
    end

    {:ok, {_module, [imports: imports]}} =
      @goals |> :code.which() |> :beam_lib.chunks([:imports])

    for {function, arity} <- @mutations do
      assert function_exported?(@goals, function, arity)
      assert {Arbor.Memory.GoalStore, function, arity} in imports
      refute function_exported?(Arbor.Memory, function, arity)
      refute function_exported?(Arbor.Memory.GoalIntentOps, function, arity)
    end
  end

  test "MentalExecutor names Goals for both dynamic update bridges" do
    routes =
      "apps/arbor_agent/lib/arbor/agent/mental_executor.ex"
      |> source_ast()
      |> collect(fn
        {:with_memory_bridge, _, [function, args, module]}
        when function in [:update_goal_progress, :update_goal_metadata] and length(args) == 3 ->
          {function, module}

        {:with_memory_bridge, _, [function, args]}
        when function in [:update_goal_progress, :update_goal_metadata] and length(args) == 3 ->
          {function, :implicit_root}

        _ ->
          nil
      end)

    assert Enum.sort(routes) ==
             Enum.sort([
               {:update_goal_progress, @goals},
               {:update_goal_metadata, @goals}
             ])
  end

  test "SessionGoals retains its :ok fallback while routing progress through Goals" do
    routes =
      "apps/arbor_actions/lib/arbor/actions/session_goals.ex"
      |> source_ast()
      |> collect(fn
        {{:., _, [{:__aliases__, _, [:Arbor, :Actions, :SessionMemory]}, :bridge]}, _,
         [module, :update_goal_progress, args, :ok]}
        when is_list(args) ->
          {module, length(args), :ok}

        _ ->
          nil
      end)

    assert routes == [{@goals, 3, :ok}]
  end

  defp source_ast(relative) do
    @root |> Path.join(relative) |> File.read!() |> Code.string_to_quoted!()
  end

  defp collect(ast, match) do
    {_ast, found} =
      Macro.prewalk(ast, [], fn node, found ->
        case match.(node) do
          nil -> {node, found}
          hit -> {node, [normalize(hit) | found]}
        end
      end)

    Enum.reverse(found)
  end

  defp normalize({function, module}), do: {function, normalize(module)}
  defp normalize({:__aliases__, _, [:Arbor, :Memory, :Goals]}), do: @goals
  defp normalize({module, arity, fallback}), do: {normalize(module), arity, fallback}
  defp normalize(other), do: other

  defp production_imports do
    ebin = Application.app_dir(:arbor_memory, "ebin")
    beam_glob = Path.join(Path.dirname(Path.dirname(ebin)), "*/ebin/Elixir.*.beam")
    beam_paths = Path.wildcard(beam_glob)
    assert beam_paths != [], "missing compiled production modules"

    Enum.map(beam_paths, fn path ->
      {:ok, {module, [imports: imports, compile_info: compile_info]}} =
        :beam_lib.chunks(String.to_charlist(path), [:imports, :compile_info])

      source = compile_info |> Keyword.fetch!(:source) |> List.to_string() |> Path.expand()
      {module, imports, Path.relative_to(source, @root)}
    end)
    |> Enum.filter(fn {_module, _imports, relative} ->
      String.match?(relative, ~r{\A(?:apps|packages)/[^/]+/lib/})
    end)
    |> Map.new(fn {module, imports, _relative} -> {module, imports} end)
  end
end
