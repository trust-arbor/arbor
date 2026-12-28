defmodule Arbor.RepoGuards.MemoryIntentsPublicSurfaceTest do
  use ExUnit.Case, async: true

  @moduletag :fast
  @root Path.expand("../../../../..", __DIR__)
  @surface [
    block_intent: 3,
    complete_intent: 2,
    emit_intent: 2,
    emit_percept: 2,
    fail_intent: 3,
    get_intent: 2,
    lock_intent: 2,
    locked_intents: 1,
    pending_intentions: 1,
    pending_intentions: 2,
    pending_intents_for_goal: 2,
    prune_stale_intents: 2,
    recent_intents: 2,
    recent_percepts: 2,
    record_intent: 2,
    record_percept: 2,
    subscribe_to_intents: 2,
    subscribe_to_percepts: 2,
    unlock_stale_intents: 3,
    unsubscribe: 1
  ]
  @bridge [
    :emit_intent,
    :emit_percept,
    :subscribe_to_intents,
    :subscribe_to_percepts,
    :unsubscribe
  ]
  @callers %{
    Arbor.Agent.AgentSeed => [
      complete_intent: 2,
      fail_intent: 3,
      get_intent: 2,
      pending_intents_for_goal: 2
    ],
    Arbor.Agent.Eval.TrialRunner => [record_intent: 2],
    Arbor.Agent.Executor => [
      complete_intent: 2,
      emit_percept: 2,
      fail_intent: 3,
      get_intent: 2,
      record_percept: 2,
      subscribe_to_intents: 2,
      unsubscribe: 1
    ],
    Arbor.Agent.ExecutorIntegration => [
      emit_intent: 2,
      lock_intent: 2,
      pending_intentions: 2,
      prune_stale_intents: 2,
      record_intent: 2,
      subscribe_to_percepts: 2,
      unlock_stale_intents: 3
    ],
    Arbor.Agent.HeartbeatPrompt => [pending_intents_for_goal: 2, recent_percepts: 2],
    Arbor.Agent.ReasoningLoop => [emit_intent: 2, record_intent: 2, subscribe_to_percepts: 2],
    Arbor.Agent.Seed => [recent_intents: 2, recent_percepts: 2],
    Arbor.Orchestrator.Session.ContextBuilder => [pending_intentions: 1, recent_percepts: 2]
  }

  test "compiled consumers use Intents without root or internal bypasses" do
    imports = production_imports()

    for {caller, operations} <- @callers, {function, arity} <- operations do
      assert {Arbor.Memory.Intents, function, arity} in Map.fetch!(imports, caller)
    end

    bypasses =
      for {caller, caller_imports} <- imports,
          not String.starts_with?(Atom.to_string(caller), "Elixir.Arbor.Memory"),
          {target, function, arity} = import <- caller_imports,
          target in [
            Arbor.Memory,
            Arbor.Memory.GoalIntentOps,
            Arbor.Memory.IntentStore,
            Arbor.Memory.Bridge
          ],
          {function, arity} in @surface,
          do: {caller, import}

    assert bypasses == []
  end

  test "the bounded facade delegates directly and retires old convenience aliases" do
    assert Code.ensure_loaded?(Arbor.Memory.Intents)
    assert Enum.sort(Arbor.Memory.Intents.__info__(:functions)) == Enum.sort(@surface)

    {:ok, {_module, [imports: imports]}} =
      Arbor.Memory.Intents |> :code.which() |> :beam_lib.chunks([:imports])

    for {function, arity} <- @surface do
      target = if function in @bridge, do: Arbor.Memory.Bridge, else: Arbor.Memory.IntentStore
      internal = if function == :prune_stale_intents, do: :prune_stale, else: function
      assert {target, internal, arity} in imports
    end

    retired =
      @surface ++
        [
          recent_intents: 1,
          recent_percepts: 1,
          fail_intent: 2,
          unlock_stale_intents: 1,
          unlock_stale_intents: 2
        ]

    for module <- [Arbor.Memory, Arbor.Memory.GoalIntentOps] do
      assert Code.ensure_loaded?(module)

      for {function, arity} <- retired do
        refute function_exported?(module, function, arity)
      end
    end
  end

  test "Actions names Intents and preserves each argument list and unavailable fallback" do
    routes =
      for file <- ["session_execution", "session_goals", "session_memory"],
          route <-
            collect("apps/arbor_actions/lib/arbor/actions/#{file}.ex", fn
              {{:., _, [{:__aliases__, _, parts}, :bridge]}, _,
               [target, operation, args, fallback]}
              when parts in [[:SessionMemory], [:Arbor, :Actions, :SessionMemory]] and
                     is_atom(operation) ->
                if Keyword.has_key?(@surface, operation),
                  do:
                    {operation, module(target), Macro.to_string(args), Macro.to_string(fallback)}

              _ ->
                nil
            end),
          do: route

    assert Enum.sort(routes) ==
             Enum.sort([
               {:record_percept, Arbor.Memory.Intents, "[agent_id, percept]", ":ok"},
               {:pending_intents_for_goal, Arbor.Memory.Intents, "[agent_id, goal_id]", "[]"},
               {:record_intent, Arbor.Memory.Intents, "[agent_id, intent]", "nil"},
               {:prune_stale_intents, Arbor.Memory.Intents, "[agent_id, max_age_ms]", "0"},
               {:pending_intentions, Arbor.Memory.Intents, "[agent_id]", "[]"}
             ])
  end

  test "MentalExecutor names Intents for all eight existing dynamic routes" do
    routes =
      collect("apps/arbor_agent/lib/arbor/agent/mental_executor.ex", fn
        {:with_memory_bridge, _, [operation, args | target]} when is_atom(operation) ->
          if Keyword.has_key?(@surface, operation),
            do: {operation, Enum.map(target, &module/1), Macro.to_string(args)}

        _ ->
          nil
      end)

    expected = [
      record_intent: "[agent_id, intent]",
      recent_intents: "[agent_id, [limit: limit]]",
      complete_intent: "[agent_id, intent_id]",
      fail_intent: "[agent_id, intent_id, reason]",
      lock_intent: "[agent_id, intent_id]",
      pending_intents_for_goal: "[agent_id, goal_id]",
      pending_intentions: "[agent_id, []]",
      pending_intents_for_goal: "[agent_id, gid]"
    ]

    assert routes ==
             Enum.map(expected, fn {operation, args} ->
               {operation, [Arbor.Memory.Intents], args}
             end)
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
    beam_glob = Path.join(Path.dirname(Path.dirname(ebin)), "*/ebin/Elixir.*.beam")
    beam_paths = Path.wildcard(beam_glob)
    assert beam_paths != [], "missing compiled production modules"

    Enum.flat_map(beam_paths, fn path ->
      {:ok, {module, [imports: imports, compile_info: compile_info]}} =
        :beam_lib.chunks(String.to_charlist(path), [:imports, :compile_info])

      source = compile_info |> Keyword.fetch!(:source) |> List.to_string() |> Path.expand()

      if String.match?(Path.relative_to(source, @root), ~r{\A(?:apps|packages)/[^/]+/lib/}),
        do: [{module, imports}],
        else: []
    end)
    |> Map.new()
  end
end
