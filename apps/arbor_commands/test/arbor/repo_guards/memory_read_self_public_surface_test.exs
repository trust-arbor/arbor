defmodule Arbor.RepoGuards.MemoryReadSelfPublicSurfaceTest do
  use ExUnit.Case, async: true

  @moduletag :fast
  @root Path.expand("../../../../..", __DIR__)
  @named Arbor.Memory.IdentityOps

  test "compiled Dashboard read imports the named Memory facade" do
    imports = production_imports()
    assert map_size(imports) > 0
    assert {@named, :read_self, 2} in Map.fetch!(imports, Arbor.Dashboard.Live.MemoryLive)

    bypasses =
      for {caller, calls} <- imports,
          {module, :read_self, arity} = call <- calls,
          module in [Arbor.Memory, Arbor.Memory.SessionOps],
          do: {caller, call, arity}

    assert bypasses == []
  end

  test "only IdentityOps exposes the observed public read" do
    for module <- [Arbor.Memory, Arbor.Memory.SessionOps, Arbor.Memory.Introspection, @named] do
      assert Code.ensure_loaded?(module)
    end

    assert function_exported?(@named, :read_self, 2)
    refute function_exported?(@named, :read_self, 1)
    refute function_exported?(@named, :read_self, 3)

    for arity <- 1..3 do
      refute function_exported?(Arbor.Memory, :read_self, arity)
      refute function_exported?(Arbor.Memory.SessionOps, :read_self, arity)
    end

    assert function_exported?(Arbor.Memory.Introspection, :read_self, 2)

    {:ok, {_module, [imports: imports]}} =
      @named |> :code.which() |> :beam_lib.chunks([:imports])

    assert {Arbor.Memory.Introspection, :read_self, 2} in imports
  end

  test "both Agent runtime introspection reads select IdentityOps explicitly" do
    routes =
      "apps/arbor_agent/lib/arbor/agent/mental_executor.ex"
      |> source_ast()
      |> collect(fn
        {:with_introspection, _, [:read_self, _args, module]} -> normalize(module)
        {:with_introspection, _, [:read_self, _args]} -> :implicit_root
        _ -> nil
      end)

    assert routes == [@named, @named]
  end

  test "Agent introspection helper forwards the selected module and keeps error handling" do
    helpers =
      "apps/arbor_agent/lib/arbor/agent/mental_executor.ex"
      |> source_ast()
      |> collect(fn
        {:defp, _, [{:with_introspection, _, params}, clauses]} -> {params, clauses}
        _ -> nil
      end)

    assert [{[function, args, module], clauses}] = helpers

    assert {:apply, _, [forwarded_module, forwarded_function, forwarded_args]} =
             Keyword.fetch!(clauses, :do)

    assert Enum.map([module, function, args], &variable/1) ==
             Enum.map([forwarded_module, forwarded_function, forwarded_args], &variable/1)

    assert Keyword.has_key?(clauses, :rescue)
    assert Keyword.has_key?(clauses, :catch)
    assert Macro.to_string(Keyword.fetch!(clauses, :catch)) =~ ":introspection_unavailable"
  end

  defp source_ast(relative) do
    @root |> Path.join(relative) |> File.read!() |> Code.string_to_quoted!()
  end

  defp collect(ast, match) do
    {_ast, found} =
      Macro.prewalk(ast, [], fn node, found ->
        case match.(node) do
          nil -> {node, found}
          hit -> {node, [hit | found]}
        end
      end)

    Enum.reverse(found)
  end

  defp normalize({:__aliases__, _, [:Arbor, :Memory, :IdentityOps]}), do: @named
  defp normalize(other), do: other

  defp variable({name, _, context}) when is_atom(name) and (is_atom(context) or is_nil(context)),
    do: {name, context}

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
