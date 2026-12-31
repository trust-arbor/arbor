defmodule Arbor.RepoGuards.MemorySkillVersionManifestPublicSurfaceTest do
  use ExUnit.Case, async: true

  @moduletag :fast
  @root Path.expand("../../../../..", __DIR__)
  @host Arbor.Memory.Host.SkillManifest
  @consumer Arbor.Orchestrator.SecurityQualification

  test "compiled qualification imports only the canonical product host manifest" do
    imports = production_imports()
    assert map_size(imports) > 0
    assert {@host, :get, 1} in Map.fetch!(imports, @consumer)

    bypasses =
      for {caller, calls} <- imports,
          {target, :skill_version_manifest, 1} = call <- calls,
          target in [Arbor.Memory, Arbor.Memory.WorkingMemoryOps],
          do: {caller, call}

    assert bypasses == []
  end

  test "the host owns the fixed composition and the generic method is retired" do
    assert Code.ensure_loaded?(@host)
    assert Code.ensure_loaded?(Arbor.Memory.WorkingMemoryOps)
    assert Code.ensure_loaded?(Arbor.Memory)
    assert function_exported?(@host, :get, 1)
    refute function_exported?(Arbor.Memory.WorkingMemoryOps, :skill_version_manifest, 1)
    refute function_exported?(Arbor.Memory, :skill_version_manifest, 1)

    {:ok, {_module, [imports: imports]}} =
      @host |> :code.which() |> :beam_lib.chunks([:imports])

    assert {Arbor.Memory.WorkingMemoryOps, :fetch_working_memory, 1} in imports
    refute {Arbor.Memory.WorkingMemoryStore, :fetch_working_memory, 1} in imports
    assert {Arbor.Common.SkillLibrary, :version_manifest, 2} in imports

    refute Enum.any?(imports, fn {module, function, _arity} ->
             module == Application and function in [:get_env, :fetch_env, :fetch_env!]
           end)
  end

  test "generic Memory has no SkillLibrary manifest call" do
    calls =
      for {caller, imports} <- production_imports(),
          String.starts_with?(Atom.to_string(caller), "Elixir.Arbor.Memory"),
          not String.starts_with?(Atom.to_string(caller), "Elixir.Arbor.Memory.Host"),
          {Arbor.Common.SkillLibrary, :version_manifest, 2} = call <- imports,
          do: {caller, call}

    assert calls == []
  end

  test "canonical host implementation retains not-found and unavailable branches" do
    source =
      @root
      |> Path.join("apps/arbor_memory_host/lib/arbor/memory/host/skill_manifest.ex")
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
