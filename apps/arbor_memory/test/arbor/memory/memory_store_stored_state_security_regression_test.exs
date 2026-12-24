defmodule Arbor.Memory.MemoryStoreStoredStateSecurityRegressionTest do
  @moduledoc """
  Reads must not report a stored record as absent, because callers then create a
  new one over it.

  Three causes made the memory of older agents look empty: the store holds more
  records than a snapshot may contain, a migration rewrote the record IDs, and
  failed reads were reported as "not found".
  """
  use ExUnit.Case, async: false

  alias Arbor.Contracts.Persistence.Record
  alias Arbor.Contracts.Security.Taint
  alias Arbor.Memory.MemoryStore
  alias Arbor.Memory.Test.StoredMemoryBackend, as: Backend
  alias Arbor.Persistence.BufferedStore

  import Backend, only: [migrated: 2]

  @moduletag :fast
  @store_name :arbor_memory_durable
  @unreadable {:error, {:memory_store, :compatibility, :durable_unavailable}}

  describe "a record whose ID has the storage form" do
    test "security regression: is read, changed and deleted like any other" do
      key = "goals:agent_1:g1"
      start_store!([migrated(key, %{"v" => 1})])

      assert {:ok, %{"v" => 1}} = MemoryStore.load("goals", "agent_1:g1")
      assert {:ok, %{"v" => 1}} = MemoryStore.load_current("goals", "agent_1:g1")

      for read <- [
            fn -> MemoryStore.load_by_prefix_tainted_authoritative("goals", "agent_1:") end,
            fn -> MemoryStore.load_all_tainted_authoritative("goals") end
          ] do
        assert {:ok, [{"agent_1:g1", %{value: %{"v" => 1}}, :legacy_unlabeled}]} = read.()
      end

      assert {:ok, _value, _status, %Record{} = observed, :namespaced} =
               MemoryStore.load_tainted_authoritative_with_status("goals", "agent_1:g1")

      assert {:ok, %Record{} = stored} =
               MemoryStore.compare_and_swap_tainted("goals", "agent_1:g1", observed, %{"v" => 2},
                 taint: %Taint{level: :untrusted}
               )

      assert stored.id == "arbor_memory_durable:" <> key
      assert {:ok, %{"v" => 2}} = MemoryStore.load_current("goals", "agent_1:g1")

      assert :ok = MemoryStore.delete_tainted_authoritative("goals", "agent_1:g1")
      assert Backend.record(key) == nil
    end

    test "security regression: accepts writes" do
      start_store!([
        migrated("self_knowledge:agent_1", %{"v" => 1}),
        migrated("self_knowledge:agent_2", %{"v" => 1})
      ])

      assert :ok = MemoryStore.persist("self_knowledge", "agent_1", %{"v" => 2})
      assert %Record{data: %{"v" => 2}} = Backend.record("self_knowledge:agent_1")

      assert {:ok, :acknowledged} =
               MemoryStore.persist_confirmed("self_knowledge", "agent_2", %{"v" => 2}, %{})

      assert %Record{data: %{"v" => 2}} = Backend.record("self_knowledge:agent_2")

      assert :ok = MemoryStore.delete("self_knowledge", "agent_2")
      assert Backend.record("self_knowledge:agent_2") == nil
    end

    test "must name the key under which it is stored" do
      for id <- [
            "arbor_memory_durable:goals:agent_2:g1",
            "arbor_memory_durable:agent_1:g1",
            "arbor_memory_durable:",
            "another_store:goals:agent_1:g1"
          ] do
        record = Record.new("goals:agent_1:g1", %{"v" => 1}, id: id)
        start_store!([record])
        invalid = {:error, {:memory_store, :critical, :invalid_record}}

        assert invalid == MemoryStore.load_current("goals", "agent_1:g1")
        assert invalid == MemoryStore.load_all_tainted_authoritative("goals")

        assert {:error, {:memory_store, :compatibility, :protected_authority}} =
                 MemoryStore.persist("goals", "agent_1:g1", %{"v" => 2})

        assert Backend.record("goals:agent_1:g1") == record
        stop_store!()
      end
    end

    test "does not say who owns a bare record, which stays untouched" do
      bare = migrated("agent_1:g1", %{"v" => "bare"})
      start_store!([bare, migrated("goals:agent_1:g2", %{"v" => 2})])

      assert {:error, :not_found} = MemoryStore.load("goals", "agent_1:g1")
      assert {:error, :not_found} = MemoryStore.load_current("goals", "agent_1:g1")

      assert {:ok, [{"agent_1:g2", _value, _status}]} =
               MemoryStore.load_by_prefix_tainted_authoritative("goals", "agent_1:")

      assert :ok = MemoryStore.delete_tainted_authoritative("goals", "agent_1:g1")
      assert :ok = MemoryStore.delete_by_prefix("goals", "agent_1:")
      assert Backend.record("agent_1:g1") == bare
      assert Backend.record("goals:agent_1:g2") == nil
    end
  end

  test "security regression: a namespace stays readable in a store beyond the snapshot limit" do
    others = for i <- 1..10_001, do: Record.new("other:#{i}", %{}, id: "memory:other:#{i}")
    start_store!([migrated("goals:agent_1:g1", %{"v" => 1}) | others])

    assert {:ok, %{"v" => 1}} = MemoryStore.load("goals", "agent_1:g1")

    assert {:ok, [{"agent_1:g1", _value, _status}]} =
             MemoryStore.load_by_prefix_tainted_authoritative("goals", "agent_1:")

    assert {:ok, [{"agent_1:g1", _value, _status}]} =
             MemoryStore.load_all_tainted_authoritative("goals")

    assert {:error, {:memory_store, :critical, :inventory_limit_exceeded}} =
             MemoryStore.load_all_tainted_authoritative("other")
  end

  describe "an unreadable store" do
    test "security regression: is an error for every read" do
      start_unreadable_store!([migrated("goals:agent_1:g1", %{"v" => 1})])

      for read <- [
            fn -> MemoryStore.load("goals", "agent_1:g1") end,
            fn -> MemoryStore.load_tainted("goals", "agent_1:g1") end,
            fn -> MemoryStore.load_tainted_with_status("goals", "agent_1:g1") end,
            fn -> MemoryStore.load_all("goals") end,
            fn -> MemoryStore.load_by_prefix("goals", "agent_1:") end,
            fn -> MemoryStore.load_all_tainted("goals") end,
            fn -> MemoryStore.load_by_prefix_tainted("goals", "agent_1:") end,
            fn -> MemoryStore.delete_by_prefix("goals", "agent_1:") end
          ] do
        assert read.() == @unreadable
      end

      assert {:error, {:memory_store, :critical, :durable_unavailable}} =
               MemoryStore.load_current("goals", "agent_1:g1")

      Backend.set_down(false)
      assert {:ok, %{"v" => 1}} = MemoryStore.load("goals", "agent_1:g1")
      assert {:ok, [{"agent_1:g1", %{"v" => 1}}]} = MemoryStore.load_all("goals")
    end

    test "security regression: load_current does not trust a complete cache" do
      start_store!([])
      Backend.put("goals:agent_1:g1", migrated("goals:agent_1:g1", %{"v" => "other node"}), [])

      assert {:error, :not_found} = MemoryStore.load("goals", "agent_1:g1")
      assert {:ok, %{"v" => "other node"}} = MemoryStore.load_current("goals", "agent_1:g1")
    end

    test "security regression: a store that is down is empty only in ETS-only mode" do
      refute Process.whereis(@store_name)
      assert {:error, :not_found} = MemoryStore.load("goals", "agent_1:g1")
      assert {:error, :not_found} = MemoryStore.load_current("goals", "agent_1:g1")
      assert {:ok, []} = MemoryStore.load_all("goals")
      assert :ok = MemoryStore.delete_by_prefix("goals", "agent_1:")

      expect_durable_store!()
      assert @unreadable == MemoryStore.load("goals", "agent_1:g1")
      assert @unreadable == MemoryStore.load_current("goals", "agent_1:g1")
      assert @unreadable == MemoryStore.load_all("goals")
      assert @unreadable == MemoryStore.delete_by_prefix("goals", "agent_1:")
    end
  end

  test "security regression: a bare record is read only for the namespace in its ID" do
    start_store!([
      Record.new("agent_1", %{"v" => "bare"}, id: "preferences:agent_1"),
      Record.new("agent_2", %{"v" => "bare"}, id: "memory:preferences:agent_2")
    ])

    for agent_id <- ["agent_1", "agent_2"] do
      assert {:ok, %{"v" => "bare"}} = MemoryStore.load("preferences", agent_id)
      assert {:error, :not_found} = MemoryStore.load("self_knowledge", agent_id)
      assert {:error, :not_found} = MemoryStore.load_tainted("self_knowledge", agent_id)
    end

    assert {:ok, [{"agent_1", _data1}, {"agent_2", _data2}]} = MemoryStore.load_all("preferences")
    assert {:ok, []} = MemoryStore.load_all("self_knowledge")
  end

  defp start_store!(records) do
    start_supervised!({Backend, records})
    start_supervised!({BufferedStore, name: @store_name, backend: Backend, write_mode: :sync})
  end

  defp start_unreadable_store!(records) do
    start_supervised!({Backend, records})
    Backend.set_down(true)
    start_supervised!({BufferedStore, name: @store_name, backend: Backend, write_mode: :sync})
  end

  defp stop_store! do
    :ok = stop_supervised(BufferedStore)
    :ok = stop_supervised(Backend)
  end

  defp expect_durable_store! do
    previous = Application.fetch_env!(:arbor_memory, :start_children)
    Application.put_env(:arbor_memory, :start_children, true)
    on_exit(fn -> Application.put_env(:arbor_memory, :start_children, previous) end)
  end
end
