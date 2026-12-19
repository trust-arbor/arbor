defmodule Arbor.Memory.InternalModuleOwnershipTest do
  @moduledoc """
  Keep Memory implementation modules within Memory's production source.
  Consumers use the existing `Arbor.Memory` operations instead.
  """

  use ExUnit.Case, async: true

  @moduletag :fast
  @root Path.expand("../../../../..", __DIR__)
  @consumer_paths [
    "apps/arbor_actions/lib/arbor/actions/session_goals.ex",
    "apps/arbor_agent/lib/arbor/agent/eval/task_eval.ex",
    "apps/arbor_agent/lib/arbor/agent/mental_executor.ex",
    "apps/arbor_orchestrator/lib/arbor/orchestrator/session/result_processor.ex"
  ]
  @introspection_consumer_path "apps/arbor_agent/lib/arbor/agent/mental_executor.ex"
  @memory_core_consumer_path "apps/arbor_dashboard/lib/arbor_dashboard/live/memory_live.ex"
  @intent_store_consumer_path "apps/arbor_actions/lib/arbor/actions/session_goals.ex"
  @memory_store_consumer_path "apps/arbor_agent/lib/arbor/agent/lifecycle.ex"
  @maintenance_consumer_path "apps/arbor_agent/lib/arbor/agent/maintenance_server.ex"
  @claude_consumer_path "apps/arbor_agent/lib/arbor/agent/claude.ex"
  @goal_store_consumer_path "apps/arbor_ai/lib/arbor/ai/system_prompt_builder.ex"

  test "production consumers do not name Arbor.Memory.Proposal" do
    paths = external_sources()

    # Pin representative files so a broken source inventory cannot pass empty.
    for path <- @consumer_paths, do: assert(path in paths)
    assert "packages/arbor_signals/lib/arbor/signals.ex" in paths

    hits =
      for path <- paths,
          path |> source!() |> proposal_reference?(),
          do: path

    assert hits == [], "external Proposal references: #{inspect(hits)}"
  end

  test "production consumers do not name Arbor.Memory.Introspection" do
    paths = external_sources()
    assert @introspection_consumer_path in paths

    hits =
      for path <- paths,
          path |> source!() |> introspection_reference?(),
          do: path

    assert hits == [], "external Introspection references: #{inspect(hits)}"
  end

  test "production consumers do not name Arbor.Memory.MemoryCore" do
    paths = external_sources()
    assert @memory_core_consumer_path in paths

    hits =
      for path <- paths,
          path |> source!() |> memory_core_reference?(),
          do: path

    assert hits == [], "external MemoryCore references: #{inspect(hits)}"
  end

  test "production consumers do not name Arbor.Memory.IntentStore" do
    paths = external_sources()
    assert @intent_store_consumer_path in paths

    hits =
      for path <- paths,
          path |> source!() |> intent_store_reference?(),
          do: path

    assert hits == [], "external IntentStore references: #{inspect(hits)}"
  end

  test "production consumers do not name Arbor.Memory.MemoryStore" do
    paths = external_sources()
    assert @memory_store_consumer_path in paths

    hits =
      for path <- paths,
          path |> source!() |> memory_store_reference?(),
          do: path

    assert hits == [], "external MemoryStore references: #{inspect(hits)}"
  end

  test "Agent Maintenance uses the Memory facade for self-knowledge deduplication" do
    source = source!(@maintenance_consumer_path)

    refute internal_reference?(source, :SelfKnowledge)
    refute internal_reference?(source, :IdentityConsolidator)
  end

  test "Agent Claude does not name the Memory Thinking owner" do
    source = source!(@claude_consumer_path)

    refute internal_reference?(source, :Thinking)
  end

  test "production consumers do not name Arbor.Memory.GoalStore" do
    paths = external_sources()
    assert @goal_store_consumer_path in paths

    hits =
      for path <- paths,
          path |> source!() |> goal_store_reference?(),
          do: path

    assert hits == [], "external GoalStore references: #{inspect(hits)}"
  end

  test "GoalStore detector catches direct, aliased, grouped, and apply-based access" do
    for source <- [
          "defmodule Direct do\n  Arbor.Memory.GoalStore.get_active_goals(\"a\")\nend",
          "defmodule Aliased do\n  alias Arbor.Memory.GoalStore, as: G\n  G.get_active_goals(\"a\")\nend",
          "defmodule Grouped do\n  alias Arbor.Memory.{GoalStore}\n  GoalStore.get_active_goals(\"a\")\nend",
          "defmodule Applied do\n  apply(Arbor.Memory.GoalStore, :get_active_goals, [\"a\"])\nend",
          "defmodule Literal do\n  apply(:\"Elixir.Arbor.Memory.GoalStore\", :get_active_goals, [\"a\"])\nend"
        ] do
      assert goal_store_reference?(source), source
    end

    refute goal_store_reference?(
             "defmodule Docs do\n  @moduledoc \"Arbor.Memory.GoalStore\"\nend"
           )
  end

  test "detector catches direct, aliased, grouped, and apply-based MemoryStore access" do
    for source <- [
          "defmodule Direct do\n  Arbor.Memory.MemoryStore.persist(\"self_knowledge\", \"a\", %{})\nend",
          "defmodule ChildAlias do\n  alias Arbor.Memory.MemoryStore, as: Store\n  Store.persist(\"self_knowledge\", \"a\", %{})\nend",
          "defmodule ParentAlias do\n  alias Arbor.Memory, as: M\n  M.MemoryStore.persist(\"self_knowledge\", \"a\", %{})\nend",
          "defmodule Grouped do\n  alias Arbor.Memory.{MemoryStore}\n  MemoryStore.persist(\"self_knowledge\", \"a\", %{})\nend",
          "defmodule Applied do\n  apply(Arbor.Memory.MemoryStore, :persist, [\"self_knowledge\", \"a\", %{}])\nend",
          "defmodule Literal do\n  apply(:\"Elixir.Arbor.Memory.MemoryStore\", :persist, [\"self_knowledge\", \"a\", %{}])\nend"
        ] do
      assert memory_store_reference?(source), source
    end

    refute memory_store_reference?(
             "defmodule Docs do\n  @moduledoc \"Arbor.Memory.MemoryStore\"\nend"
           )
  end

  test "detector catches direct, aliased, grouped, and apply-based IntentStore access" do
    for source <- [
          "defmodule Direct do\n  def run, do: Arbor.Memory.IntentStore.prune_stale(\"a\", 10)\nend",
          "defmodule ChildAlias do\n  alias Arbor.Memory.IntentStore, as: I\n  def run, do: I.prune_stale(\"a\", 10)\nend",
          "defmodule ParentAlias do\n  alias Arbor.Memory, as: M\n  def run, do: M.IntentStore.prune_stale(\"a\", 10)\nend",
          "defmodule Grouped do\n  alias Arbor.Memory.{IntentStore}\n  def run, do: IntentStore.prune_stale(\"a\", 10)\nend",
          "defmodule Applied do\n  def run, do: apply(Arbor.Memory.IntentStore, :prune_stale, [\"a\", 10])\nend",
          "defmodule Literal do\n  def run, do: apply(:\"Elixir.Arbor.Memory.IntentStore\", :prune_stale, [\"a\", 10])\nend"
        ] do
      assert intent_store_reference?(source), source
    end

    refute intent_store_reference?(
             "defmodule Docs do\n  @moduledoc \"Arbor.Memory.IntentStore\"\nend"
           )
  end

  test "detector catches direct, aliased, grouped, and apply-based Introspection access" do
    for source <- [
          "defmodule Direct do\n  def run, do: Arbor.Memory.Introspection.read_self(\"a\", :all)\nend",
          "defmodule Aliased do\n  alias Arbor.Memory, as: M\n  def run, do: M.Introspection.read_self(\"a\", :all)\nend",
          "defmodule Grouped do\n  alias Arbor.Memory.{Introspection}\n  def run, do: Introspection.read_self(\"a\", :all)\nend",
          "defmodule Applied do\n  def run, do: apply(Arbor.Memory.Introspection, :read_self, [\"a\", :all])\nend"
        ] do
      assert introspection_reference?(source), source
    end

    refute introspection_reference?(
             "defmodule Docs do\n  @moduledoc \"Arbor.Memory.Introspection\"\nend"
           )

    refute introspection_reference?(
             "defmodule ProposalOnly do\n  Arbor.Memory.Proposal.stats(\"a\")\nend"
           )
  end

  test "detector catches direct, aliased, grouped, and apply-based MemoryCore access" do
    for source <- [
          "defmodule Direct do\n  def run, do: Arbor.Memory.MemoryCore.for_dashboard(%{})\nend",
          "defmodule ChildAlias do\n  alias Arbor.Memory.MemoryCore, as: C\n  def run, do: C.for_dashboard(%{})\nend",
          "defmodule ParentAlias do\n  alias Arbor.Memory, as: M\n  def run, do: M.MemoryCore.for_dashboard(%{})\nend",
          "defmodule ChainedAlias do\n  alias Arbor, as: A\n  alias A.Memory, as: M\n  def run, do: M.MemoryCore.for_dashboard(%{})\nend",
          "defmodule Grouped do\n  alias Arbor.Memory.{MemoryCore}\n  def run, do: MemoryCore.for_dashboard(%{})\nend",
          "defmodule Nested do\n  def run, do: Arbor.Memory.MemoryCore.Submodule.call()\nend",
          "defmodule Applied do\n  def run, do: apply(Arbor.Memory.MemoryCore, :for_dashboard, [%{}])\nend",
          "defmodule Literal do\n  def run, do: apply(:\"Elixir.Arbor.Memory.MemoryCore\", :for_dashboard, [%{}])\nend"
        ] do
      assert memory_core_reference?(source), source
    end

    refute memory_core_reference?(
             "defmodule Docs do\n  @moduledoc \"Arbor.Memory.MemoryCore\"\nend"
           )

    refute memory_core_reference?(
             "defmodule IntrospectionOnly do\n  Arbor.Memory.Introspection.read_self(\"a\", :all)\nend"
           )
  end

  test "detector catches direct, aliased, grouped, and apply-based access" do
    for source <- [
          "defmodule Direct do\n  def run, do: Arbor.Memory.Proposal.create(\"a\", :fact, %{})\nend",
          "defmodule Aliased do\n  alias Arbor.Memory.Proposal, as: P\n  def run, do: P.list_pending(\"a\")\nend",
          "defmodule Grouped do\n  alias Arbor.Memory.{Proposal, GoalStore}\n  def run, do: Proposal.list_pending(\"a\")\nend",
          "defmodule Applied do\n  def run, do: apply(Arbor.Memory.Proposal, :accept, [\"a\", \"p\"])\nend"
        ] do
      assert proposal_reference?(source)
    end

    refute proposal_reference?("defmodule Docs do\n  @moduledoc \"Arbor.Memory.Proposal\"\nend")
  end

  test "detector catches parent aliases, nested modules, and literal module atoms" do
    for source <- [
          "defmodule Parent do\n  alias Arbor.Memory\n  def run, do: Memory.Proposal.list_pending(\"a\")\nend",
          "defmodule GroupedParent do\n  alias Arbor.{Memory}\n  def run, do: Memory.Proposal.list_pending(\"a\")\nend",
          "defmodule RenamedParent do\n  alias Arbor.Memory, as: M\n  def run, do: M.Proposal.list_pending(\"a\")\nend",
          "defmodule RenamedArbor do\n  alias Arbor, as: A\n  def run, do: A.Memory.Proposal.list_pending(\"a\")\nend",
          "defmodule ExplicitElixir do\n  def run, do: Elixir.Arbor.Memory.Proposal.list_pending(\"a\")\nend",
          "defmodule PrefixedParent do\n  alias Elixir.Arbor.Memory, as: M\n  def run, do: M.Proposal.list_pending(\"a\")\nend",
          "defmodule PrefixedGrouped do\n  alias Elixir.Arbor.Memory.{Proposal}\nend",
          "defmodule ChainedParent do\n  alias Arbor, as: A\n  alias A.Memory, as: M\n  def run, do: M.Proposal.list_pending(\"a\")\nend",
          "defmodule Nested do\n  def run, do: Arbor.Memory.Proposal.Submodule.call()\nend",
          "defmodule GroupedNested do\n  alias Arbor.Memory.{Proposal.Submodule}\nend",
          "defmodule Literal do\n  def run, do: apply(:\"Elixir.Arbor.Memory.Proposal\", :accept, [])\nend"
        ] do
      assert proposal_reference?(source), source
    end

    refute proposal_reference?("defmodule ParentOnly do\n  alias Arbor.Memory\nend")

    refute proposal_reference?(
             "defmodule Unrelated do\n  Memory.Proposal.list_pending(\"a\")\nend"
           )
  end

  test "detector keeps aliases inside their lexical module and function scopes" do
    refute proposal_reference?(
             "defmodule First do\n  alias Arbor.Memory, as: M\nend\ndefmodule Second do\n  M.Proposal.list_pending(\"a\")\nend"
           )

    refute proposal_reference?(
             "defmodule Outer do\n  defmodule Inner do\n    alias Arbor.Memory, as: M\n  end\n  M.Proposal.list_pending(\"a\")\nend"
           )

    refute proposal_reference?(
             "defmodule Shadowed do\n  alias Arbor.Memory, as: M\n  alias Other.Memory, as: M\n  M.Proposal.list_pending(\"a\")\nend"
           )

    refute proposal_reference?(
             "defmodule FunctionScoped do\n  def one do\n    alias Arbor.Memory, as: M\n  end\n  def two, do: M.Proposal.list_pending(\"a\")\nend"
           )

    refute proposal_reference?(
             "defmodule NoShortAlias do\n  alias Arbor.Memory, as: false\n  Memory.Proposal.list_pending(\"a\")\nend"
           )
  end

  defp external_sources do
    for source_root <- ["apps", "packages"],
        extension <- ["ex", "exs"],
        absolute <-
          Path.wildcard(
            Path.join(@root, "#{source_root}/*/lib/**/*.#{extension}"),
            match_dot: true
          ),
        relative = Path.relative_to(absolute, @root),
        not String.starts_with?(relative, "apps/arbor_memory/lib/"),
        not String.starts_with?(relative, "packages/arbor_memory/lib/") do
      case File.lstat(absolute) do
        {:ok, %File.Stat{type: :regular}} ->
          relative

        {:ok, %File.Stat{type: type}} ->
          raise "non-regular production source: #{relative} (#{type})"

        {:error, reason} ->
          raise "unreadable production source: #{relative} (#{inspect(reason)})"
      end
    end
    |> Enum.sort()
  end

  defp source!(relative), do: File.read!(Path.join(@root, relative))

  defp proposal_reference?(source), do: internal_reference?(source, :Proposal)
  defp introspection_reference?(source), do: internal_reference?(source, :Introspection)
  defp memory_core_reference?(source), do: internal_reference?(source, :MemoryCore)
  defp intent_store_reference?(source), do: internal_reference?(source, :IntentStore)
  defp memory_store_reference?(source), do: internal_reference?(source, :MemoryStore)
  defp goal_store_reference?(source), do: internal_reference?(source, :GoalStore)

  defp internal_reference?(source, child)
       when child in [
              :Proposal,
              :Introspection,
              :MemoryCore,
              :IntentStore,
              :MemoryStore,
              :SelfKnowledge,
              :IdentityConsolidator,
              :Thinking,
              :GoalStore
            ] do
    ast = Code.string_to_quoted!(source)
    initial = %{aliases: %{}, scopes: [], found?: false}

    {_ast, final} =
      Macro.traverse(
        ast,
        initial,
        fn node, state ->
          state = enter_scope(node, state)
          state = record_alias(node, state)

          found? =
            case node do
              {:__aliases__, _, segments} ->
                internal_segments?(resolve_alias(segments, state.aliases), child)

              {{:., _, [{:__aliases__, _, _base}, :{}]}, _, _members} = group ->
                Enum.any?(group_targets(group, state.aliases), &internal_segments?(&1, child))

              module when is_atom(module) ->
                internal_module_atom?(module, child)

              _ ->
                false
            end

          {node, %{state | found?: state.found? or found?}}
        end,
        &leave_scope/2
      )

    final.found?
  end

  # Alias directives have lexical scope. Restore the parent map when a nested
  # module, function or quote ends so one consumer cannot taint its sibling.
  @alias_scopes [:defmodule, :def, :defp, :defmacro, :defmacrop, :fn, :quote]

  defp enter_scope({kind, _, _}, state) when kind in @alias_scopes,
    do: %{state | scopes: [state.aliases | state.scopes]}

  defp enter_scope(_, state), do: state

  defp leave_scope({kind, _, _} = node, %{scopes: [parent | rest]} = state)
       when kind in @alias_scopes,
       do: {node, %{state | aliases: parent, scopes: rest}}

  defp leave_scope(node, state), do: {node, state}

  defp record_alias({:alias, _, [{:__aliases__, _, segments} | opts]}, state) do
    name = alias_name(opts, List.last(segments))
    target = resolve_alias(segments, state.aliases)
    if name, do: %{state | aliases: Map.put(state.aliases, name, target)}, else: state
  end

  defp record_alias({:alias, _, [group | _opts]}, state) do
    aliases =
      Enum.reduce(group_targets(group, state.aliases), state.aliases, fn target, aliases ->
        Map.put(aliases, List.last(target), target)
      end)

    %{state | aliases: aliases}
  end

  defp record_alias(_, state), do: state

  defp alias_name([opts], default) when is_list(opts) do
    case Keyword.get(opts, :as) do
      false -> nil
      {:__aliases__, _, [name]} -> name
      _ -> default
    end
  end

  defp alias_name(_, default), do: default

  defp group_targets({{:., _, [{:__aliases__, _, base}, :{}]}, _, members}, aliases) do
    prefix = resolve_alias(base, aliases)

    for {:__aliases__, _, suffix} <- members, do: prefix ++ suffix
  end

  defp group_targets(_, _), do: []

  defp resolve_alias([:"Elixir" | rest], _aliases), do: rest

  defp resolve_alias([name | rest] = segments, aliases) do
    case Map.fetch(aliases, name) do
      {:ok, prefix} -> prefix ++ rest
      :error -> segments
    end
  end

  defp resolve_alias([], _aliases), do: []

  defp internal_segments?([:Arbor, :Memory, child | _], child), do: true
  defp internal_segments?(_, _), do: false

  defp internal_module_atom?(module, child) do
    name = Atom.to_string(module)
    prefix = "Elixir.Arbor.Memory.#{child}"

    name == prefix or String.starts_with?(name, prefix <> ".")
  end
end
