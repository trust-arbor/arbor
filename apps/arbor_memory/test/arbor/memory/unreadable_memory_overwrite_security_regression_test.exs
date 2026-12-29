defmodule Arbor.Memory.UnreadableMemoryOverwriteSecurityRegressionTest do
  @moduledoc """
  Self-knowledge, preferences and working memory are read, changed and written
  back. A failed read must refuse the change: starting from an empty value would
  replace what the agent has stored.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Arbor.Memory.{
    CodeStore,
    IdentityConsolidator,
    IdentityOps,
    Preferences,
    PreferencesStore,
    SelfKnowledge,
    WorkingMemory,
    WorkingMemoryOps
  }

  alias Arbor.Memory.ReflectionProcessor.Integrations
  alias Arbor.Memory.Test.StoredMemoryBackend, as: Backend
  alias Arbor.Persistence.BufferedStore

  import Backend, only: [migrated: 2]

  @moduletag :fast
  @unavailable {:error, :store_unavailable}
  @invalid {:error, :invalid_record}

  setup do
    agent_id = "agent_overwrite_#{System.unique_integer([:positive])}"

    on_exit(fn ->
      for table <- [:arbor_self_knowledge, :arbor_preferences],
          :ets.whereis(table) != :undefined,
          do: :ets.delete(table, agent_id)
    end)

    %{agent_id: agent_id}
  end

  describe "self-knowledge" do
    test "security regression: is not replaced while it cannot be read", %{agent_id: agent_id} do
      record = stored_self_knowledge(agent_id)
      start_store!([record], down?: true)

      for {change, refused} <- self_knowledge_changes(agent_id) do
        assert {change, refused.()} == {change, @unavailable}
      end

      assert capture_log(fn -> assert IdentityOps.get_self_knowledge(agent_id) == nil end) =~
               "cannot read the self-knowledge of #{agent_id}: store_unavailable"

      Backend.set_down(false)
      assert Backend.record(record.key) == record
      assert [%{name: "stored"}] = IdentityOps.get_self_knowledge(agent_id).capabilities

      assert {:ok, updated} = IdentityOps.add_insight(agent_id, "new", :capability)
      assert ["new", "stored"] == names(updated.capabilities)
      assert ["new", "stored"] == eventually_stored(record.key, 2)
    end

    test "security regression: is not replaced when it cannot be decoded", %{agent_id: agent_id} do
      record = migrated("self_knowledge:" <> agent_id, %{"capabilities" => "damaged"})
      start_store!([record])

      for {change, refused} <- self_knowledge_changes(agent_id) do
        assert {change, refused.()} == {change, @invalid}
      end

      capture_log(fn -> assert IdentityOps.get_self_knowledge(agent_id) == nil end)
      assert Backend.record(record.key) == record
    end

    test "starts empty for an agent that has none", %{agent_id: agent_id} do
      start_store!([])

      assert {:error, :no_self_knowledge} = IdentityConsolidator.rollback(agent_id)
      assert capture_log(fn -> refute IdentityOps.get_self_knowledge(agent_id) end) == ""
      assert {:ok, %SelfKnowledge{}} = IdentityOps.add_insight(agent_id, "first", :capability)
      assert ["first"] == eventually_stored("self_knowledge:" <> agent_id, 1)
    end
  end

  describe "preferences" do
    test "security regression: are not replaced while they cannot be read", %{agent_id: agent_id} do
      record = stored_preferences(agent_id)
      start_store!([record], down?: true)

      for {change, refused} <- preference_changes(agent_id) do
        assert {change, refused.()} == {change, @unavailable}
      end

      assert capture_log(fn -> assert PreferencesStore.get_preferences(agent_id) == nil end) =~
               "Cannot read the preferences of #{agent_id}: store_unavailable"

      Backend.set_down(false)
      assert Backend.record(record.key) == record
      assert {:ok, prefs} = PreferencesStore.pin_memory(agent_id, "new")
      assert ["new", "stored"] == Enum.sort(prefs.pinned_memories)
    end

    test "security regression: are not replaced when they cannot be decoded", context do
      %{agent_id: agent_id} = context
      record = migrated("preferences:" <> agent_id, %{"decay_rate" => "damaged"})
      start_store!([record])

      for {change, refused} <- preference_changes(agent_id) do
        assert {change, refused.()} == {change, @invalid}
      end

      assert Backend.record(record.key) == record
    end

    test "security regression: are found without a restore on startup", %{agent_id: agent_id} do
      start_store!([stored_preferences(agent_id)])

      assert %Preferences{pinned_memories: ["stored"]} =
               PreferencesStore.get_preferences(agent_id)

      assert %Preferences{pinned_memories: ["stored"]} = PreferencesStore.get_or_create(agent_id)
    end

    test "start with the defaults for an agent that has none", %{agent_id: agent_id} do
      start_store!([])

      assert PreferencesStore.get_preferences(agent_id) == nil
      assert %Preferences{pinned_memories: []} = PreferencesStore.get_or_create(agent_id)
    end
  end

  describe "working memory" do
    test "security regression: is an error while it cannot be read", %{agent_id: agent_id} do
      stored = agent_id |> WorkingMemory.new() |> WorkingMemory.add_concern("stored")
      record = migrated("working_memory:" <> agent_id, json(WorkingMemory.Core.serialize(stored)))
      start_store!([record], down?: true)

      assert {:error, {:working_memory_store, _reason}} =
               WorkingMemoryOps.load_working_memory(agent_id)

      assert {:error, {:working_memory_store, _reason}} =
               WorkingMemoryOps.fetch_working_memory(agent_id)

      # Without the active skills the list of versions would be wrong.
      assert {:error, :skill_manifest_unavailable} =
               Arbor.Memory.WorkingMemoryOps.skill_version_manifest(agent_id)

      assert capture_log(fn ->
               assert Arbor.Memory.WorkingMemoryOps.get_working_memory(agent_id) == nil
             end) =~
               "cannot read the working memory of #{agent_id}"

      Backend.set_down(false)
      assert Backend.record(record.key) == record

      assert {:ok, %WorkingMemory{concerns: ["stored"]}} =
               WorkingMemoryOps.fetch_working_memory(agent_id)

      assert %WorkingMemory{concerns: ["stored"]} = WorkingMemoryOps.load_working_memory(agent_id)
    end

    test "a reflection that cannot be stored is in the log", %{agent_id: agent_id} do
      start_store!([], down?: true)
      add = fn -> Integrations.add_thought_to_working_memory(agent_id, "[Insight] x") end
      warning = "A reflection of #{agent_id} is not in its working memory"

      assert capture_log(fn -> assert :ok = add.() end) =~ warning

      Backend.set_down(false)
      # An agent without a working memory gets none by reflecting.
      refute capture_log(fn -> assert :ok = add.() end) =~ warning
      assert {:error, :not_found} = WorkingMemoryOps.fetch_working_memory(agent_id)
    end

    test "starts empty for an agent that has none", %{agent_id: agent_id} do
      start_store!([])

      assert {:error, :not_found} = WorkingMemoryOps.fetch_working_memory(agent_id)

      assert capture_log(fn ->
               refute Arbor.Memory.WorkingMemoryOps.get_working_memory(agent_id)
             end) == ""

      assert %WorkingMemory{recent_thoughts: []} = WorkingMemoryOps.load_working_memory(agent_id)
    end
  end

  test "security regression: clearing code patterns spares an agent with a longer ID", context do
    %{agent_id: agent_id} = context
    [own, other] = for id <- [agent_id, agent_id <> "0"], do: "code_patterns:#{id}:code_1"
    start_store!([migrated(own, %{}), migrated(other, %{})], down?: true)

    assert @unavailable == CodeStore.clear(agent_id)

    Backend.set_down(false)
    assert :ok = CodeStore.clear(agent_id)
    assert Backend.record(own) == nil
    assert %{} = Backend.record(other)
  end

  defp self_knowledge_changes(agent_id) do
    change = %{change: %{field: :values, new_value: {:honesty, 0.9}}}

    [
      capability: fn -> IdentityOps.add_insight(agent_id, "new", :capability) end,
      trait: fn -> IdentityOps.add_insight(agent_id, "curious", :trait) end,
      value: fn -> IdentityOps.add_insight(agent_id, "honesty", :value) end,
      proposal: fn -> IdentityConsolidator.apply_accepted_change(agent_id, change) end,
      rollback: fn -> IdentityConsolidator.rollback(agent_id) end
    ]
  end

  defp preference_changes(agent_id) do
    [
      create: fn -> PreferencesStore.get_or_create(agent_id) end,
      adjust: fn -> PreferencesStore.adjust_preference(agent_id, :decay_rate, 0.2) end,
      pin: fn -> PreferencesStore.pin_memory(agent_id, "new") end,
      unpin: fn -> PreferencesStore.unpin_memory(agent_id, "stored") end,
      context: fn -> PreferencesStore.set_context_preference(agent_id, :include_goals, false) end
    ]
  end

  defp stored_self_knowledge(agent_id) do
    data =
      agent_id
      |> SelfKnowledge.Core.new()
      |> SelfKnowledge.Core.add_capability("stored", 0.8)
      |> SelfKnowledge.Core.serialize()
      |> json()

    migrated("self_knowledge:" <> agent_id, data)
  end

  defp stored_preferences(agent_id) do
    data = agent_id |> Preferences.new() |> Preferences.pin("stored") |> Preferences.serialize()
    migrated("preferences:" <> agent_id, json(data))
  end

  defp json(data), do: data |> Jason.encode!() |> Jason.decode!()

  defp names(capabilities), do: capabilities |> Enum.map(& &1.name) |> Enum.sort()

  # The write is asynchronous.
  defp eventually_stored(key, count, attempts \\ 200) do
    record = Backend.record(key)

    stored =
      if record, do: names(SelfKnowledge.Core.deserialize(record.data).capabilities), else: []

    if length(stored) == count or attempts == 0 do
      stored
    else
      Process.sleep(10)
      eventually_stored(key, count, attempts - 1)
    end
  end

  defp start_store!(records, opts \\ []) do
    start_supervised!({Backend, records})
    Backend.set_down(Keyword.get(opts, :down?, false))

    start_supervised!(
      {BufferedStore, name: :arbor_memory_durable, backend: Backend, write_mode: :sync}
    )
  end
end
