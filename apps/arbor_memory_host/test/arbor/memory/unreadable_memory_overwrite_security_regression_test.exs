defmodule Arbor.Memory.UnreadableMemoryOverwriteSecurityRegressionTest do
  @moduledoc """
  Self-knowledge, preferences and working memory are read, changed and written
  back. A failed read must refuse the change: starting from an empty value would
  replace what the agent has stored.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Arbor.Common.SkillLibrary
  alias Arbor.Contracts.Security.Identity
  alias Arbor.Memory.CodeStore
  alias Arbor.Memory.Host.SkillManifest
  alias Arbor.Memory.IdentityConsolidator
  alias Arbor.Memory.IdentityOps
  alias Arbor.Memory.Preferences
  alias Arbor.Memory.PreferencesStore
  alias Arbor.Memory.ReflectionProcessor.Integrations
  alias Arbor.Memory.SelfKnowledge
  alias Arbor.Memory.Test.StoredMemoryBackend, as: Backend
  alias Arbor.Memory.WorkingMemory
  alias Arbor.Memory.WorkingMemoryOps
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
    test "the host refuses unreadable skills, then preserves live approvals and builtin pins" do
      unless Process.whereis(SkillLibrary), do: start_supervised!({SkillLibrary, dirs: []})
      {:ok, identity} = Identity.generate()
      :ok = Arbor.Security.register_identity_fixture(Identity.public_only(identity))
      agent_id = identity.agent_id
      on_exit(fn -> :ets.delete(:arbor_working_memory, agent_id) end)
      configure_common!(:skill_security_module, Arbor.Security)

      [approved, revoked, builtin] =
        for label <- ["approved", "revoked", "builtin"] do
          name = "manifest-#{label}-#{System.unique_integer([:positive])}"

          :ok =
            SkillLibrary.register(%{
              name: name,
              description: label,
              body: "fixed #{label} instructions",
              allowed_tools: [],
              taint: :untrusted,
              metadata: %{}
            })

          {:ok, version} = SkillLibrary.prepare_approval(name)
          version
        end

      configure_common!(:trusted_skill_versions, %{builtin.name => builtin.digest})

      references =
        for version <- [approved, revoked] do
          {:ok, cap} =
            Arbor.Security.grant_fixture(principal: agent_id, resource: version.resource_uri)

          on_exit(fn -> Arbor.Security.revoke_fixture(cap.id) end)
          {:ok, resolved} = SkillLibrary.resolve_approved_version(version.name, agent_id)
          {cap, resolved.approval}
        end

      [{_approved_cap, approved_ref}, {revoked_cap, revoked_ref}] = references
      :ok = Arbor.Security.revoke_fixture(revoked_cap.id)

      stored =
        agent_id
        |> WorkingMemory.new()
        |> WorkingMemory.add_concern("stored")
        |> Map.put(:active_skills, [approved_ref, revoked_ref])

      record = migrated("working_memory:" <> agent_id, json(WorkingMemory.Core.serialize(stored)))
      start_store!([record], down?: true)
      tracer = start_manifest_trace!()

      assert {:error, :skill_manifest_unavailable} = SkillManifest.get(agent_id)
      assert manifest_calls(tracer) == []
      assert Backend.record(record.key) == record

      Backend.set_down(false)
      assert {:ok, manifest} = SkillManifest.get(agent_id)
      assert [{^agent_id, active_skills}] = manifest_calls(tracer)
      :erlang.trace(self(), false, [:call])

      assert {:ok, recovered} = WorkingMemoryOps.fetch_working_memory(agent_id)
      assert recovered.concerns == ["stored"]
      assert active_skills == recovered.active_skills
      assert length(active_skills) == 2
      assert {:ok, ^manifest} = SkillLibrary.version_manifest(agent_id, active_skills)
      assert [%{name: approved_name, version_digest: digest}] = manifest.active_versions
      assert approved_name == approved.name
      assert digest == approved.digest
      refute Enum.any?(manifest.active_versions, &(&1.name == revoked.name))

      assert [%{name: builtin_name, state: "pinned", expected_digest: pin}] =
               manifest.builtin_versions

      assert builtin_name == builtin.name
      assert pin == builtin.digest
      assert byte_size(manifest.builtin_pin_digest) == 64
      assert length(manifest.implementation) == 6
      assert Enum.all?(manifest.implementation, &(byte_size(&1.loaded_md5) == 32))
      # The existing legacy reader adds its provenance wrapper on recovery.
      # That migration must retain every stored payload byte and the record ID.
      recovered_record = Backend.record(record.key)
      assert recovered_record.id == record.id
      assert recovered_record.data["payload"] == record.data
    end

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
               SkillManifest.get(agent_id)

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

  defp configure_common!(key, value) do
    previous = Application.fetch_env(:arbor_kernel, :common)
    settings = Application.get_env(:arbor_kernel, :common, [])
    Application.put_env(:arbor_kernel, :common, Keyword.put(settings, key, value))

    on_exit(fn ->
      case previous do
        {:ok, old} -> Application.put_env(:arbor_kernel, :common, old)
        :error -> Application.delete_env(:arbor_kernel, :common)
      end
    end)
  end

  defp start_manifest_trace! do
    target = {SkillLibrary, :version_manifest, 2}
    assert {:traced, false} == :erlang.trace_info(target, :traced)
    tracer = spawn_link(fn -> collect_manifest_calls([]) end)
    assert :erlang.trace_pattern(target, true, [:local]) == 1
    assert :erlang.trace(self(), true, [:call, {:tracer, tracer}]) == 1

    on_exit(fn ->
      :erlang.trace_pattern(target, false, [:local])
      if Process.alive?(tracer), do: send(tracer, :stop)
    end)

    tracer
  end

  defp manifest_calls(tracer) do
    owner = self()
    ref = :erlang.trace_delivered(owner)
    assert_receive {:trace_delivered, ^owner, ^ref}, 1_000
    send(tracer, {:drain, owner, ref})
    assert_receive {:manifest_calls, ^ref, calls}, 1_000
    calls
  end

  defp collect_manifest_calls(calls) do
    receive do
      {:trace, _pid, :call, {SkillLibrary, :version_manifest, [agent_id, skills]}} ->
        collect_manifest_calls([{agent_id, skills} | calls])

      {:drain, caller, ref} ->
        send(caller, {:manifest_calls, ref, Enum.reverse(calls)})
        collect_manifest_calls([])

      :stop ->
        :ok
    end
  end
end
