defmodule Arbor.RepoGuards.MemoryLifecycleSnapshotPublicSurfaceTest do
  use ExUnit.Case, async: true

  @moduletag :fast

  @root Path.expand("../../../../..", __DIR__)
  @identity Arbor.Memory.IdentityOps
  @expected_imports MapSet.new([{Arbor.Agent.Lifecycle, 1}])

  test "the exact compiled production caller imports the named identity route" do
    imports =
      for {module, module_imports} <- production_imports(),
          {@identity, :persist_self_knowledge_snapshot, 1} <- module_imports,
          do: {module, 1}

    assert MapSet.new(imports) == @expected_imports
  end

  test "no production module imports the retired Memory root snapshot route" do
    bypasses =
      for {module, imports} <- production_imports(),
          {Arbor.Memory, :persist_self_knowledge_snapshot, 1} = import <- imports,
          do: {module, import}

    assert bypasses == []
  end

  test "Memory root no longer exports the snapshot alias" do
    assert Code.ensure_loaded?(Arbor.Memory)
    refute function_exported?(Arbor.Memory, :persist_self_knowledge_snapshot, 1)
  end

  test "IdentityOps retains the named snapshot route" do
    assert Code.ensure_loaded?(@identity)
    assert function_exported?(@identity, :persist_self_knowledge_snapshot, 1)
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
