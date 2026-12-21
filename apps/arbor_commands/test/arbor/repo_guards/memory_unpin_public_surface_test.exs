defmodule Arbor.RepoGuards.MemoryUnpinPublicSurfaceTest do
  use ExUnit.Case, async: true

  @moduletag :fast

  @root Path.expand("../../../../..", __DIR__)
  @identity Arbor.Memory.IdentityOps
  @expected_imports MapSet.new([{Arbor.Actions.MemoryCognitive.UnpinMemory, 2}])

  test "the exact compiled production caller imports the named unpin route" do
    imports =
      for {module, module_imports} <- production_imports(),
          {@identity, :unpin_memory, 2} <- module_imports,
          do: {module, 2}

    assert MapSet.new(imports) == @expected_imports
  end

  test "no production module imports the retired root unpin route" do
    bypasses =
      for {module, imports} <- production_imports(),
          {Arbor.Memory, :unpin_memory, 2} = import <- imports,
          do: {module, import}

    assert bypasses == []
  end

  test "the Memory root no longer exports the unpin alias" do
    assert Code.ensure_loaded?(Arbor.Memory)
    refute function_exported?(Arbor.Memory, :unpin_memory, 2)
  end

  test "IdentityOps retains the named unpin route" do
    assert Code.ensure_loaded?(@identity)
    assert function_exported?(@identity, :unpin_memory, 2)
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
