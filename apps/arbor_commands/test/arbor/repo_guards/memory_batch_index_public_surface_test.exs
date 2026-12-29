defmodule Arbor.RepoGuards.MemoryBatchIndexPublicSurfaceTest do
  use ExUnit.Case, async: true

  @moduletag :fast

  @root Path.expand("../../../../..", __DIR__)
  @retired_arities [{:batch_index, 2}, {:batch_index, 3}]

  test "Retrieval calls the private batch owner directly" do
    imports = imports_of(Arbor.Memory.Retrieval)

    assert {Arbor.Memory.IndexOps.Core, :batch_index, 3} in imports
    refute {Arbor.Memory.IndexOps, :batch_index, 3} in imports
    refute {Arbor.Memory, :batch_index, 3} in imports
  end

  test "Root and IndexOps keep batch indexing internal" do
    Code.ensure_loaded!(Arbor.Memory)
    Code.ensure_loaded!(Arbor.Memory.IndexOps)
    Code.ensure_loaded!(Arbor.Memory.IndexOps.Core)

    for {function, arity} <- @retired_arities do
      refute function_exported?(Arbor.Memory, function, arity)
      refute function_exported?(Arbor.Memory.IndexOps, function, arity)
      assert function_exported?(Arbor.Memory.IndexOps.Core, function, arity)
    end
  end

  test "no compiled production caller imports root batch indexing" do
    production = production_imports()
    assert map_size(production) > 0, "compiled production import scan is empty"

    assert Map.has_key?(production, Arbor.Memory.Retrieval),
           "compiled production import scan omitted Retrieval"

    bypasses =
      for {module, imports} <- production,
          {Arbor.Memory, function, arity} = import <- imports,
          {function, arity} in @retired_arities,
          do: {module, import}

    assert bypasses == []
  end

  defp imports_of(module) do
    Code.ensure_loaded!(module)

    {:ok, {^module, [imports: imports]}} =
      module |> :code.which() |> :beam_lib.chunks([:imports])

    imports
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
