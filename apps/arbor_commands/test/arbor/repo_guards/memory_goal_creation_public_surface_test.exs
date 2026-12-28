defmodule Arbor.RepoGuards.MemoryGoalCreationPublicSurfaceTest do
  use ExUnit.Case, async: true

  @moduletag :fast
  @root Path.expand("../../../../..", __DIR__)
  @goals Arbor.Memory.Goals
  @callers [
    Arbor.Agent.Lifecycle,
    Arbor.Agent.Eval.TaskEval,
    Arbor.Agent.Eval.TrialRunner
  ]

  test "compiled Agent callers import Goals.add_goal/2" do
    imports = production_imports()

    for caller <- @callers do
      assert {@goals, :add_goal, 2} in Map.fetch!(imports, caller)
    end

    bypasses =
      for {caller, caller_imports} <- imports,
          {target, :add_goal, 2} = import <- caller_imports,
          target in [Arbor.Memory, Arbor.Memory.GoalIntentOps],
          do: {caller, import}

    assert bypasses == []
  end

  test "Goals delegates add_goal/2 directly and retains the unsupported /3 shape" do
    for module <- [Arbor.Memory, Arbor.Memory.GoalIntentOps, @goals] do
      assert Code.ensure_loaded?(module)
    end

    {:ok, {_module, [imports: imports]}} =
      @goals |> :code.which() |> :beam_lib.chunks([:imports])

    assert function_exported?(@goals, :add_goal, 2)
    assert {Arbor.Memory.GoalStore, :add_goal, 2} in imports
    refute function_exported?(@goals, :add_goal, 3)
    refute function_exported?(Arbor.Memory, :add_goal, 2)
    refute function_exported?(Arbor.Memory.GoalIntentOps, :add_goal, 2)
  end

  test "MentalExecutor names Goals without changing the optional argument list" do
    routes =
      "apps/arbor_agent/lib/arbor/agent/mental_executor.ex"
      |> source_ast()
      |> collect(fn
        {:with_memory_bridge, _, [:add_goal, args, module]} ->
          {normalize_target(module), Macro.to_string(args)}

        {:with_memory_bridge, _, [:add_goal, args]} ->
          {:implicit_root, Macro.to_string(args)}

        _ ->
          nil
      end)

    assert routes == [{@goals, "[agent_id, description | opts_to_args(opts)]"}]
  end

  test "SessionGoals keeps its :ok fallback while creating through Goals" do
    routes =
      "apps/arbor_actions/lib/arbor/actions/session_goals.ex"
      |> source_ast()
      |> collect(fn
        {{:., _, [{:__aliases__, _, [:Arbor, :Actions, :SessionMemory]}, :bridge]}, _,
         [module, :add_goal, args, :ok]}
        when is_list(args) ->
          {normalize_target(module), length(args), :ok}

        _ ->
          nil
      end)

    assert routes == [{@goals, 2, :ok}]
  end

  defp source_ast(relative) do
    @root |> Path.join(relative) |> File.read!() |> Code.string_to_quoted!()
  end

  defp collect(ast, match) do
    {_ast, found} =
      Macro.prewalk(ast, [], fn node, found ->
        case match.(node) do
          nil -> {node, found}
          hit -> {node, [hit | found]}
        end
      end)

    Enum.reverse(found)
  end

  defp normalize_target({:__aliases__, _, [:Arbor, :Memory, :Goals]}), do: @goals
  defp normalize_target(other), do: other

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
