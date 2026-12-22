defmodule Arbor.RepoGuards.MemorySeedPreferencesPublicSurfaceTest do
  use ExUnit.Case, async: true

  @moduletag :fast

  @root Path.expand("../../../../..", __DIR__)
  @identity Arbor.Memory.IdentityOps
  @route_arities [
    {:get_preferences, 1},
    {:serialize_preferences, 1},
    {:deserialize_preferences, 1},
    {:save_preferences_for_agent, 2}
  ]
  @unused_arities [
    {:introspect_preferences, 1},
    {:set_context_preference, 3},
    {:get_context_preference, 2},
    {:get_context_preference, 3}
  ]
  @expected_imports MapSet.new([
                      {Arbor.Agent.Seed, :get_preferences, 1},
                      {Arbor.Agent.Seed, :serialize_preferences, 1},
                      {Arbor.Agent.Seed, :deserialize_preferences, 1},
                      {Arbor.Agent.Seed, :save_preferences_for_agent, 2}
                    ])

  test "exact compiled production caller imports named preference routes" do
    imports =
      for {module, module_imports} <- production_imports(),
          {@identity, function, arity} <- module_imports,
          {function, arity} in @route_arities,
          do: {module, function, arity}

    assert MapSet.new(imports) == @expected_imports
  end

  test "no production module imports retired Memory root preference routes" do
    bypasses =
      for {module, imports} <- production_imports(),
          {Arbor.Memory, function, arity} = import <- imports,
          {function, arity} in @route_arities,
          do: {module, import}

    assert bypasses == []
  end

  test "Memory root no longer exports the preference aliases" do
    assert Code.ensure_loaded?(Arbor.Memory)

    for {function, arity} <- @route_arities ++ @unused_arities do
      refute function_exported?(Arbor.Memory, function, arity)
    end
  end

  test "IdentityOps retains the named Seed preference arities" do
    assert Code.ensure_loaded?(@identity)

    for {function, arity} <- @route_arities do
      assert function_exported?(@identity, function, arity)
    end
  end

  test "unused preference aliases are absent from compiled callers and IdentityOps" do
    assert Code.ensure_loaded?(@identity)

    imports =
      for {module, module_imports} <- production_imports(),
          {target, function, arity} <- module_imports,
          target in [Arbor.Memory, @identity],
          {function, arity} in @unused_arities,
          do: {module, target, function, arity}

    assert imports == []

    for {function, arity} <- @unused_arities do
      refute function_exported?(@identity, function, arity)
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
