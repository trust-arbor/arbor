defmodule Arbor.RepoGuards.MemoryGetWorkingMemoryPublicSurfaceTest do
  use ExUnit.Case, async: true

  @moduletag :fast
  @root Path.expand("../../../../..", __DIR__)
  @named Arbor.Memory.WorkingMemoryOps
  @direct_consumers [
    Arbor.Agent.HeartbeatPrompt,
    Arbor.Agent.MaintenanceServer,
    Arbor.Orchestrator.Session.ContextBuilder,
    Arbor.Memory.Lifecycle,
    Arbor.Memory.ReflectionProcessor,
    Arbor.Memory.ReflectionProcessor.Integrations,
    Arbor.Memory.Host.AIProvider
  ]

  test "compiled consumers import the named working-memory read" do
    imports = production_imports()
    assert map_size(imports) > 0

    for consumer <- @direct_consumers do
      assert {@named, :get_working_memory, 1} in Map.fetch!(imports, consumer)
    end

    bypasses =
      for {caller, calls} <- imports,
          {module, :get_working_memory, 1} = call <- calls,
          module in [Arbor.Memory, Arbor.Memory.SessionOps],
          do: {caller, call}

    assert bypasses == []
  end

  test "only WorkingMemoryOps exports the raw read and delegates to the store" do
    for module <- [@named, Arbor.Memory, Arbor.Memory.SessionOps] do
      assert Code.ensure_loaded?(module)
    end

    assert function_exported?(@named, :get_working_memory, 1)
    refute function_exported?(@named, :get_working_memory, 0)
    refute function_exported?(@named, :get_working_memory, 2)
    refute function_exported?(Arbor.Memory, :get_working_memory, 1)
    refute function_exported?(Arbor.Memory.SessionOps, :get_working_memory, 1)

    {:ok, {_module, [imports: imports]}} =
      @named |> :code.which() |> :beam_lib.chunks([:imports])

    assert {Arbor.Memory.WorkingMemoryStore, :get_working_memory, 1} in imports
  end

  test "Agent's dynamic working-memory read selects the named facade explicitly" do
    source =
      @root
      |> Path.join("apps/arbor_agent/lib/arbor/agent/mental_executor.ex")
      |> File.read!()
      |> Code.string_to_quoted!()

    {_source, routes} =
      Macro.prewalk(source, [], fn
        {:with_memory_bridge, _, [:get_working_memory, args, module]} = node, routes ->
          {node, [{args, module} | routes]}

        {:with_memory_bridge, _, [:get_working_memory, args]} = node, routes ->
          {node, [{args, :implicit_root} | routes]}

        node, routes ->
          {node, routes}
      end)

    assert [{args, module}] = Enum.reverse(routes)
    assert Macro.to_string(args) == "[agent_id]"
    assert Macro.to_string(module) == "Arbor.Memory.WorkingMemoryOps"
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
