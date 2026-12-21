defmodule Arbor.RepoGuards.MemoryBasicConsolidatePublicSurfaceTest do
  use ExUnit.Case, async: true

  @moduletag :fast

  @root Path.expand("../../../../..", __DIR__)
  @knowledge Arbor.Memory.KnowledgeOps
  @expected_imports MapSet.new([{Arbor.Actions.Memory.Consolidate, 2}])

  test "exact compiled production callers import the named basic consolidation route" do
    imports =
      for {module, module_imports} <- production_imports(),
          {@knowledge, :consolidate, arity} <- module_imports,
          arity in [1, 2],
          do: {module, arity}

    assert MapSet.new(imports) == @expected_imports
  end

  test "no production module imports the retired root consolidation route" do
    bypasses =
      for {module, imports} <- production_imports(),
          {Arbor.Memory, :consolidate, arity} = import <- imports,
          arity in [1, 2],
          do: {module, import}

    assert bypasses == []
  end

  test "the Memory root no longer exports basic consolidation aliases" do
    assert Code.ensure_loaded?(Arbor.Memory)
    refute function_exported?(Arbor.Memory, :consolidate, 1)
    refute function_exported?(Arbor.Memory, :consolidate, 2)
  end

  test "KnowledgeOps exposes only the named basic consolidation arity" do
    assert Code.ensure_loaded?(@knowledge)
    refute function_exported?(@knowledge, :consolidate, 1)
    assert function_exported?(@knowledge, :consolidate, 2)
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
