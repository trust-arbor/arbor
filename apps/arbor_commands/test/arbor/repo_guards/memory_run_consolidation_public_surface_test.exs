defmodule Arbor.RepoGuards.MemoryRunConsolidationPublicSurfaceTest do
  use ExUnit.Case, async: true

  @moduletag :fast

  @root Path.expand("../../../../..", __DIR__)
  @knowledge Arbor.Memory.KnowledgeOps
  @expected_imports MapSet.new([
                      {Arbor.Agent.AgentSeed, 1},
                      {Arbor.Agent.MaintenanceServer, 2},
                      {Arbor.Memory.ReflectionProcessor.Integrations, 1}
                    ])

  test "exact compiled production callers import the named consolidation route" do
    imports =
      for {module, module_imports} <- production_imports(),
          {@knowledge, :run_consolidation, arity} <- module_imports,
          arity in [1, 2],
          do: {module, arity}

    assert MapSet.new(imports) == @expected_imports
  end

  test "no production module imports the root consolidation route" do
    bypasses =
      for {module, imports} <- production_imports(),
          {Arbor.Memory, :run_consolidation, arity} = import <- imports,
          arity in [1, 2],
          do: {module, import}

    assert bypasses == []
  end

  test "the Memory root no longer exports consolidation aliases" do
    assert Code.ensure_loaded?(Arbor.Memory)
    refute function_exported?(Arbor.Memory, :run_consolidation, 1)
    refute function_exported?(Arbor.Memory, :run_consolidation, 2)
  end

  test "KnowledgeOps retains both named consolidation arities" do
    assert Code.ensure_loaded?(@knowledge)
    assert function_exported?(@knowledge, :run_consolidation, 1)
    assert function_exported?(@knowledge, :run_consolidation, 2)
  end

  defp production_imports do
    ebin = Application.app_dir(:arbor_agent, "ebin")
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
