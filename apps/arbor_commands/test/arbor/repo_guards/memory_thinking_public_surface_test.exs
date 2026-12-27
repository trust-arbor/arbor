defmodule Arbor.RepoGuards.MemoryThinkingPublicSurfaceTest do
  use ExUnit.Case, async: true

  @moduletag :fast

  @root Path.expand("../../../../..", __DIR__)
  @thinking_ops Arbor.Memory.ThinkingOps
  @named_arities [
    {:recent_thinking, 1},
    {:recent_thinking, 2},
    {:record_thinking, 2},
    {:record_thinking, 3},
    {:thinking_running?, 0}
  ]
  @retired_arities @named_arities ++
                     [
                       {:extract_thinking, 2},
                       {:extract_thinking, 3},
                       {:extract_and_record_thinking, 3},
                       {:extract_and_record_thinking, 4}
                     ]
  @routed_imports [
    {Arbor.Agent.Lifecycle, :record_thinking, 2},
    {Arbor.Agent.ReasoningLoop, :record_thinking, 2},
    {Arbor.Agent.Claude, :thinking_running?, 0},
    {Arbor.Agent.Claude, :record_thinking, 3},
    {Arbor.Agent.MaintenanceServer, :recent_thinking, 1},
    {Arbor.Agent.MentalExecutor, :recent_thinking, 2},
    {Arbor.Dashboard.Live.AgentsLive, :recent_thinking, 2},
    {Arbor.Orchestrator.Session.ContextBuilder, :recent_thinking, 1},
    {Arbor.Memory.Host.AIProvider, :thinking_running?, 0},
    {Arbor.Memory.Host.AIProvider, :record_thinking, 3}
  ]

  test "compiled Thinking consumers call their named owner" do
    production = production_imports()
    assert map_size(production) > 0, "compiled production import scan is empty"

    for {module, function, arity} <- @routed_imports do
      assert {:ok, imports} = Map.fetch(production, module),
             "missing compiled production consumer #{inspect(module)}"

      assert {@thinking_ops, function, arity} in imports,
             "#{inspect(module)} does not import #{inspect(@thinking_ops)}.#{function}/#{arity}"
    end
  end

  test "no compiled production caller imports a retired Memory or SessionOps Thinking alias" do
    production = production_imports()
    assert map_size(production) > 0, "compiled production import scan is empty"

    bypasses =
      for {module, imports} <- production,
          {target, function, arity} = import <- imports,
          target in [Arbor.Memory, Arbor.Memory.SessionOps],
          {function, arity} in @retired_arities,
          do: {module, import}

    assert bypasses == []
  end

  test "Memory root and SessionOps retire Thinking aliases; ThinkingOps exports five arities" do
    assert Code.ensure_loaded?(Arbor.Memory)
    assert Code.ensure_loaded?(Arbor.Memory.SessionOps)
    assert Code.ensure_loaded?(@thinking_ops)

    for {function, arity} <- @retired_arities do
      refute function_exported?(Arbor.Memory, function, arity)
      refute function_exported?(Arbor.Memory.SessionOps, function, arity)
    end

    for {function, arity} <- @named_arities do
      assert function_exported?(@thinking_ops, function, arity)
    end

    functions = apply(@thinking_ops, :__info__, [:functions])
    assert Enum.sort(functions) == Enum.sort(@named_arities)

    refute function_exported?(@thinking_ops, :extract_thinking, 2)
    refute function_exported?(@thinking_ops, :extract_and_record_thinking, 3)
  end

  test "AI host preserves optional Thinking owner check before named liveness and write routes" do
    ast = source_ast("apps/arbor_memory/lib/arbor/memory/host/ai_provider.ex")

    assert [liveness] = function_bodies(ast, :thinking_running?, 0)

    assert Macro.to_string(liveness) ==
             "Code.ensure_loaded?(Arbor.Memory.Thinking) and ThinkingOps.thinking_running?()"

    assert [write] = function_bodies(ast, :record_thinking, 3)
    assert Macro.to_string(write) == "ThinkingOps.record_thinking(agent_id, text, opts)"
  end

  defp source_ast(relative) do
    @root |> Path.join(relative) |> File.read!() |> Code.string_to_quoted!()
  end

  defp function_bodies(ast, name, arity) do
    {_ast, found} =
      Macro.prewalk(ast, [], fn
        {:def, _, [{^name, _, args}, clauses]} = node, found ->
          if is_list(clauses) and length(args || []) == arity do
            {node, [Keyword.fetch!(clauses, :do) | found]}
          else
            {node, found}
          end

        node, found ->
          {node, found}
      end)

    Enum.reverse(found)
  end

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
