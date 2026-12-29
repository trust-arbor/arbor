defmodule Arbor.RepoGuards.MemoryRootDelegateClosureTest do
  use ExUnit.Case, async: true
  @moduletag :fast
  @root Path.expand("../../../../..", __DIR__)
  @retired [
    {:abandon_goal, 2},
    {:abandon_goal, 3},
    {:achieve_goal, 2},
    {:analyze_action_patterns, 1},
    {:analyze_action_patterns, 2},
    {:analyze_and_queue_learnings, 2},
    {:analyze_and_queue_learnings, 3},
    {:analyze_memory_patterns, 1},
    {:build_context, 1},
    {:build_context, 2},
    {:configure_preconscious, 2},
    {:delete_all_relationships, 1},
    {:delete_relationship, 2},
    {:delete_working_memory, 1},
    {:estimate_tokens, 1},
    {:execute_and_wait, 2},
    {:execute_and_wait, 3},
    {:export_all_goals, 1},
    {:export_all_goals_exact, 1},
    {:export_pending_intents, 1},
    {:fail_goal, 2},
    {:fail_goal, 3},
    {:get_percept_for_intent, 2},
    {:get_private_active_goals, 1},
    {:import_intents, 2},
    {:let_me_recall, 2},
    {:let_me_recall, 3},
    {:relationships_absent?, 1},
    {:resolve_budget, 2},
    {:resolve_budget_for_model, 2},
    {:run_preconscious_check, 1},
    {:run_preconscious_check, 2}
  ]
  @kept [
    {:agent_event_content_absent?, 1},
    {:agent_event_content_absent?, 2},
    {:apply_private_relationship_source, 3},
    {:authorize_add_knowledge, 3},
    {:authorize_add_knowledge_with_outcome, 3},
    {:authorize_add_knowledge_with_outcome, 4},
    {:authorize_cleanup, 2},
    {:authorize_hybrid_search, 3},
    {:authorize_hybrid_search, 4},
    {:authorize_index, 3},
    {:authorize_index, 4},
    {:authorize_index, 5},
    {:authorize_init, 2},
    {:authorize_init, 3},
    {:authorize_read, 2},
    {:authorize_read, 3},
    {:authorize_recall, 3},
    {:authorize_recall, 4},
    {:authorize_search, 3},
    {:authorize_search, 4},
    {:authorize_write, 3},
    {:cleanup_for_agent, 1},
    {:delete_agent_event_content, 1},
    {:delete_agent_event_content, 2},
    {:get_private_relationship, 1},
    {:index_private_conversation, 4},
    {:index_private_conversation_source, 3},
    {:init_for_agent, 1},
    {:init_for_agent, 2},
    {:initialized?, 1},
    {:prepare_private_conversation_index, 2},
    {:prepare_private_conversation_source, 2},
    {:recall_private_conversations, 2},
    {:recall_private_conversations, 3},
    {:when_security_unavailable, 0}
  ]

  test "Root exposes its retained lifecycle, admission and private-memory operations only" do
    Code.ensure_loaded!(Arbor.Memory)

    functions =
      Arbor.Memory.__info__(:functions) --
        [restore_runtime_fixture: 0, restore_runtime_fixture: 1]

    assert functions == Enum.sort(@kept)
  end

  test "no compiled production module imports the retired forwarding operations" do
    production = production_imports()
    assert map_size(production) > 0
    assert Map.has_key?(production, Arbor.Memory)
    assert Map.has_key?(production, Arbor.Agent.Seed)

    bypasses =
      for {caller, imports} <- production,
          {Arbor.Memory, function, arity} <- imports,
          {function, arity} in @retired,
          do: {caller, function, arity}

    assert bypasses == []
  end

  test "Root retains its GoalStore reload and observed private relationship owner calls" do
    imports = Map.fetch!(production_imports(), Arbor.Memory)
    assert {Arbor.Memory.GoalStore, :reload_for_agent, 1} in imports
    assert {Arbor.Memory.PrivateRelationships, :get, 1} in imports
    assert {Arbor.Memory.PrivateRelationships, :apply_source, 3} in imports
  end

  defp production_imports do
    ebin = Application.app_dir(:arbor_memory, "ebin")
    paths = Path.wildcard(Path.join(Path.dirname(Path.dirname(ebin)), "*/ebin/Elixir.*.beam"))
    assert paths != []

    Enum.flat_map(paths, fn path ->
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
