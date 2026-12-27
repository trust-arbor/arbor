defmodule Arbor.RepoGuards.MemoryIdentityInsightPublicSurfaceTest do
  use ExUnit.Case, async: true

  @moduletag :fast

  @root Path.expand("../../../../..", __DIR__)
  @identity Arbor.Memory.IdentityOps
  @routes [{:get_self_knowledge, 1}, {:add_insight, 3}, {:add_insight, 4}]
  @expected_imports MapSet.new([
                      {Arbor.Agent.AgentSeed, :get_self_knowledge, 1},
                      {Arbor.Agent.HeartbeatPrompt, :get_self_knowledge, 1},
                      {Arbor.Agent.Lifecycle, :get_self_knowledge, 1},
                      {Arbor.Agent.Seed, :get_self_knowledge, 1},
                      {Arbor.Dashboard.Live.MemoryLive, :get_self_knowledge, 1},
                      {Arbor.Orchestrator.Session.ContextBuilder, :get_self_knowledge, 1},
                      {Arbor.Actions.MemoryIdentity.AddInsight, :add_insight, 4},
                      {Arbor.Agent.Eval.TrialRunner, :add_insight, 4},
                      {Arbor.Agent.Lifecycle, :add_insight, 4},
                      {Arbor.Memory.Host.AIProvider, :get_self_knowledge, 1}
                    ])

  test "compiled production callers import the named identity routes" do
    actual =
      for {module, imports} <- production_imports(),
          {@identity, function, arity} <- imports,
          {function, arity} in @routes,
          into: MapSet.new(),
          do: {module, function, arity}

    assert actual == @expected_imports
  end

  test "no compiled production caller imports the retired Memory root routes" do
    bypasses =
      for {module, imports} <- production_imports(),
          {Arbor.Memory, function, arity} = import <- imports,
          {function, arity} in @routes,
          do: {module, import}

    assert bypasses == []
  end

  test "only IdentityOps exports the identity read and insight write arities" do
    assert Code.ensure_loaded?(Arbor.Memory)
    assert Code.ensure_loaded?(@identity)

    for {function, arity} <- @routes do
      refute function_exported?(Arbor.Memory, function, arity)
      assert function_exported?(@identity, function, arity)
    end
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
