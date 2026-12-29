defmodule Arbor.Actions.MemoryTest do
  use ExUnit.Case, async: false

  alias Arbor.Actions.Memory
  alias Arbor.Contracts.Security.Capability

  @moduletag :fast

  setup_all do
    {:ok, _} = Application.ensure_all_started(:arbor_memory)
    {:ok, _} = Application.ensure_all_started(:arbor_capabilities)

    # Ensure ETS tables exist (test env uses start_children: false)
    for table <- [
          :arbor_memory_graphs,
          :arbor_working_memory,
          :arbor_memory_proposals,
          :arbor_chat_history,
          :arbor_preferences
        ] do
      if :ets.whereis(table) == :undefined do
        :ets.new(table, [:named_table, :public, :set])
      end
    end

    # Start memory system children if not already running
    children = [
      {Registry, keys: :unique, name: Arbor.Memory.Registry},
      {Arbor.Memory.IndexSupervisor, []},
      {Arbor.Persistence.EventLog.ETS, name: :memory_events},
      {Arbor.Memory.GoalStore, []},
      {Arbor.Memory.IntentStore, []},
      {Arbor.Memory.Thinking, []},
      {Arbor.Memory.CodeStore, []}
    ]

    for child <- children do
      Supervisor.start_child(Arbor.Memory.Supervisor, child)
    end

    # Ensure CapabilityStore is running for authorization
    if Process.whereis(Arbor.Security.Supervisor) do
      Supervisor.start_child(Arbor.Security.Supervisor, Arbor.Security.CapabilityStore)
    end

    # Disable capability signing requirement for tests
    Application.put_env(:arbor_capabilities, :capability_signing_required, false)

    :ok
  end

  setup do
    agent_id = "test_agent_#{System.unique_integer([:positive])}"
    {:ok, _pid} = Arbor.Memory.init_for_agent(agent_id)

    # Grant memory read/write capabilities for the test agent
    grant_memory_capabilities(agent_id)

    on_exit(fn ->
      Arbor.Memory.cleanup_for_agent(agent_id)
    end)

    {:ok, agent_id: agent_id, context: %{agent_id: agent_id}}
  end

  defp grant_memory_capabilities(agent_id) do
    for uri <- [
          "arbor://memory/read/#{agent_id}",
          "arbor://memory/write/#{agent_id}",
          "arbor://memory/read",
          "arbor://memory/write"
        ] do
      cap = %Capability{
        id: "cap_" <> Base.encode16(:crypto.strong_rand_bytes(16), case: :lower),
        resource_uri: uri,
        principal_id: agent_id,
        granted_at: DateTime.utc_now(),
        expires_at: nil,
        constraints: %{},
        delegation_depth: 0,
        metadata: %{test: true}
      }

      if Process.whereis(Arbor.Security.CapabilityStore) do
        {:ok, :stored} = Arbor.Security.TestCapabilityMutation.put_capability(cap)
      end
    end
  end

  # ============================================================================
  # Remember
  # ============================================================================

  describe "Remember" do
    test "stores a memory node", %{context: ctx} do
      assert {:ok, result} =
               Memory.Remember.run(
                 %{content: "Elixir uses pattern matching", type: "fact"},
                 ctx
               )

      assert result.node_id
      assert result.type == :fact
      assert result.stored == true
    end

    test "a remembered fact is recallable afterwards", %{agent_id: agent_id, context: ctx} do
      # The knowledge graph and the semantic index are separate stores, and
      # memory_recall reads the INDEX. Storing without indexing let an agent be
      # told a fact, confirm it stored, then fail to recall it moments later and
      # report its own memory as broken (2026-08-25). Remembering has to make
      # the fact retrievable with the tool the agent actually has.
      assert {:ok, result} =
               Memory.Remember.run(
                 %{content: "The onboarding passphrase is HELIOTROPE-7", type: "fact"},
                 ctx
               )

      assert result.stored == true
      assert result.indexed == true

      assert {:ok, recalled} =
               Arbor.Memory.IndexOps.recall(agent_id, "onboarding passphrase", limit: 5)

      assert Enum.any?(recalled, fn entry ->
               String.contains?(to_string(entry[:content] || entry[:text] || ""), "HELIOTROPE-7")
             end),
             "a remembered fact was not recallable: #{inspect(recalled)}"
    end

    test "stores with importance", %{context: ctx} do
      assert {:ok, result} =
               Memory.Remember.run(
                 %{content: "Critical fact", type: "fact", importance: 0.9},
                 ctx
               )

      assert result.stored == true
    end

    test "links entities when they exist", %{agent_id: agent_id, context: ctx} do
      # Create a node named "Elixir"
      {:ok, _id} =
        Arbor.Memory.KnowledgeOps.add_knowledge(agent_id, %{
          type: :fact,
          content: "Elixir is a programming language",
          metadata: %{name: "Elixir"}
        })

      assert {:ok, result} =
               Memory.Remember.run(
                 %{
                   content: "Elixir uses pattern matching",
                   type: "fact",
                   entities: ["Elixir"]
                 },
                 ctx
               )

      assert result.stored == true
    end

    test "rejects a model-supplied agent_id without an authenticated context", %{
      agent_id: agent_id
    } do
      assert {:error, :missing_agent_id} =
               Memory.Remember.run(
                 %{content: "test", type: "fact", agent_id: agent_id},
                 %{}
               )

      assert {:error, :missing_agent_id} =
               Memory.Remember.run(
                 %{content: "test", type: "fact", agent_id: agent_id},
                 %{agent_id: ""}
               )
    end

    test "validates action metadata" do
      assert Memory.Remember.name() == "memory_remember"
      assert Memory.Remember.description() =~ "knowledge graph"
      assert Memory.Remember.category() == "memory"
      assert "memory" in Memory.Remember.tags()
    end

    test "generates tool schema" do
      tool = Memory.Remember.to_tool()
      assert is_map(tool)
      assert tool[:name] == "memory_remember"
      assert is_map(tool[:parameters_schema])
    end

    test "has taint roles" do
      roles = Memory.Remember.taint_roles()
      assert roles[:content] == :data
      assert roles[:type] == :control
    end

    test "already_existed is false for a fresh insert and true for an exact duplicate, retaining stored and the stable node_id; duplicate retries do not emit a false knowledge_added signal",
         %{agent_id: agent_id, context: ctx} do
      test_pid = self()

      {:ok, sub_id} =
        Arbor.Signals.subscribe("memory.knowledge_added", fn signal ->
          if signal.data[:agent_id] == agent_id do
            send(test_pid, {:knowledge_added, signal.data})
          end

          :ok
        end)

      on_exit(fn -> Arbor.Signals.unsubscribe(sub_id) end)

      assert {:ok, first} =
               Memory.Remember.run(%{content: "dedup visibility fact", type: "fact"}, ctx)

      assert first.already_existed == false
      assert first.outcome == :created
      assert first.stored == true
      node_id = first.node_id
      assert is_binary(node_id)

      assert_receive {:knowledge_added, %{node_id: ^node_id}}, 1_000

      assert {:ok, second} =
               Memory.Remember.run(%{content: "dedup visibility fact", type: "fact"}, ctx)

      assert second.already_existed == true
      assert second.outcome == :deduplicated
      assert second.stored == true
      assert second.node_id == node_id

      refute_receive {:knowledge_added, _}, 300
    end
  end

  # ============================================================================
  # Recall
  # ============================================================================

  describe "Recall" do
    test "searches memory", %{agent_id: agent_id, context: ctx} do
      # Index some content first
      Arbor.Memory.IndexOps.index(agent_id, "Elixir pattern matching is powerful", %{type: :fact})

      assert {:ok, result} =
               Memory.Recall.run(
                 %{query: "pattern matching"},
                 ctx
               )

      assert is_list(result.results)
      assert result.query == "pattern matching"
    end

    test "returns empty results for no matches", %{context: ctx} do
      assert {:ok, result} =
               Memory.Recall.run(
                 %{query: "nonexistent topic xyzzy"},
                 ctx
               )

      assert result.count == 0
    end

    test "respects limit parameter", %{context: ctx} do
      assert {:ok, result} =
               Memory.Recall.run(
                 %{query: "test", limit: 5},
                 ctx
               )

      assert result.count <= 5
    end

    test "returns error without agent_id" do
      assert {:error, :missing_agent_id} =
               Memory.Recall.run(%{query: "test"}, %{})
    end

    test "validates action metadata" do
      assert Memory.Recall.name() == "memory_recall"
      assert "recall" in Memory.Recall.tags()
    end

    test "generates tool schema" do
      tool = Memory.Recall.to_tool()
      assert is_map(tool)
      assert tool[:name] == "memory_recall"
    end

    test "has taint roles" do
      roles = Memory.Recall.taint_roles()
      assert roles[:query] == :data
    end

    test "exposes node id alongside the already-computed similarity, without removing existing keys",
         %{agent_id: agent_id, context: ctx} do
      content = "id visibility recall content"
      assert {:ok, entry_id} = Arbor.Memory.IndexOps.index(agent_id, content, %{type: :fact})

      # Querying with the exact indexed content makes the deterministic
      # hermetic hash-fallback embedding score this as an exact match
      # (similarity 1.0), avoiding any dependency on a live embedding
      # service or cosine thresholds.
      assert {:ok, result} = Memory.Recall.run(%{query: content}, ctx)

      assert [%{id: ^entry_id} = item] = result.results
      assert item.content == content
      assert is_float(item.similarity)
      assert Map.has_key?(item, :type)
      assert Map.has_key?(item, :metadata)
    end
  end

  # ============================================================================
  # Connect
  # ============================================================================

  describe "Connect" do
    test "links two knowledge nodes", %{agent_id: agent_id, context: ctx} do
      {:ok, node_a} =
        Arbor.Memory.KnowledgeOps.add_knowledge(agent_id, %{type: :fact, content: "Node A"})

      {:ok, node_b} =
        Arbor.Memory.KnowledgeOps.add_knowledge(agent_id, %{type: :fact, content: "Node B"})

      assert {:ok, result} =
               Memory.Connect.run(
                 %{from_id: node_a, to_id: node_b, relationship: "related_to"},
                 ctx
               )

      assert result.linked == true
      assert result.relationship == :related_to
    end

    test "returns error without agent_id" do
      assert {:error, :missing_agent_id} =
               Memory.Connect.run(
                 %{from_id: "a", to_id: "b", relationship: "related_to"},
                 %{}
               )
    end

    test "validates action metadata" do
      assert Memory.Connect.name() == "memory_connect"
      assert "connect" in Memory.Connect.tags()
    end

    test "generates tool schema" do
      tool = Memory.Connect.to_tool()
      assert is_map(tool)
      assert tool[:name] == "memory_connect"
    end

    test "has taint roles" do
      roles = Memory.Connect.taint_roles()
      assert roles[:relationship] == :control
      assert roles[:from_id] == :data
    end
  end

  # ============================================================================
  # Reflect
  # ============================================================================

  describe "Reflect" do
    test "returns graph stats", %{agent_id: agent_id, context: ctx} do
      # Add some knowledge first
      Arbor.Memory.KnowledgeOps.add_knowledge(agent_id, %{type: :fact, content: "Test fact"})

      assert {:ok, result} =
               Memory.Reflect.run(%{include_stats: true}, ctx)

      assert Map.has_key?(result, :stats)
    end

    test "works without stats", %{context: ctx} do
      assert {:ok, result} =
               Memory.Reflect.run(%{include_stats: false}, ctx)

      refute Map.has_key?(result, :stats)
    end

    test "returns error without agent_id" do
      assert {:error, :missing_agent_id} =
               Memory.Reflect.run(%{}, %{})
    end

    test "validates action metadata" do
      assert Memory.Reflect.name() == "memory_reflect"
      assert "reflect" in Memory.Reflect.tags()
    end

    test "generates tool schema" do
      tool = Memory.Reflect.to_tool()
      assert is_map(tool)
      assert tool[:name] == "memory_reflect"
    end

    test "has taint roles" do
      roles = Memory.Reflect.taint_roles()
      assert roles[:prompt] == :data
    end
  end

  # ============================================================================
  # Recall Cascade
  # ============================================================================

  describe "Recall with cascade" do
    test "returns cascade_applied: false by default", %{context: ctx} do
      # Store a node first
      {:ok, _} =
        Memory.Remember.run(
          %{content: "Cascade test content", type: "fact", importance: 0.8},
          ctx
        )

      {:ok, result} = Memory.Recall.run(%{query: "cascade test"}, ctx)
      assert result.cascade_applied == false
    end

    test "returns cascade_applied field when cascade: true", %{context: ctx} do
      # Store a node first
      {:ok, remember_result} =
        Memory.Remember.run(
          %{content: "Cascade activation test", type: "fact", importance: 0.8},
          ctx
        )

      assert remember_result.node_id

      {:ok, result} = Memory.Recall.run(%{query: "cascade activation", cascade: true}, ctx)
      # cascade_applied will be true or false depending on whether node_id was in results
      assert is_boolean(result.cascade_applied)
    end

    test "includes cascade taint role" do
      roles = Memory.Recall.taint_roles()
      assert roles[:cascade] == :data
    end

    test "tool schema includes cascade in description" do
      tool = Memory.Recall.to_tool()
      assert tool[:description] || tool["description"] =~ "cascade"
    end
  end

  describe "extract_agent_id/2 (security regression)" do
    test "self comes from the context principal, never from params" do
      assert {:ok, "agent_ctx"} =
               Memory.extract_agent_id(%{agent_id: "agent_ctx"}, %{agent_id: "agent_param"})

      # No principal in context → fail closed, even if the model supplied one.
      assert {:error, :missing_agent_id} =
               Memory.extract_agent_id(%{}, %{agent_id: "agent_param"})
    end
  end
end
