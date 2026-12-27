defmodule Arbor.RepoGuards.MemoryGoalsReadsPublicSurfaceTest do
  use ExUnit.Case, async: true

  @moduletag :fast
  @root Path.expand("../../../../..", __DIR__)
  @goals Arbor.Memory.Goals
  @reads [
    {:get_active_goals, 1},
    {:get_all_goals, 1},
    {:get_goal, 2},
    {:get_goal_tree, 2}
  ]
  @static_callers [
    Arbor.Agent,
    Arbor.Agent.Eval.TrialRunner,
    Arbor.Agent.HeartbeatPrompt,
    Arbor.Agent.Lifecycle,
    Arbor.Agent.ReasoningLoop,
    Arbor.Dashboard.Live.AgentsLive,
    Arbor.Dashboard.Live.MemoryLive,
    Arbor.Orchestrator.Session.ContextBuilder,
    Arbor.Memory.Host.AIProvider
  ]

  test "compiled consumers import Goals rather than the Memory root" do
    production = production_imports()
    assert map_size(production) > 0

    for caller <- @static_callers do
      assert {:ok, imports} = Map.fetch(production, caller)
      assert {@goals, :get_active_goals, 1} in imports, inspect(caller)
    end

    bypasses =
      for {caller, imports} <- production,
          {target, function, arity} = import <- imports,
          target in [Arbor.Memory, Arbor.Memory.GoalIntentOps],
          {function, arity} in @reads,
          do: {caller, import}

    assert bypasses == []
  end

  test "four public reads delegate to GoalStore with no duplicate root aliases" do
    for module <- [Arbor.Memory, Arbor.Memory.GoalIntentOps, @goals] do
      assert Code.ensure_loaded?(module)
    end

    for {function, arity} <- @reads do
      assert function_exported?(@goals, function, arity)
      refute function_exported?(Arbor.Memory, function, arity)
      refute function_exported?(Arbor.Memory.GoalIntentOps, function, arity)
    end

    {:ok, {_module, [imports: imports]}} =
      @goals |> :code.which() |> :beam_lib.chunks([:imports])

    for {function, arity} <- @reads do
      assert {Arbor.Memory.GoalStore, function, arity} in imports
    end
  end

  test "dynamic Agent, Actions and Gateway goal reads target Goals" do
    mental = source_ast("apps/arbor_agent/lib/arbor/agent/mental_executor.ex")

    mental_routes =
      collect(mental, fn
        {:with_memory_bridge, _, [function, _args, module]}
        when function in [:get_active_goals, :get_all_goals, :get_goal, :get_goal_tree] ->
          {function, module}

        {:with_memory_bridge, _, [function, _args]}
        when function in [:get_active_goals, :get_all_goals, :get_goal, :get_goal_tree] ->
          {function, :implicit_root}

        _ ->
          nil
      end)

    assert Enum.frequencies(mental_routes) == %{
             {:get_active_goals, @goals} => 4,
             {:get_all_goals, @goals} => 1,
             {:get_goal, @goals} => 1,
             {:get_goal_tree, @goals} => 1
           }

    for {path, expected} <- [
          {"apps/arbor_actions/lib/arbor/actions/session_memory.ex", 1},
          {"apps/arbor_actions/lib/arbor/actions/session_goals.ex", 1}
        ] do
      routes =
        path
        |> source_ast()
        |> collect(fn
          {{:., _, [{:__aliases__, _, [:Arbor, :Actions, :SessionMemory]}, :bridge]}, _,
           [module, :get_active_goals | _]} ->
            module

          _ ->
            nil
        end)

      assert routes == List.duplicate(@goals, expected)
    end

    gateway_routes =
      "apps/arbor_gateway/lib/arbor/gateway/mcp/handler.ex"
      |> source_ast()
      |> collect(fn
        {:bridge_call, _, [module, :get_active_goals, [_agent_id]]} -> module
        _ -> nil
      end)

    assert gateway_routes == [@goals]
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
