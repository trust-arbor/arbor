defmodule Arbor.RepoGuards.MemoryWorkingMemorySerializationPublicSurfaceTest do
  use ExUnit.Case, async: true

  @moduletag :fast
  @root Path.expand("../../../../..", __DIR__)
  @named Arbor.Memory.WorkingMemoryOps
  @routes [:serialize_working_memory, :deserialize_working_memory]
  @expected_imports MapSet.new([
                      {Arbor.Agent.Seed, :serialize_working_memory},
                      {Arbor.Agent.Seed, :deserialize_working_memory},
                      {Arbor.Gateway.Memory.Router, :serialize_working_memory},
                      {Arbor.Gateway.Memory.Router, :deserialize_working_memory}
                    ])

  test "exact compiled production callers import the named serialization routes" do
    imports =
      for {caller, module_imports} <- production_imports(),
          {@named, function, 1} <- module_imports,
          function in @routes,
          do: {caller, function}

    assert MapSet.new(imports) == @expected_imports
  end

  test "no production module imports retired root or SessionOps serialization routes" do
    bypasses =
      for {caller, imports} <- production_imports(),
          {module, function, 1} = import <- imports,
          module in [Arbor.Memory, Arbor.Memory.SessionOps],
          function in @routes,
          do: {caller, import}

    assert bypasses == []
  end

  test "only WorkingMemoryOps exports the pair and delegates to the internal value implementation" do
    for module <- [@named, Arbor.Memory, Arbor.Memory.SessionOps] do
      assert Code.ensure_loaded?(module)
    end

    for function <- @routes do
      assert function_exported?(@named, function, 1)
      refute function_exported?(Arbor.Memory, function, 1)
      refute function_exported?(Arbor.Memory.SessionOps, function, 1)
    end

    {:ok, {_module, [imports: imports]}} =
      @named |> :code.which() |> :beam_lib.chunks([:imports])

    assert {Arbor.Memory.WorkingMemory.Core, :serialize, 1} in imports
    assert {Arbor.Memory.WorkingMemory.Core, :deserialize, 1} in imports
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
