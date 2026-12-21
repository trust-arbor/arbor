defmodule Arbor.RepoGuards.MemorySeedGoalsPublicSurfaceTest do
  use ExUnit.Case, async: true

  @moduletag :fast

  @root Path.expand("../../../../..", __DIR__)
  @goals Arbor.Memory.Goals
  @route_arities [
    {:export_goal_provenance_snapshot, 1},
    {:goal_provenance_snapshot?, 1},
    {:validate_goal_provenance_snapshot, 2},
    {:validate_goal_import, 2},
    {:import_goal_provenance_snapshot, 2},
    {:import_goals, 2}
  ]
  @expected_imports MapSet.new(
                      for {function, arity} <- @route_arities,
                          do: {Arbor.Agent.Seed, function, arity}
                    )

  test "Agent Seed imports exactly the six named goal snapshot routes" do
    imports =
      for {module, module_imports} <- production_imports(),
          {@goals, function, arity} <- module_imports,
          {function, arity} in @route_arities,
          do: {module, function, arity}

    assert MapSet.new(imports) == @expected_imports
  end

  test "no production module imports the retired Memory root goal snapshot routes" do
    bypasses =
      for {module, imports} <- production_imports(),
          {Arbor.Memory, function, arity} = import <- imports,
          {function, arity} in @route_arities,
          do: {module, import}

    assert bypasses == []
  end

  test "Memory root no longer exports the goal snapshot aliases" do
    assert Code.ensure_loaded?(Arbor.Memory)

    for {function, arity} <- @route_arities do
      refute function_exported?(Arbor.Memory, function, arity)
    end
  end

  test "Goals exports the named Seed snapshot and import routes" do
    assert Code.ensure_loaded?(@goals)

    for {function, arity} <- @route_arities do
      assert function_exported?(@goals, function, arity)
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
