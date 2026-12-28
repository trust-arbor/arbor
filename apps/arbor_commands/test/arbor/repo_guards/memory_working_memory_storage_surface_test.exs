defmodule Arbor.RepoGuards.MemoryWorkingMemoryStorageSurfaceTest do
  use ExUnit.Case, async: true

  @moduletag :fast
  @root Path.expand("../../../../..", __DIR__)
  @operations [load_working_memory: 1, save_working_memory: 2]
  @updates [index_notes: 2, apply_updates: 2]
  @callers %{
    Arbor.Actions.Memory.LoadWorking => [load_working_memory: 1],
    Arbor.Actions.Memory.SaveWorking => [save_working_memory: 2],
    Arbor.Agent.AgentSeed => @operations,
    Arbor.Agent.Eval.TrialRunner => @operations,
    Arbor.Agent.Seed => [save_working_memory: 2],
    Arbor.Dashboard.Live.MemoryLive => [load_working_memory: 1],
    Arbor.Gateway.Memory.Router => [save_working_memory: 2]
  }

  test "compiled consumers use WorkingMemoryOps for storage" do
    imports = production_imports()

    for {caller, operations} <- @callers, {function, arity} <- operations do
      assert {Arbor.Memory.WorkingMemoryOps, function, arity} in Map.fetch!(imports, caller)
    end

    bypasses =
      for {caller, caller_imports} <- imports,
          {target, function, arity} = import <- caller_imports,
          target in [Arbor.Memory, Arbor.Memory.SessionOps],
          {function, arity} in @operations,
          do: {caller, import}

    assert bypasses == []
  end

  test "the named storage surface delegates directly without unused load options" do
    assert Code.ensure_loaded?(Arbor.Memory.WorkingMemoryOps)

    {:ok, {_module, [imports: imports]}} =
      Arbor.Memory.WorkingMemoryOps |> :code.which() |> :beam_lib.chunks([:imports])

    for {function, arity} <- @operations do
      assert function_exported?(Arbor.Memory.WorkingMemoryOps, function, arity)
      assert {Arbor.Memory.WorkingMemoryStore, function, arity} in imports
    end

    for {function, arity} <- @updates do
      assert function_exported?(Arbor.Memory.WorkingMemoryOps, function, arity)
      assert {Arbor.Memory.WorkingMemoryUpdates, function, arity} in imports
    end

    assert length(Arbor.Memory.WorkingMemoryOps.__info__(:functions)) == 13
    refute function_exported?(Arbor.Memory.WorkingMemoryOps, :load_working_memory, 2)
  end

  test "the root and SessionOps retire both load arities and save" do
    for module <- [Arbor.Memory, Arbor.Memory.SessionOps] do
      assert Code.ensure_loaded?(module)

      for {function, arity} <- @operations ++ [load_working_memory: 2] do
        refute function_exported?(module, function, arity)
      end
    end
  end

  test "the root retires value aliases and model update aliases" do
    assert Code.ensure_loaded?(Arbor.Memory)

    for {function, arity} <- [
          new_working_memory: 1,
          activate_working_memory_skill: 2,
          index_memory_notes: 2,
          apply_working_memory_updates: 2
        ] do
      refute function_exported?(Arbor.Memory, function, arity)
    end
  end

  test "model-authored updates keep the bridge arguments and error fallback" do
    routes =
      collect("apps/arbor_actions/lib/arbor/actions/session_memory.ex", fn
        {{:., _, [{:__aliases__, _, [:SessionMemory]}, :bridge]}, _,
         [target, operation, args, fallback]}
        when operation in [
               :index_notes,
               :apply_updates,
               :index_memory_notes,
               :apply_working_memory_updates
             ] ->
          {module(target), operation, Macro.to_string(args), Macro.to_string(fallback)}

        _ ->
          nil
      end)

    assert routes == [
             {Arbor.Memory.WorkingMemoryOps, :index_notes, "[agent_id, turn_data]",
              "{:error, :memory_unavailable}"},
             {Arbor.Memory.WorkingMemoryOps, :apply_updates, "[agent_id, params]",
              "{:error, :memory_unavailable}"}
           ]
  end

  test "belief recall keeps its existing bridge arguments and map fallback" do
    routes =
      collect("apps/arbor_actions/lib/arbor/actions/session_memory.ex", fn
        {{:., _, [{:__aliases__, _, [:Arbor, :Actions, :SessionMemory]}, :bridge]}, _,
         [target, :load_working_memory, args, fallback]} ->
          {module(target), Macro.to_string(args), Macro.to_string(fallback)}

        _ ->
          nil
      end)

    assert routes == [{Arbor.Memory.WorkingMemoryOps, "[agent_id]", "%{}"}]
  end

  test "the complete configured Skill provider uses its trusted configuration seam" do
    defaults =
      collect("apps/arbor_actions/lib/arbor/actions/config.ex", fn
        {{:., _, [{:__aliases__, _, [:Application]}, :get_env]}, _,
         [:arbor_actions, :memory_module, target]} ->
          module(target)

        _ ->
          nil
      end)

    assert [provider] = defaults
    refute provider in [Arbor.Memory, Arbor.Memory.SessionOps, Arbor.Memory.WorkingMemoryStore]
    assert Code.ensure_loaded?(provider)

    for {function, arity} <- [
          load_working_memory: 1,
          save_working_memory: 2,
          activate_working_memory_skill: 2
        ] do
      assert function_exported?(provider, function, arity)
    end

    unless provider == Arbor.Memory.WorkingMemoryOps do
      {:ok, {_module, [imports: imports]}} =
        provider |> :code.which() |> :beam_lib.chunks([:imports])

      for {function, arity} <- @operations do
        assert {Arbor.Memory.WorkingMemoryOps, function, arity} in imports
      end
    end
  end

  test "Gateway MCP detail keeps the load bridge argument list on the named facade" do
    routes =
      collect("apps/arbor_gateway/lib/arbor/gateway/mcp/handler.ex", fn
        {:bridge_call, _, [target, :load_working_memory, args]} ->
          {module(target), Macro.to_string(args)}

        _ ->
          nil
      end)

    assert routes == [{Arbor.Memory.WorkingMemoryOps, "[agent_id]"}]
  end

  defp module({:__aliases__, _, parts}), do: Module.concat(parts)
  defp module(other), do: other

  defp collect(relative, match) do
    ast = @root |> Path.join(relative) |> File.read!() |> Code.string_to_quoted!()

    {_ast, found} =
      Macro.prewalk(ast, [], fn node, found ->
        case match.(node) do
          nil -> {node, found}
          hit -> {node, [hit | found]}
        end
      end)

    Enum.reverse(found)
  end

  defp production_imports do
    ebin = Application.app_dir(:arbor_memory, "ebin")

    beam_paths =
      Path.wildcard(Path.join(Path.dirname(Path.dirname(ebin)), "*/ebin/Elixir.*.beam"))

    assert beam_paths != [], "missing compiled production modules"

    Enum.flat_map(beam_paths, fn path ->
      {:ok, {module, [imports: imports, compile_info: info]}} =
        :beam_lib.chunks(String.to_charlist(path), [:imports, :compile_info])

      source = info |> Keyword.fetch!(:source) |> List.to_string() |> Path.expand()

      if String.match?(Path.relative_to(source, @root), ~r{\A(?:apps|packages)/[^/]+/lib/}),
        do: [{module, imports}],
        else: []
    end)
    |> Map.new()
  end
end
