defmodule Arbor.RepoGuards.MemoryKnowledgeMutationsPublicSurfaceTest do
  use ExUnit.Case, async: true

  @moduletag :fast

  @root Path.expand("../../../../..", __DIR__)
  @knowledge Arbor.Memory.KnowledgeOps
  @expected_imports %{
    Arbor.Actions.Memory.Remember => [{@knowledge, :link_knowledge, 4}],
    Arbor.Actions.Memory.Connect => [{@knowledge, :link_knowledge, 4}],
    Arbor.Actions.Memory.Recall => [{@knowledge, :cascade_recall, 3}],
    Arbor.Agent.Seed => [{@knowledge, :import_knowledge_graph, 2}],
    Arbor.Memory.ReflectionProcessor.Integrations => [{@knowledge, :link_knowledge, 4}]
  }
  @retired_root_arities [
    {:link_knowledge, 4},
    {:link_knowledge, 5},
    {:cascade_recall, 3},
    {:cascade_recall, 4},
    {:import_knowledge_graph, 2}
  ]
  @retired_named_arities [{:link_knowledge, 5}, {:cascade_recall, 4}]

  test "compiled consumers import the named KnowledgeOps mutation routes" do
    imports_by_module = production_imports()

    for {module, expected} <- @expected_imports do
      assert {:ok, imports} = Map.fetch(imports_by_module, module),
             "missing compiled production module #{inspect(module)}"

      assert MapSet.subset?(MapSet.new(expected), MapSet.new(imports)),
             "#{inspect(module)} does not import #{inspect(expected)}"
    end
  end

  test "no production module imports the retired root routes" do
    bypasses =
      for {module, imports} <- production_imports(),
          {Arbor.Memory, function, arity} = import <- imports,
          {function, arity} in @retired_root_arities,
          do: {module, import}

    assert bypasses == []
  end

  test "the Memory root no longer exports mutation aliases" do
    assert Code.ensure_loaded?(Arbor.Memory)

    for {function, arity} <- @retired_root_arities do
      refute function_exported?(Arbor.Memory, function, arity)
    end
  end

  test "KnowledgeOps exports only the named mutation arities" do
    assert Code.ensure_loaded?(@knowledge)

    for {function, arity} <- @retired_named_arities do
      refute function_exported?(@knowledge, function, arity)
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
