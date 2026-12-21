defmodule Arbor.RepoGuards.MemoryKnowledgeReadsPublicSurfaceTest do
  use ExUnit.Case, async: true

  @moduletag :fast

  @root Path.expand("../../../../..", __DIR__)
  @knowledge Arbor.Memory.KnowledgeOps
  @expected_imports %{
    Arbor.Actions.Memory.Reflect => [{@knowledge, :knowledge_stats, 1}],
    Arbor.Actions.MemoryIdentity.IntrospectMemory => [{@knowledge, :knowledge_stats, 1}],
    Arbor.Agent.AgentSeed => [
      {@knowledge, :knowledge_stats, 1},
      {@knowledge, :should_consolidate?, 1}
    ],
    Arbor.Dashboard.Live.MemoryLive => [{@knowledge, :knowledge_stats, 1}],
    Arbor.Memory.ReflectionProcessor => [{@knowledge, :knowledge_stats, 1}],
    Arbor.Actions.Memory.Remember => [{@knowledge, :find_knowledge_by_name, 2}],
    Arbor.Memory.ReflectionProcessor.Integrations => [
      {@knowledge, :find_knowledge_by_name, 2},
      {@knowledge, :should_consolidate?, 1}
    ],
    Arbor.Agent.Seed => [{@knowledge, :export_knowledge_graph, 1}],
    Arbor.Orchestrator.Session.ContextBuilder => [{@knowledge, :export_knowledge_graph, 1}]
  }
  @retired_root_calls [
    {:knowledge_stats, 1},
    {:find_knowledge_by_name, 2},
    {:export_knowledge_graph, 1},
    {:should_consolidate?, 1},
    {:should_consolidate?, 2}
  ]

  test "compiled consumers import the four read-only operations from KnowledgeOps" do
    imports_by_module = production_imports()

    for {module, expected} <- @expected_imports do
      assert {:ok, imports} = Map.fetch(imports_by_module, module),
             "missing compiled production module #{inspect(module)}"

      assert MapSet.subset?(MapSet.new(expected), MapSet.new(imports)),
             "#{inspect(module)} does not import #{inspect(expected)}"
    end
  end

  test "no production module imports the retired root operations" do
    bypasses =
      for {module, imports} <- production_imports(),
          {Arbor.Memory, function, arity} = import <- imports,
          {function, arity} in @retired_root_calls,
          do: {module, import}

    assert bypasses == []
  end

  test "the root no longer exports the read-only aliases" do
    assert Code.ensure_loaded?(Arbor.Memory)

    for {function, arity} <- @retired_root_calls do
      refute function_exported?(Arbor.Memory, function, arity)
    end
  end

  defp production_imports do
    ebin = Application.app_dir(:arbor_actions, "ebin")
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
