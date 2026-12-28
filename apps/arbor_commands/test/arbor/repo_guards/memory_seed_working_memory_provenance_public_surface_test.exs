defmodule Arbor.RepoGuards.MemorySeedWorkingMemoryProvenancePublicSurfaceTest do
  use ExUnit.Case, async: true

  @moduletag :fast

  @root Path.expand("../../../../..", __DIR__)
  @facade Arbor.Memory.WorkingMemoryOps
  @store Arbor.Memory.WorkingMemoryStore
  @route_arities [
    {:export_working_memory_provenance_snapshot, 1},
    {:working_memory_provenance_snapshot?, 1},
    {:validate_working_memory_provenance_snapshot, 2},
    {:import_working_memory_provenance_snapshot, 2}
  ]

  test "Agent Seed imports the four named working-memory provenance routes" do
    imports = production_imports()

    for {function, arity} <- @route_arities do
      assert {@facade, function, arity} in Map.fetch!(imports, Arbor.Agent.Seed)
    end
  end

  test "production code no longer imports the root or SessionOps provenance aliases" do
    bypasses =
      for {module, imports} <- production_imports(),
          {target, function, arity} = import <- imports,
          target in [Arbor.Memory, Arbor.Memory.SessionOps],
          {function, arity} in @route_arities,
          do: {module, import}

    assert bypasses == []
  end

  test "the root and SessionOps no longer export provenance aliases" do
    for module <- [Arbor.Memory, Arbor.Memory.SessionOps] do
      assert Code.ensure_loaded?(module)

      for {function, arity} <- @route_arities do
        refute function_exported?(module, function, arity)
      end
    end
  end

  test "the named facade delegates the four operations directly to the store" do
    assert Code.ensure_loaded?(@facade)
    imports = Map.fetch!(production_imports(), @facade)

    for {function, arity} <- @route_arities do
      assert function_exported?(@facade, function, arity)
      assert {@store, function, arity} in imports
    end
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
