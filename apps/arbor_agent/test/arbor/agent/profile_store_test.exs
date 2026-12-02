defmodule Arbor.Agent.ProfileStoreTest do
  use ExUnit.Case, async: false
  @moduletag :fast

  alias Arbor.Agent.{Character, Profile, ProfileStore}
  alias Arbor.Contracts.Persistence.Record
  alias Arbor.Persistence.BufferedStore

  @store_name :arbor_agent_profiles

  test "profile reads use the Persistence Core boundary" do
    {:ok, {_module, chunks}} =
      ProfileStore
      |> :code.which()
      |> :beam_lib.chunks([:imports])

    imports = Keyword.fetch!(chunks, :imports)

    assert {Arbor.Persistence.Core, :get, 3} in imports
    assert {Arbor.Persistence.Core, :list, 2} in imports

    refute Enum.any?(imports, fn {module, function, _arity} ->
             module == BufferedStore and function in [:get, :list]
           end)
  end

  defmodule FailingProfileBackend do
    @moduledoc false
    @behaviour Arbor.Contracts.Persistence.Store

    @impl true
    def put(_key, _value, _opts), do: {:error, :profile_write_failed}

    @impl true
    def get(_key, _opts), do: {:error, :not_found}

    @impl true
    def delete(_key, _opts), do: :ok

    @impl true
    def list(_opts), do: {:ok, []}
  end

  setup do
    # Start a BufferedStore instance for tests (ETS-only, no backend)
    start_supervised!(
      Supervisor.child_spec(
        {BufferedStore, name: @store_name, backend: nil, write_mode: :sync},
        id: @store_name
      )
    )

    agents_dir =
      Path.join(
        Path.expand(System.tmp_dir!()),
        "arbor_profile_store_test_#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(agents_dir)
    previous_legacy_dir = Application.fetch_env(:arbor_agent, :legacy_agents_dir)
    Application.put_env(:arbor_agent, :legacy_agents_dir, agents_dir)

    on_exit(fn ->
      restore_fetched_env(:arbor_agent, :legacy_agents_dir, previous_legacy_dir)
      File.rm_rf!(agents_dir)
    end)

    {:ok, agents_dir: agents_dir}
  end

  defp make_profile(agent_id, opts \\ []) do
    character = Character.new(name: Keyword.get(opts, :name, "Test Agent"))

    %Profile{
      agent_id: agent_id,
      display_name: Keyword.get(opts, :display_name, "Test"),
      character: character,
      auto_start: Keyword.get(opts, :auto_start, false),
      metadata: Keyword.get(opts, :metadata, %{}),
      created_at: DateTime.utc_now(),
      version: 1
    }
  end

  # ============================================================================
  # Store / Load round-trip
  # ============================================================================

  describe "store_profile/1 and load_profile/1" do
    test "round-trip preserves all fields" do
      profile = make_profile("round-trip-1", auto_start: true)

      assert :ok = ProfileStore.store_profile(profile)
      assert {:ok, loaded} = ProfileStore.load_profile("round-trip-1")

      assert loaded.agent_id == "round-trip-1"
      assert loaded.display_name == "Test"
      assert loaded.auto_start == true
      assert loaded.character.name == "Test Agent"
    end

    test "overwrite on re-store" do
      profile1 = make_profile("overwrite-1", display_name: "Version 1")
      assert :ok = ProfileStore.store_profile(profile1)

      profile2 = make_profile("overwrite-1", display_name: "Version 2")
      assert :ok = ProfileStore.store_profile(profile2)

      assert {:ok, loaded} = ProfileStore.load_profile("overwrite-1")
      assert loaded.display_name == "Version 2"
    end

    test "durability regression: logical record id is domain-scoped, not the agent key" do
      agent_id = "agent_profile_record_identity"
      profile = make_profile(agent_id)

      assert :ok = ProfileStore.store_profile(profile)

      assert {:ok, %Arbor.Contracts.Persistence.Record{} = record} =
               BufferedStore.get(agent_id, name: @store_name)

      assert record.key == agent_id
      assert record.id == "agent_profile:#{agent_id}"
    end

    test "durability regression: backend failure is returned without a volatile profile" do
      assert :ok = stop_supervised(@store_name)

      start_supervised!(
        Supervisor.child_spec(
          {BufferedStore,
           name: @store_name,
           backend: FailingProfileBackend,
           write_mode: :sync,
           ack_mode: :backend},
          id: @store_name
        )
      )

      agent_id = "agent_profile_failed_durable_write"

      # A backend error does not prove whether a durable effect happened.
      assert {:error, :outcome_unknown} =
               agent_id
               |> make_profile()
               |> ProfileStore.store_profile()

      assert {:error, :not_found} =
               BufferedStore.get(agent_id, name: @store_name)
    end

    test "not found error for nonexistent profile" do
      assert {:error, :not_found} = ProfileStore.load_profile("does-not-exist")
    end
  end

  # ============================================================================
  # List profiles
  # ============================================================================

  describe "list_profiles/0" do
    test "returns all stored profiles" do
      for i <- 1..3 do
        ProfileStore.store_profile(make_profile("list-#{i}", name: "Agent #{i}"))
      end

      profiles = ProfileStore.list_profiles()
      ids = Enum.map(profiles, & &1.agent_id)

      assert "list-1" in ids
      assert "list-2" in ids
      assert "list-3" in ids
    end

    test "returns empty list when no profiles" do
      assert ProfileStore.list_profiles() == []
    end
  end

  # ============================================================================
  # Auto-start filtering
  # ============================================================================

  describe "list_auto_start_profiles/0" do
    test "returns only auto_start profiles" do
      ProfileStore.store_profile(make_profile("auto-1", auto_start: true))
      ProfileStore.store_profile(make_profile("auto-2", auto_start: false))
      ProfileStore.store_profile(make_profile("auto-3", auto_start: true))

      auto_profiles = ProfileStore.list_auto_start_profiles()
      ids = Enum.map(auto_profiles, & &1.agent_id)

      assert "auto-1" in ids
      assert "auto-3" in ids
      refute "auto-2" in ids
    end

    test "returns empty list when no auto_start profiles" do
      ProfileStore.store_profile(make_profile("no-auto-1", auto_start: false))
      assert ProfileStore.list_auto_start_profiles() == []
    end
  end

  # ============================================================================
  # Delete
  # ============================================================================

  describe "delete_profile/1" do
    test "removes profile from store" do
      ProfileStore.store_profile(make_profile("delete-1"))
      assert {:ok, _} = ProfileStore.load_profile("delete-1")

      assert :ok = ProfileStore.delete_profile("delete-1")
      assert {:error, :not_found} = ProfileStore.load_profile("delete-1")
    end

    test "delete is idempotent for nonexistent profile" do
      assert :ok = ProfileStore.delete_profile("never-existed")
    end
  end

  # ============================================================================
  # JSON migration
  # ============================================================================

  describe "migrate_json_profiles/0" do
    test "migrates profiles from JSON files", %{agents_dir: agents_dir} do
      agent_id = "migrate-test-#{System.unique_integer([:positive])}"
      profile = make_profile(agent_id, name: "Migrated Agent")
      {:ok, json} = Profile.to_json(profile)
      path = Path.join(agents_dir, "#{agent_id}.agent.json")
      File.write!(path, json)

      # Verify it's not in the store yet
      assert {:error, :not_found} = load_from_store_only(agent_id)

      # Run migration
      assert {:ok, count} = ProfileStore.migrate_json_profiles()
      assert count >= 1

      # Now it should be in the store
      assert {:ok, loaded} = ProfileStore.load_profile(agent_id)
      assert loaded.character.name == "Migrated Agent"

      # Cleanup
      File.rm(path)
    end

    test "migration is idempotent", %{agents_dir: agents_dir} do
      agent_id = "idempotent-#{System.unique_integer([:positive])}"
      profile = make_profile(agent_id)
      {:ok, json} = Profile.to_json(profile)
      path = Path.join(agents_dir, "#{agent_id}.agent.json")
      File.write!(path, json)

      # First migration
      assert {:ok, first_count} = ProfileStore.migrate_json_profiles()
      assert first_count >= 1

      # Second migration should not re-import
      assert {:ok, 0} = ProfileStore.migrate_json_profiles()

      # Cleanup
      File.rm(path)
    end
  end

  # ============================================================================
  # Dual-read fallback + lazy migration
  # ============================================================================

  describe "dual-read fallback" do
    test "load_profile falls back to JSON file and lazy-migrates", %{agents_dir: agents_dir} do
      agent_id = "fallback-#{System.unique_integer([:positive])}"
      profile = make_profile(agent_id, name: "Fallback Agent")
      {:ok, json} = Profile.to_json(profile)
      path = Path.join(agents_dir, "#{agent_id}.agent.json")
      File.write!(path, json)

      # Not in store, but should load via fallback
      assert {:error, :not_found} = load_from_store_only(agent_id)
      assert {:ok, loaded} = ProfileStore.load_profile(agent_id)
      assert loaded.character.name == "Fallback Agent"

      # After fallback, should now be in store (lazy migration)
      assert {:ok, stored} = load_from_store_only(agent_id)
      assert stored.character.name == "Fallback Agent"

      # Cleanup
      File.rm(path)
    end

    test "load_profile_readonly reads legacy JSON without migrating or deleting", %{
      agents_dir: agents_dir
    } do
      agent_id = "readonly-#{System.unique_integer([:positive])}"
      profile = make_profile(agent_id, name: "Readonly Agent")
      {:ok, json} = Profile.to_json(profile)
      path = Path.join(agents_dir, "#{agent_id}.agent.json")
      File.write!(path, json)

      assert {:error, :not_found} = load_from_store_only(agent_id)
      assert {:ok, loaded} = ProfileStore.load_profile_readonly(agent_id)
      assert loaded.character.name == "Readonly Agent"

      # Must not lazy-migrate
      assert {:error, :not_found} = load_from_store_only(agent_id)
      assert File.exists?(path)

      File.rm(path)
    end

    test "security regression: serialized read-only load preserves missing authority fields" do
      agent_id = "serialized-presence-#{System.unique_integer([:positive])}"

      serialized =
        agent_id
        |> make_profile()
        |> Profile.serialize()
        |> Map.delete("metadata")
        |> Map.delete("version")
        |> Map.delete("initial_capabilities")

      record = Record.new(agent_id, serialized, id: "agent_profile:#{agent_id}")
      assert :ok = BufferedStore.put(agent_id, record, name: @store_name)

      assert {:ok, raw} = ProfileStore.load_profile_authority_readonly(agent_id)
      refute Map.has_key?(raw, "metadata")
      refute Map.has_key?(raw, "version")
      refute Map.has_key?(raw, "initial_capabilities")
      refute Map.has_key?(raw, "character")
      refute Map.has_key?(raw, "identity")

      # The ordinary normalized read remains backward compatible and applies
      # Profile defaults; authority inspection deliberately uses the raw read.
      assert {:ok, normalized} = ProfileStore.load_profile_readonly(agent_id)
      assert normalized.metadata == %{}
      assert normalized.version == 1
      assert normalized.initial_capabilities == []
    end
  end

  # ============================================================================
  # auto_start field serialization
  # ============================================================================

  describe "auto_start field" do
    test "auto_start defaults to false" do
      profile = make_profile("default-auto")
      assert profile.auto_start == false
    end

    test "auto_start survives store round-trip" do
      profile = make_profile("auto-rt", auto_start: true)
      ProfileStore.store_profile(profile)

      {:ok, loaded} = ProfileStore.load_profile("auto-rt")
      assert loaded.auto_start == true
    end

    test "auto_start survives JSON round-trip" do
      profile = make_profile("auto-json", auto_start: true)
      {:ok, json} = Profile.to_json(profile)
      {:ok, restored} = Profile.from_json(json)

      assert restored.auto_start == true
    end

    test "old profiles without auto_start deserialize as false" do
      # Simulate old JSON without auto_start field
      old_json =
        Jason.encode!(%{
          "agent_id" => "old-agent",
          "character" => %{"name" => "Old"},
          "version" => 1
        })

      {:ok, profile} = Profile.from_json(old_json)
      assert profile.auto_start == false
    end
  end

  # ============================================================================
  # available?/0
  # ============================================================================

  describe "available?/0" do
    test "returns true when store is running" do
      assert ProfileStore.available?()
    end
  end

  describe "put_model_config_value/3" do
    test "writes a single field under metadata[:last_model_config]" do
      profile = make_profile("agent_pmcv_1")
      :ok = ProfileStore.store_profile(profile)

      assert :ok = ProfileStore.put_model_config_value("agent_pmcv_1", :runtime, :acp)

      {:ok, loaded} = ProfileStore.load_profile("agent_pmcv_1")
      assert get_in(loaded.metadata, [:last_model_config, :runtime]) == :acp
    end

    test "preserves other fields under metadata[:last_model_config]" do
      profile =
        make_profile("agent_pmcv_2",
          metadata: %{last_model_config: %{model: "original-model", provider: :anthropic}}
        )

      :ok = ProfileStore.store_profile(profile)
      assert :ok = ProfileStore.put_model_config_value("agent_pmcv_2", :runtime, :acp)

      {:ok, loaded} = ProfileStore.load_profile("agent_pmcv_2")
      lmc = loaded.metadata.last_model_config
      assert lmc.runtime == :acp
      assert lmc.model == "original-model"
      assert lmc.provider == :anthropic
    end

    test "preserves metadata fields outside last_model_config" do
      profile =
        make_profile("agent_pmcv_3",
          metadata: %{some_other_key: "preserved", last_model_config: %{model: "m"}}
        )

      :ok = ProfileStore.store_profile(profile)
      assert :ok = ProfileStore.put_model_config_value("agent_pmcv_3", :runtime, :acp)

      {:ok, loaded} = ProfileStore.load_profile("agent_pmcv_3")
      assert loaded.metadata.some_other_key == "preserved"
      assert loaded.metadata.last_model_config.runtime == :acp
      assert loaded.metadata.last_model_config.model == "m"
    end

    test "creates last_model_config when metadata had no such key" do
      profile = make_profile("agent_pmcv_4", metadata: %{unrelated: "field"})
      :ok = ProfileStore.store_profile(profile)

      assert :ok = ProfileStore.put_model_config_value("agent_pmcv_4", :model, "new-model")

      {:ok, loaded} = ProfileStore.load_profile("agent_pmcv_4")
      assert loaded.metadata.last_model_config == %{model: "new-model"}
      assert loaded.metadata.unrelated == "field"
    end

    test "returns {:error, :not_found} for unknown agent" do
      assert {:error, :not_found} =
               ProfileStore.put_model_config_value("agent_pmcv_does_not_exist", :model, "x")
    end

    test "fallback_chain (list) round-trips correctly" do
      profile = make_profile("agent_pmcv_5")
      :ok = ProfileStore.store_profile(profile)

      chain = [%{runtime: :acp}, %{model: "claude-sonnet-4-6"}]
      assert :ok = ProfileStore.put_model_config_value("agent_pmcv_5", :fallback_chain, chain)

      {:ok, loaded} = ProfileStore.load_profile("agent_pmcv_5")
      assert loaded.metadata.last_model_config.fallback_chain == chain
    end

    test "JSON-reloaded last_model_config keeps prior fields when putting a new key" do
      # Persistence (Postgres/JSON) stringifies metadata keys. put_model_config_value/3
      # used to read only :last_model_config, so a JSON-reloaded profile looked
      # empty and the write created a parallel atom-keyed map that dropped
      # every previously persisted field.
      profile =
        make_profile("agent_pmcv_json",
          metadata: %{
            last_model_config: %{id: "claude", provider: :anthropic, model: "claude-sonnet"}
          }
        )

      {:ok, json} = Jason.encode(Profile.serialize(profile))
      {:ok, serialized} = Jason.decode(json)
      {:ok, restored} = Profile.deserialize(serialized)

      :ok = ProfileStore.store_profile(restored)
      assert :ok = ProfileStore.put_model_config_value("agent_pmcv_json", :runtime, :acp)

      {:ok, loaded} = ProfileStore.load_profile("agent_pmcv_json")
      lmc = loaded.metadata[:last_model_config]
      assert lmc[:id] == "claude"
      assert lmc[:provider] == "anthropic"
      assert lmc[:model] == "claude-sonnet"
      assert lmc[:runtime] == :acp
      refute Map.has_key?(loaded.metadata, "last_model_config")
    end
  end

  defp restore_fetched_env(app, key, :error), do: Application.delete_env(app, key)
  defp restore_fetched_env(app, key, {:ok, value}), do: Application.put_env(app, key, value)

  # Helper: load directly from store (no JSON fallback)
  defp load_from_store_only(agent_id) do
    case BufferedStore.get(agent_id, name: @store_name) do
      {:ok, raw} ->
        data =
          case raw do
            %Arbor.Contracts.Persistence.Record{data: d} -> d
            %{} = d -> d
          end

        Profile.deserialize(data)

      {:error, _} = error ->
        error
    end
  end
end
