defmodule Arbor.RepoGuards.MemoryIndexStatsPublicSurfaceTest do
  use ExUnit.Case, async: true

  @moduletag :fast

  @root Path.expand("../../../../..", __DIR__)
  @index_ops Arbor.Memory.IndexOps
  @expected_callers MapSet.new([
                      Arbor.Actions.MemoryIdentity.IntrospectMemory,
                      Arbor.Agent.AgentSeed,
                      Arbor.Memory.Retrieval
                    ])

  test "the three compiled consumers call the named index statistics surface" do
    actual =
      for {module, imports} <- production_imports(),
          {@index_ops, :index_stats, 1} <- imports,
          into: MapSet.new(),
          do: module

    assert actual == @expected_callers
  end

  test "no compiled production module imports the retired Memory root alias" do
    bypasses =
      for {module, imports} <- production_imports(),
          {Arbor.Memory, :index_stats, 1} = import <- imports,
          do: {module, import}

    assert bypasses == []
  end

  test "Memory root does not export index_stats/1 and IndexOps does" do
    assert Code.ensure_loaded?(Arbor.Memory)
    assert Code.ensure_loaded?(@index_ops)
    refute function_exported?(Arbor.Memory, :index_stats, 1)
    assert function_exported?(@index_ops, :index_stats, 1)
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
