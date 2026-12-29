defmodule Arbor.RepoGuards.MemoryRemainingRawSurfaceTest do
  use ExUnit.Case, async: true

  @moduletag :fast
  @root Path.expand("../../../../..", __DIR__)
  @callers %{
    Arbor.Actions.Memory.Index => [{Arbor.Memory.IndexOps, :index, 3}],
    Arbor.Actions.Memory.Remember => [{Arbor.Memory.IndexOps, :index, 3}],
    Arbor.Actions.Memory.Recall => [{Arbor.Memory.IndexOps, :recall, 3}],
    Arbor.Agent.AgentSeed => [{Arbor.Memory.IndexOps, :recall, 3}],
    Arbor.Agent.Lifecycle => [{Arbor.Memory.KnowledgeOps, :add_knowledge, 2}],
    Arbor.Gateway.Memory.Router => [
      {Arbor.Memory.IndexOps, :index, 3},
      {Arbor.Memory.IndexOps, :recall, 3}
    ]
  }

  test "compiled raw consumers use the observed IndexOps and KnowledgeOps surfaces" do
    imports = production_imports()

    for {caller, calls} <- @callers, call <- calls do
      assert call in Map.fetch!(imports, caller)
    end

    assert [] ==
             for(
               {caller, imports} <- imports,
               {Arbor.Memory, function, arity} <- imports,
               {function, arity} in [index: 3, recall: 3, add_knowledge: 2],
               do: {caller, function, arity}
             )
  end

  test "Goals owns the exact note operation through its store" do
    assert Code.ensure_loaded?(Arbor.Memory.Goals)
    assert function_exported?(Arbor.Memory.Goals, :add_goal_note, 3)

    {:ok, {_, [imports: imports]}} =
      Arbor.Memory.Goals |> :code.which() |> :beam_lib.chunks([:imports])

    assert {Arbor.Memory.GoalStore, :add_note, 3} in imports
  end

  test "BackgroundChecks exports the observed run2 only and keeps helper implementation private" do
    assert Code.ensure_loaded?(Arbor.Memory.BackgroundChecks)
    assert Arbor.Memory.BackgroundChecks.__info__(:functions) == [run: 2]

    {:ok, {_, [imports: imports]}} =
      Arbor.Memory.BackgroundChecks |> :code.which() |> :beam_lib.chunks([:imports])

    assert {Arbor.Memory.BackgroundChecks.Core, :run, 2} in imports
  end

  test "the Root and intermediate facades retire the routed names and unused convenience arities" do
    for {function, arity} <- [
          index: 2,
          index: 3,
          index: 4,
          recall: 2,
          recall: 3,
          add_knowledge: 2,
          add_goal_note: 3,
          run_background_checks: 1,
          run_background_checks: 2
        ] do
      assert Code.ensure_loaded?(Arbor.Memory)
      refute function_exported?(Arbor.Memory, function, arity)
    end

    assert Code.ensure_loaded?(Arbor.Memory.GoalIntentOps)
    refute function_exported?(Arbor.Memory.GoalIntentOps, :add_goal_note, 3)
    assert Code.ensure_loaded?(Arbor.Memory.SessionOps)
    refute function_exported?(Arbor.Memory.SessionOps, :run_background_checks, 1)
    refute function_exported?(Arbor.Memory.SessionOps, :run_background_checks, 2)
  end

  test "Actions preserves raw recall and background argument lists and unavailable fallbacks" do
    routes =
      collect("apps/arbor_actions/lib/arbor/actions/session_memory.ex", fn
        {{:., _, [{:__aliases__, _, parts}, :bridge]}, _, [target, operation, args, fallback]}
        when parts in [[:SessionMemory], [:Arbor, :Actions, :SessionMemory]] and
               operation in [:recall, :run_background_checks, :run] ->
          {module(target), operation, Macro.to_string(args), Macro.to_string(fallback)}

        _ ->
          nil
      end)

    assert routes == [
             {Arbor.Memory.IndexOps, :recall, "[agent_id, query]", "{:ok, []}"},
             {Arbor.Memory.BackgroundChecks, :run, "[agent_id, [action_history: history]]",
              "%{actions: [], warnings: [], suggestions: []}"}
           ]
  end

  test "MentalExecutor selects Goals for its last implicit Root bridge and retires that default" do
    routes =
      collect("apps/arbor_agent/lib/arbor/agent/mental_executor.ex", fn
        {:with_memory_bridge, _, [:add_goal_note, args | target]} ->
          {Macro.to_string(args), Enum.map(target, &module/1)}

        _ ->
          nil
      end)

    assert routes == [{"[agent_id, goal_id, note]", [Arbor.Memory.Goals]}]

    {:ok, {_, [abstract_code: {:raw_abstract_v1, forms}]}} =
      Arbor.Agent.MentalExecutor |> :code.which() |> :beam_lib.chunks([:abstract_code])

    refute Enum.any?(forms, &match?({:function, _, :with_memory_bridge, 2, _}, &1))
  end

  defp module({:__aliases__, _, parts}), do: Module.concat(parts)
  defp module(other), do: other

  defp collect(relative, match) do
    ast = @root |> Path.join(relative) |> File.read!() |> Code.string_to_quoted!()

    {_ast, found} =
      Macro.prewalk(ast, [], fn node, found ->
        case match.(node) do
          nil -> {node, found}
          hit -> {node, [hit | found]}
        end
      end)

    Enum.reverse(found)
  end

  defp production_imports do
    ebin = Application.app_dir(:arbor_memory, "ebin")

    beam_paths =
      Path.wildcard(Path.join(Path.dirname(Path.dirname(ebin)), "*/ebin/Elixir.*.beam"))

    assert beam_paths != [], "missing compiled production modules"

    Enum.flat_map(beam_paths, fn path ->
      {:ok, {module, [imports: imports, compile_info: info]}} =
        :beam_lib.chunks(String.to_charlist(path), [:imports, :compile_info])

      source = info |> Keyword.fetch!(:source) |> List.to_string() |> Path.expand()

      if String.match?(Path.relative_to(source, @root), ~r{\A(?:apps|packages)/[^/]+/lib/}),
        do: [{module, imports}],
        else: []
    end)
    |> Map.new()
  end
end
