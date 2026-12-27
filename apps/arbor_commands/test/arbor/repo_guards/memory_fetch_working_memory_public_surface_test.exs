defmodule Arbor.RepoGuards.MemoryFetchWorkingMemoryPublicSurfaceTest do
  use ExUnit.Case, async: true

  @moduletag :fast
  @root Path.expand("../../../../..", __DIR__)
  @named Arbor.Memory.WorkingMemoryOps

  test "compiled consumers import the named working-memory read" do
    imports = production_imports()
    assert map_size(imports) > 0

    for consumer <- [
          Arbor.Actions.Skill.ListActive,
          Arbor.Gateway.Memory.Router,
          Arbor.Memory.ReflectionProcessor.Integrations
        ] do
      assert {@named, :fetch_working_memory, 1} in Map.fetch!(imports, consumer)
    end

    bypasses =
      for {caller, calls} <- imports,
          {module, :fetch_working_memory, 1} = call <- calls,
          module in [Arbor.Memory, Arbor.Memory.SessionOps],
          do: {caller, call}

    assert bypasses == []
  end

  test "only WorkingMemoryOps exposes the error-bearing read and delegates to the store" do
    for module <- [@named, Arbor.Memory, Arbor.Memory.SessionOps] do
      assert Code.ensure_loaded?(module)
    end

    assert function_exported?(@named, :fetch_working_memory, 1)
    refute function_exported?(Arbor.Memory, :fetch_working_memory, 1)
    refute function_exported?(Arbor.Memory.SessionOps, :fetch_working_memory, 1)

    {:ok, {_module, [imports: imports]}} =
      @named |> :code.which() |> :beam_lib.chunks([:imports])

    assert {Arbor.Memory.WorkingMemoryStore, :fetch_working_memory, 1} in imports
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
