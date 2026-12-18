defmodule Arbor.Trust.AuthorityEnumerationTest do
  use ExUnit.Case, async: false

  @moduletag :fast
  import Arbor.Trust.TestHelpers, only: [actor_authority!: 0]

  defmodule AlwaysAutoPolicy do
    @moduledoc false
    def effective_mode(_agent_id, _resource_uri, _opts), do: :auto
  end

  setup :start_infrastructure

  describe "enumerate_authority/3" do
    test "reports a held infrastructure URI with the canonical host default", %{
      agent_id: agent_id,
      actor_authority: actor_authority
    } do
      uri = "arbor://agent/discover_tools"
      create_profile_with_rules(agent_id, :block, %{})

      assert {:ok, _capability} =
               Arbor.Security.grant(
                 principal: agent_id,
                 resource: uri,
                 actor_authority: actor_authority
               )

      assert {:ok, snapshot} = Arbor.Trust.enumerate_authority(agent_id, [uri])
      assert entry(snapshot, uri).mode == :auto
      assert snapshot.effective_uris == [uri]
    end

    test "hides a held URI when its permissive profile baseline is constrained", %{
      agent_id: agent_id,
      actor_authority: actor_authority
    } do
      uri = "arbor://fs/read"
      create_profile_with_rules(agent_id, :allow, %{})

      assert {:ok, _capability} =
               Arbor.Security.grant(
                 principal: agent_id,
                 resource: uri,
                 actor_authority: actor_authority
               )

      assert {:ok, snapshot} = Arbor.Trust.enumerate_authority(agent_id, [uri])
      assert entry(snapshot, uri).mode == :block
      assert snapshot.effective_uris == []
    end

    test "returns held caps plus profile-mintable candidate URIs without minting", %{
      agent_id: agent_id,
      actor_authority: actor_authority
    } do
      set_policy_enforcer_enabled(true)

      create_profile_with_rules(agent_id, :ask, %{
        "arbor://memory" => :auto,
        "arbor://code/write" => :block
      })

      {:ok, held_cap} =
        Arbor.Security.grant(
          principal: agent_id,
          resource: "arbor://fs/read",
          actor_authority: actor_authority
        )

      {:ok, caps_before} = Arbor.Security.list_capabilities(agent_id)

      {:ok, snapshot} =
        Arbor.Trust.enumerate_authority(agent_id, [
          "arbor://fs/read",
          "arbor://memory/recall",
          "arbor://code/write"
        ])

      {:ok, caps_after} = Arbor.Security.list_capabilities(agent_id)

      assert Enum.map(caps_after, & &1.id) == Enum.map(caps_before, & &1.id)
      assert "arbor://fs/read" in snapshot.held_uris
      assert snapshot.policy_mintable_uris == ["arbor://memory/recall"]
      assert snapshot.effective_uris == ["arbor://fs/read", "arbor://memory/recall"]

      fs_read = entry(snapshot, "arbor://fs/read")
      assert fs_read.held
      refute fs_read.policy_mintable
      assert fs_read.held_capability_ids == [held_cap.id]
      assert fs_read.sources == [:held_capability]

      memory = entry(snapshot, "arbor://memory/recall")
      refute memory.held
      assert memory.policy_mintable
      assert memory.mode == :auto
      assert memory.sources == [:policy_mintable]

      code_write = entry(snapshot, "arbor://code/write")
      refute code_write.held
      refute code_write.policy_mintable
      assert code_write.mode == :block
      assert code_write.sources == []
    end

    test "does not treat a missing trust profile as policy-mintable", %{agent_id: agent_id} do
      {:ok, snapshot} = Arbor.Trust.enumerate_authority(agent_id, ["arbor://memory/recall"])

      memory = entry(snapshot, "arbor://memory/recall")
      refute memory.held
      refute memory.policy_mintable
      assert memory.mode == :ask
      assert memory.sources == []
      refute Map.has_key?(memory, :policy_error)
    end

    test "security regression: missing profile stays unmintable when the enforcer is on", %{
      agent_id: agent_id
    } do
      # Production default is policy_enforcer_enabled: true. The missing-profile
      # stub uses Profile.new/1 baseline :ask, and :ask is a grant decision —
      # so an unknown no-grant agent used to look fully tooled.
      set_policy_enforcer_enabled(true)
      assert {:error, :not_found} = Arbor.Trust.get_trust_profile(agent_id)

      {:ok, snapshot} =
        Arbor.Trust.enumerate_authority(agent_id, [
          "arbor://fs/read",
          "arbor://memory/recall",
          "arbor://shell/exec"
        ])

      assert snapshot.held_uris == []
      assert snapshot.policy_mintable_uris == []
      assert snapshot.effective_uris == []

      for uri <- ["arbor://fs/read", "arbor://memory/recall", "arbor://shell/exec"] do
        found = entry(snapshot, uri)
        refute found.held
        refute found.policy_mintable
        assert found.sources == []
      end
    end

    test "security regression: leftover permissive policy defaults cannot mint for an unknown agent",
         %{agent_id: agent_id} do
      set_policy_enforcer_enabled(true)

      previous_module = Application.get_env(:arbor_trust, :policy_module)
      previous_permissive = Application.get_env(:arbor_trust, :allow_permissive_baseline)
      Application.put_env(:arbor_trust, :policy_module, __MODULE__.AlwaysAutoPolicy)
      Application.put_env(:arbor_trust, :allow_permissive_baseline, true)

      on_exit(fn ->
        restore_trust_env(:policy_module, previous_module)
        restore_trust_env(:allow_permissive_baseline, previous_permissive)
      end)

      assert {:error, :not_found} = Arbor.Trust.get_trust_profile(agent_id)

      {:ok, snapshot} = Arbor.Trust.enumerate_authority(agent_id, ["arbor://fs/read"])
      found = entry(snapshot, "arbor://fs/read")
      refute found.held
      refute found.policy_mintable
      assert snapshot.policy_mintable_uris == []
    end

    test "does not report policy-mintable URIs when policy enforcer is disabled", %{
      agent_id: agent_id
    } do
      previous = Application.get_env(:arbor_trust, :policy_enforcer_enabled)
      Application.put_env(:arbor_trust, :policy_enforcer_enabled, false)

      on_exit(fn ->
        if is_nil(previous) do
          Application.delete_env(:arbor_trust, :policy_enforcer_enabled)
        else
          Application.put_env(:arbor_trust, :policy_enforcer_enabled, previous)
        end
      end)

      create_profile_with_rules(agent_id, :ask, %{"arbor://memory" => :auto})

      {:ok, snapshot} = Arbor.Trust.enumerate_authority(agent_id, ["arbor://memory/recall"])

      memory = entry(snapshot, "arbor://memory/recall")
      assert memory.mode == :auto
      refute memory.policy_mintable
      assert memory.sources == []
    end

    test "B6 security regression: unprofiled auto rules are not policy-mintable", %{
      agent_id: agent_id
    } do
      set_policy_enforcer_enabled(true)
      create_profile_with_rules(agent_id, :ask, %{"arbor://unprofiled" => :auto})

      {:ok, snapshot} = Arbor.Trust.enumerate_authority(agent_id, ["arbor://unprofiled/op"])

      entry = entry(snapshot, "arbor://unprofiled/op")
      assert entry.mode == :auto
      refute entry.held
      refute entry.policy_mintable
      assert entry.sources == []
      assert snapshot.policy_mintable_uris == []
    end
  end

  defp entry(snapshot, uri) do
    Enum.find(snapshot.candidate_entries, &(&1.uri == uri)) ||
      flunk("missing authority entry for #{uri}")
  end

  defp start_infrastructure(_context) do
    ensure_started(Arbor.Security.Identity.Registry)
    ensure_started(Arbor.Security.SystemAuthority)
    ensure_started(Arbor.Security.CapabilityStore)
    ensure_started(Arbor.Security.Reflex.Registry)
    ensure_started(Arbor.Security.Constraint.RateLimiter)

    ensure_started(Arbor.Trust.EventStore)
    ensure_started(Arbor.Trust.Store)

    ensure_started(Arbor.Trust.Manager,
      circuit_breaker: false,
      decay: false,
      event_store: true
    )

    agent_id = "agent_authority_enum_#{System.unique_integer([:positive])}"
    {_identity, actor_authority} = actor_authority!()

    on_exit(fn ->
      if Process.whereis(Arbor.Security.CapabilityStore) do
        case Arbor.Security.list_capabilities(agent_id) do
          {:ok, caps} -> Enum.each(caps, &Arbor.Security.revoke_fixture(&1.id))
          _ -> :ok
        end
      end
    end)

    {:ok, agent_id: agent_id, actor_authority: actor_authority}
  end

  defp ensure_started(module, opts \\ []) do
    if Process.whereis(module) do
      :already_running
    else
      start_supervised!({module, opts})
    end
  end

  defp create_profile_with_rules(agent_id, baseline, rules) do
    case Arbor.Trust.create_trust_profile(agent_id) do
      {:ok, _} -> :ok
      {:error, :already_exists} -> :ok
    end

    Arbor.Trust.Store.update_profile(agent_id, fn profile ->
      %{profile | baseline: baseline, rules: rules}
    end)
  end

  defp set_policy_enforcer_enabled(value) do
    previous = Application.get_env(:arbor_trust, :policy_enforcer_enabled)
    Application.put_env(:arbor_trust, :policy_enforcer_enabled, value)

    on_exit(fn ->
      restore_trust_env(:policy_enforcer_enabled, previous)
    end)
  end

  defp restore_trust_env(key, previous) do
    if is_nil(previous) do
      Application.delete_env(:arbor_trust, key)
    else
      Application.put_env(:arbor_trust, key, previous)
    end
  end
end
