defmodule Arbor.RepoGuards.MemoryProposalsPublicSurfaceTest do
  use ExUnit.Case, async: true

  @moduletag :fast

  @root Path.expand("../../../../..", __DIR__)
  @proposals Arbor.Memory.Proposals
  @retired_root_arities [
    {:get_proposal, 2},
    {:create_proposal, 3},
    {:get_proposals, 1},
    {:get_proposals, 2},
    {:accept_proposal, 2},
    {:reject_proposal, 2},
    {:reject_proposal, 3},
    {:defer_proposal, 2},
    {:accept_all_proposals, 1},
    {:accept_all_proposals, 2},
    {:proposal_stats, 1}
  ]
  @named_arities [
    {:create_proposal, 3},
    {:get_proposals, 1},
    {:get_proposals, 2},
    {:accept_proposal, 2},
    {:reject_proposal, 2},
    {:reject_proposal, 3},
    {:defer_proposal, 2},
    {:accept_all_proposals, 2},
    {:proposal_stats, 1}
  ]
  @expected_callers [
    Arbor.Actions.MemoryReview.ReviewQueue,
    Arbor.Actions.MemoryReview.ReviewSuggestions,
    Arbor.Actions.MemoryReview.AcceptSuggestion,
    Arbor.Actions.MemoryReview.RejectSuggestion,
    Arbor.Agent.Eval.TaskEval,
    Arbor.Agent.Eval.TrialRunner,
    Arbor.Agent.HeartbeatPrompt,
    Arbor.Dashboard.Live.MemoryLive,
    Arbor.Orchestrator.Session.ContextBuilder,
    Arbor.Orchestrator.Session.ResultProcessor
  ]

  test "the compiled proposal consumers import the named Proposals surface" do
    production = production_imports()
    assert map_size(production) > 0, "compiled production import scan is empty"

    for module <- @expected_callers do
      assert {:ok, imports} = Map.fetch(production, module),
             "missing compiled production consumer #{inspect(module)}"

      assert Enum.any?(imports, fn
               {@proposals, function, arity} -> {function, arity} in @named_arities
               _ -> false
             end),
             "#{inspect(module)} does not import a named proposal operation"
    end
  end

  test "no compiled production caller imports a retired Memory root proposal alias" do
    production = production_imports()
    assert map_size(production) > 0, "compiled production import scan is empty"

    bypasses =
      for {module, imports} <- production,
          {Arbor.Memory, function, arity} = import <- imports,
          {function, arity} in @retired_root_arities,
          do: {module, import}

    assert bypasses == []
  end

  test "Memory root and SessionOps have no proposal aliases; the facade exports nine routed arities" do
    assert Code.ensure_loaded?(Arbor.Memory)
    assert Code.ensure_loaded?(Arbor.Memory.SessionOps)
    assert Code.ensure_loaded?(@proposals)

    for {function, arity} <- @retired_root_arities do
      refute function_exported?(Arbor.Memory, function, arity)
      refute function_exported?(Arbor.Memory.SessionOps, function, arity)
    end

    for {function, arity} <- @named_arities do
      assert function_exported?(@proposals, function, arity)
    end

    refute function_exported?(@proposals, :get_proposal, 2)
    refute function_exported?(@proposals, :accept_all_proposals, 1)
  end

  test "the dynamic Agent proposal handlers dispatch through Proposals" do
    ast = source_ast("apps/arbor_agent/lib/arbor/agent/mental_executor.ex")

    routed =
      collect(ast, fn
        {:with_memory_bridge, _, [function, _args, module]}
        when function in [:get_proposals, :defer_proposal] ->
          {function, module}

        {:with_memory_bridge, _, [function, _args]}
        when function in [:get_proposals, :defer_proposal] ->
          {function, :implicit_root}

        _ ->
          nil
      end)

    assert Enum.sort(routed) ==
             Enum.sort([
               {:get_proposals, @proposals},
               {:defer_proposal, @proposals}
             ])

    assert Enum.sort(
             collect(ast, fn
               {:with_proposal_bridge, _, [function, _args]}
               when function in [:accept_proposal, :reject_proposal] ->
                 function

               _ ->
                 nil
             end)
           ) == [:accept_proposal, :reject_proposal]

    proposal_helpers =
      collect(ast, fn
        {:defp, _, [{:with_proposal_bridge, _, _args}, clauses]} when is_list(clauses) ->
          Keyword.fetch!(clauses, :do)

        _ ->
          nil
      end)

    assert [helper] = proposal_helpers

    assert collect(helper, fn
             {:apply, _, [module, {:function, _, _}, {:args, _, _}]} -> module
             _ -> nil
           end) == [@proposals]
  end

  test "the dynamic Actions proposal decisions bridge through Proposals" do
    ast = source_ast("apps/arbor_actions/lib/arbor/actions/session_goals.ex")

    routes =
      collect(ast, fn
        {{:., _, [{:__aliases__, _, [:Arbor, :Actions, :SessionMemory]}, :bridge]}, _,
         [module, function | _]}
        when function in [:accept_proposal, :reject_proposal] ->
          {function, module}

        _ ->
          nil
      end)

    assert Enum.sort(routes) ==
             Enum.sort([
               {:accept_proposal, @proposals},
               {:reject_proposal, @proposals}
             ])
  end

  defp source_ast(relative) do
    @root |> Path.join(relative) |> File.read!() |> Code.string_to_quoted!()
  end

  defp collect(ast, match) do
    {_ast, found} =
      Macro.prewalk(ast, [], fn node, found ->
        case match.(node) do
          nil -> {node, found}
          hit -> {node, [normalize_module(hit) | found]}
        end
      end)

    Enum.reverse(found)
  end

  defp normalize_module({function, {:__aliases__, _, [:Arbor, :Memory, :Proposals]}}),
    do: {function, @proposals}

  defp normalize_module({:__aliases__, _, [:Arbor, :Memory, :Proposals]}), do: @proposals
  defp normalize_module(other), do: other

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
