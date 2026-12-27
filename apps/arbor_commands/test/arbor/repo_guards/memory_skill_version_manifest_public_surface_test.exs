defmodule Arbor.RepoGuards.MemorySkillVersionManifestPublicSurfaceTest do
  use ExUnit.Case, async: true

  @moduletag :fast
  @root Path.expand("../../../../..", __DIR__)
  @named Arbor.Memory.WorkingMemoryOps
  @consumer Arbor.Orchestrator.SecurityQualification

  test "compiled qualification imports the named working-memory facade" do
    imports = production_imports()
    assert map_size(imports) > 0
    assert {@named, :skill_version_manifest, 1} in Map.fetch!(imports, @consumer)

    bypasses =
      for {caller, calls} <- imports,
          {Arbor.Memory, :skill_version_manifest, 1} = call <- calls,
          do: {caller, call}

    assert bypasses == []
  end

  test "only WorkingMemoryOps exposes the skill-version manifest" do
    assert Code.ensure_loaded?(@named)
    assert Code.ensure_loaded?(Arbor.Memory)
    assert function_exported?(@named, :skill_version_manifest, 1)
    refute function_exported?(Arbor.Memory, :skill_version_manifest, 1)

    {:ok, {_module, [imports: imports]}} =
      @named |> :code.which() |> :beam_lib.chunks([:imports])

    assert {Arbor.Memory.WorkingMemoryStore, :fetch_working_memory, 1} in imports
    assert {Arbor.Common.SkillLibrary, :version_manifest, 2} in imports
  end

  test "named implementation retains not-found and unavailable branches" do
    source =
      @root
      |> Path.join("apps/arbor_memory/lib/arbor/memory/working_memory_ops.ex")
      |> File.read!()

    assert source =~ "{:error, :skill_manifest_unavailable}"
    assert source =~ "{:error, :not_found}"
    assert source =~ "rescue"
    assert source =~ "catch"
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
