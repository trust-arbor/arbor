defmodule Arbor.RepoGuards.MemoryPrivateGoalsPublicSurfaceTest do
  use ExUnit.Case, async: true

  @moduletag :fast

  @root Path.expand("../../../../..", __DIR__)
  @goals Arbor.Memory.Goals
  @route_arities [{:put_private_goal, 3}, {:private_goal_context, 2}]
  @expected_imports MapSet.new([
                      {Arbor.Orchestrator.Session, :put_private_goal, 3},
                      {Arbor.Orchestrator.Session.PrivateMemory, :private_goal_context, 2}
                    ])

  test "Orchestrator imports exactly the two named private goal routes through Goals" do
    imports =
      for {module, module_imports} <- production_imports(),
          {@goals, function, arity} <- module_imports,
          {function, arity} in @route_arities,
          do: {module, function, arity}

    assert MapSet.new(imports) == @expected_imports
  end

  test "no production module imports the retired Memory root private goal routes" do
    bypasses =
      for {module, imports} <- production_imports(),
          {Arbor.Memory, function, arity} = import <- imports,
          {function, arity} in @route_arities,
          do: {module, import}

    assert bypasses == []
  end

  test "Memory root no longer exports the two private goal aliases" do
    assert Code.ensure_loaded?(Arbor.Memory)

    for {function, arity} <- @route_arities do
      refute function_exported?(Arbor.Memory, function, arity)
    end
  end

  test "Goals exports the two named private goal routes" do
    assert Code.ensure_loaded?(@goals)

    for {function, arity} <- @route_arities do
      assert function_exported?(@goals, function, arity)
    end
  end

  defp production_imports do
    ebin = Application.app_dir(:arbor_orchestrator, "ebin")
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
