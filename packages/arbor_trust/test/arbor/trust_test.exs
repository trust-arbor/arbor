defmodule Arbor.TrustTest do
  use ExUnit.Case, async: false

  @moduletag :fast

  alias Arbor.Trust
  alias Arbor.Trust.EventStore
  alias Arbor.Trust.Manager
  alias Arbor.Trust.PolicyHost
  alias Arbor.Trust.Store

  setup do
    # Start EventStore
    start_supervised!({EventStore, []})

    # Start Store (ETS-based, no dependencies)
    start_supervised!({Store, []})

    # Start Manager (depends on Store, EventStore)
    start_supervised!(
      {Manager,
       [
         circuit_breaker: false,
         decay: false,
         event_store: true
       ]}
    )

    :ok
  end

  # ===========================================================================
  # Lifecycle
  # ===========================================================================

  describe "healthy?/0" do
    test "returns true when Manager is running" do
      assert Trust.healthy?() == true
    end
  end

  # ===========================================================================
  # Trust Profile Management
  # ===========================================================================

  describe "capability_grant_owner_status/0" do
    test "reports the fixed capability required for operator provisioning" do
      assert %{required_capability: "arbor://security/grant/**"} =
               Trust.capability_grant_owner_status()
    end
  end

  describe "policy preset_rules/1" do
    test "reads the configured presets and preserves the cautious fallback" do
      for name <- [:cautious, :balanced, :hands_off, :full_trust] do
        assert {baseline, rules} = Arbor.Trust.Policy.preset_rules(name)
        assert baseline in [:block, :ask, :allow, :auto]
        assert is_map(rules)
      end

      assert Arbor.Trust.Policy.preset_rules(:unknown) ==
               Arbor.Trust.Policy.preset_rules(:cautious)
    end
  end

  describe "create_trust_profile/1" do
    test "creates a profile via the facade" do
      assert {:ok, profile} = Trust.create_trust_profile("facade_create")
      assert profile.agent_id == "facade_create"
      assert profile.baseline == :ask
    end

    test "profile has correct initial state" do
      {:ok, profile} = Trust.create_trust_profile("facade_init")
      assert profile.frozen == false
      assert profile.baseline == :ask
    end
  end

  describe "get_trust_profile/1" do
    test "returns created profile" do
      {:ok, _} = Trust.create_trust_profile("facade_get")
      assert {:ok, profile} = Trust.get_trust_profile("facade_get")
      assert profile.agent_id == "facade_get"
    end

    test "returns error for non-existent profile" do
      assert {:error, :not_found} = Trust.get_trust_profile("facade_nonexistent")
    end
  end

  describe "update_existing_policy/3" do
    test "does not create a missing profile" do
      assert {:error, :not_found} =
               Trust.update_existing_policy("facade_missing_policy", :block, {:replace, %{}})

      assert {:error, :not_found} = Trust.get_trust_profile("facade_missing_policy")
    end

    test "atomically replaces baseline and rules while preserving other profile state" do
      agent_id = "facade_replace_policy"
      assert {:ok, _} = Trust.create_trust_profile(agent_id)
      assert {:ok, _} = Trust.set_rule(agent_id, "arbor://old/path", :ask)
      assert :ok = Trust.freeze_trust(agent_id, :incident)

      rules = %{
        "arbor://orchestrator" => :auto,
        "arbor://agent/spawn_worker" => :block
      }

      assert {:ok, profile} =
               Trust.update_existing_policy(agent_id, :block, {:replace, rules})

      assert profile.baseline == :block
      assert profile.rules == rules
      assert profile.frozen
      assert profile.frozen_reason == :incident
    end

    test "merges ordered rules after changing the baseline" do
      agent_id = "facade_merge_policy"
      assert {:ok, _} = Trust.create_trust_profile(agent_id)
      assert {:ok, _} = Trust.set_rule(agent_id, "arbor://existing/path", :ask)

      changes = [
        {"arbor://shell/exec", :allow},
        {"arbor://tool/run", :auto},
        {"arbor://shell/exec", :block}
      ]

      assert {:ok, profile} =
               Trust.update_existing_policy(agent_id, :allow, {:merge, changes})

      assert profile.baseline == :allow
      assert profile.rules["arbor://existing/path"] == :ask
      assert profile.rules["arbor://tool/run"] == :auto
      assert profile.rules["arbor://shell/exec"] == :block
    end

    test "rejects malformed merge entries without stopping the Store" do
      agent_id = "facade_malformed_merge"
      assert {:ok, _} = Trust.create_trust_profile(agent_id)
      assert {:ok, original} = Trust.get_trust_profile(agent_id)

      assert {:error, :invalid_policy_update} =
               Trust.update_existing_policy(agent_id, :allow, {
                 :merge,
                 [{"arbor://tool/run", :allow}, {"arbor://shell/exec", :unsupported}]
               })

      assert is_pid(Process.whereis(Store))
      assert {:ok, profile} = Trust.get_trust_profile(agent_id)
      assert profile.baseline == original.baseline
      assert profile.rules == original.rules
    end

    test "does not turn an unavailable Store exit into a returned error" do
      agent_id = "facade_store_unavailable"
      assert {:ok, _} = Trust.create_trust_profile(agent_id)
      assert :ok = stop_supervised(Store)

      assert catch_exit(Trust.update_existing_policy(agent_id, :block, {:replace, %{}}))
    end
  end

  # ===========================================================================
  # Trust Events
  # ===========================================================================

  describe "record_trust_event/3" do
    # The scoring/counter feedback loop was removed (tiers-retirement phase 3b):
    # recording an event returns :ok and records the event for audit, but no
    # longer mutates the profile counters/scores.
    test "accepts action_success event without mutating counters" do
      {:ok, _} = Trust.create_trust_profile("facade_evt_success")
      assert :ok = Trust.record_trust_event("facade_evt_success", :action_success, %{})
      Process.sleep(50)

      {:ok, profile} = Trust.get_trust_profile("facade_evt_success")
      # Recording an event no longer mutates the profile (scoring removed); the
      # profile stays valid and unfrozen.
      refute profile.frozen
    end

    test "accepts security_violation event without mutating the profile" do
      {:ok, _} = Trust.create_trust_profile("facade_evt_sec")
      assert :ok = Trust.record_trust_event("facade_evt_sec", :security_violation, %{})
      Process.sleep(50)

      {:ok, profile} = Trust.get_trust_profile("facade_evt_sec")
      refute profile.frozen
    end

    test "accepts test_passed / test_failed events without mutating the profile" do
      {:ok, _} = Trust.create_trust_profile("facade_evt_test")
      assert :ok = Trust.record_trust_event("facade_evt_test", :test_passed, %{})
      assert :ok = Trust.record_trust_event("facade_evt_test", :test_failed, %{})
      Process.sleep(50)

      {:ok, profile} = Trust.get_trust_profile("facade_evt_test")
      refute profile.frozen
    end

    test "accepts metadata with events" do
      {:ok, _} = Trust.create_trust_profile("facade_evt_meta")

      assert :ok =
               Trust.record_trust_event("facade_evt_meta", :action_success, %{
                 action: "file_read",
                 duration_ms: 42
               })

      Process.sleep(50)
      {:ok, profile} = Trust.get_trust_profile("facade_evt_meta")
      assert profile.agent_id == "facade_evt_meta"
    end

    test "defaults metadata to empty map" do
      {:ok, _} = Trust.create_trust_profile("facade_evt_no_meta")
      assert :ok = Trust.record_trust_event("facade_evt_no_meta", :action_success)
      Process.sleep(50)

      {:ok, profile} = Trust.get_trust_profile("facade_evt_no_meta")
      assert profile.agent_id == "facade_evt_no_meta"
    end
  end

  # ===========================================================================
  # Trust Freezing
  # ===========================================================================

  describe "freeze_trust/2" do
    test "freezes an agent's trust" do
      {:ok, _} = Trust.create_trust_profile("facade_freeze")
      assert :ok = Trust.freeze_trust("facade_freeze", :rapid_failures)

      {:ok, profile} = Trust.get_trust_profile("facade_freeze")
      assert profile.frozen == true
      assert profile.frozen_reason == :rapid_failures
    end

    test "returns error for non-existent agent" do
      assert {:error, :not_found} = Trust.freeze_trust("facade_no_freeze", :reason)
    end
  end

  describe "unfreeze_trust/1" do
    test "unfreezes an agent's trust" do
      {:ok, _} = Trust.create_trust_profile("facade_unfreeze")
      :ok = Trust.freeze_trust("facade_unfreeze", :test)
      assert :ok = Trust.unfreeze_trust("facade_unfreeze")

      {:ok, profile} = Trust.get_trust_profile("facade_unfreeze")
      assert profile.frozen == false
      assert profile.frozen_reason == nil
    end

    test "returns error for non-existent agent" do
      assert {:error, :not_found} = Trust.unfreeze_trust("facade_no_unfreeze")
    end
  end

  # Trust authorization (check_trust_authorization/2) was removed in the
  # tiers-retirement phase 3c — there is no trust-tier band. Authorization runs
  # on the granular baseline/rules + capability checks (see Policy tests).

  # ===========================================================================
  # Administration
  # ===========================================================================

  describe "list_profiles/0 and list_profiles/1" do
    test "lists all profiles" do
      {:ok, _} = Trust.create_trust_profile("facade_list_a")
      {:ok, _} = Trust.create_trust_profile("facade_list_b")

      {:ok, profiles} = Trust.list_profiles()
      agent_ids = Enum.map(profiles, & &1.agent_id)
      assert "facade_list_a" in agent_ids
      assert "facade_list_b" in agent_ids
    end
  end

  describe "get_events/2" do
    test "returns events for an agent" do
      {:ok, _} = Trust.create_trust_profile("facade_get_events")

      :ok = Trust.record_trust_event("facade_get_events", :action_success, %{})
      Process.sleep(50)

      {:ok, events} = Trust.get_events("facade_get_events")
      assert is_list(events)
      assert events != []
    end

    test "supports limit option" do
      {:ok, _} = Trust.create_trust_profile("facade_events_limit")

      for _ <- 1..5 do
        :ok = Trust.record_trust_event("facade_events_limit", :action_success, %{})
        Process.sleep(10)
      end

      Process.sleep(50)

      {:ok, events} = Trust.get_events("facade_events_limit", limit: 2)
      assert length(events) <= 2
    end
  end

  describe "run_decay_check/0" do
    test "runs without error" do
      assert :ok = Trust.run_decay_check()
    end
  end

  describe "explain/2 and set_rule/3" do
    @coding_uri "arbor://action/coding/design_council_review"

    setup do
      case PolicyHost.start_link([]) do
        {:ok, _pid} -> :ok
        {:error, {:already_started, _pid}} -> :ok
      end

      :ok
    end

    test "explain reports user_match nil before a rule and the prefix after set_rule" do
      agent_id = "facade_explain_#{System.unique_integer([:positive])}"
      assert {:ok, _} = Trust.create_trust_profile(agent_id)

      before = Arbor.Trust.Policy.explain(agent_id, @coding_uri)
      assert before.effective_mode in [:block, :ask, :allow, :auto]
      assert before.user_match == nil

      assert {:ok, stored} = Trust.set_rule(agent_id, @coding_uri, :auto)
      assert stored.rules[@coding_uri] == :auto

      {:ok, profile} = Trust.get_trust_profile(agent_id)
      assert profile.rules[@coding_uri] == :auto

      after_rule = Arbor.Trust.Policy.explain(agent_id, @coding_uri)
      assert after_rule.user_match == {@coding_uri, :auto}
      assert after_rule.effective_mode in [:auto, :allow]
    end

    test "set_rule rejects a bad mode and a missing profile" do
      assert {:error, :invalid_rule} = Trust.set_rule("agent_missing", @coding_uri, :nope)

      assert {:error, :not_found} =
               Trust.set_rule(
                 "agent_missing_profile_#{System.unique_integer([:positive])}",
                 @coding_uri,
                 :auto
               )
    end
  end

  describe "set_rule/3 never-widen guard" do
    setup do
      case PolicyHost.start_link([]) do
        {:ok, _pid} -> :ok
        {:error, {:already_started, _pid}} -> :ok
      end

      :ok
    end

    test "refuses glob, wildcard, bare-namespace, traversal, and unparseable prefixes" do
      prefixes = [
        "arbor://action/coding/**",
        "arbor://action/coding/*",
        "arbor://action",
        "arbor://action/coding/../sibling",
        "not-a-uri"
      ]

      Enum.each(prefixes, fn prefix ->
        agent_id = "facade_guard_#{System.unique_integer([:positive])}"
        assert {:ok, before} = Trust.create_trust_profile(agent_id)
        assert {:error, {:unsafe_prefix, _reason}} = Trust.set_rule(agent_id, prefix, :auto)
        assert {:ok, after_profile} = Trust.get_trust_profile(agent_id)
        assert after_profile == before
      end)
    end

    test "accepts a bare coding leaf and stores the exact prefix" do
      leaf = "arbor://action/coding/design_council_review"
      agent_id = "facade_leaf_#{System.unique_integer([:positive])}"
      assert {:ok, _} = Trust.create_trust_profile(agent_id)
      assert {:ok, stored} = Trust.set_rule(agent_id, leaf, :auto)
      assert stored.rules[leaf] == :auto
    end

    @tag :security_regression
    test "security regression: glob prefix is not canonicalized to a namespace-root rule" do
      agent_id = "facade_glob_widen_#{System.unique_integer([:positive])}"
      assert {:ok, before} = Trust.create_trust_profile(agent_id)
      rules_before = before.rules

      assert {:error, {:unsafe_prefix, _reason}} =
               Trust.set_rule(agent_id, "arbor://action/coding/**", :auto)

      {:ok, profile} = Trust.get_trust_profile(agent_id)
      assert profile.rules == rules_before
      refute Map.has_key?(profile.rules, "arbor://action/coding")
      refute Map.has_key?(profile.rules, "arbor://action/coding/**")
    end
  end

  # ===========================================================================
  # Integration: Full trust lifecycle
  # ===========================================================================

  describe "full trust lifecycle" do
    test "create, record events, freeze, unfreeze" do
      # Step 1: Create profile
      {:ok, profile} = Trust.create_trust_profile("lifecycle_agent")
      assert profile.baseline == :ask
      refute profile.frozen

      # Step 2: Record events (no longer mutates counters)
      :ok = Trust.record_trust_event("lifecycle_agent", :action_success, %{})
      Process.sleep(50)

      {:ok, profile} = Trust.get_trust_profile("lifecycle_agent")
      refute profile.frozen

      # Step 3: Freeze
      :ok = Trust.freeze_trust("lifecycle_agent", :manual_review)
      {:ok, profile} = Trust.get_trust_profile("lifecycle_agent")
      assert profile.frozen

      # Step 4: Unfreeze
      :ok = Trust.unfreeze_trust("lifecycle_agent")
      {:ok, profile} = Trust.get_trust_profile("lifecycle_agent")
      refute profile.frozen
    end

    test "security violations no longer mutate the profile" do
      {:ok, _} = Trust.create_trust_profile("sec_lifecycle")

      # Recording a security violation no longer mutates the profile
      # (scoring feedback loop removed, tiers-retirement phase 3b; score/counter
      # fields removed in the post-tier cleanup).
      :ok = Trust.record_trust_event("sec_lifecycle", :security_violation, %{})
      Process.sleep(50)

      {:ok, profile} = Trust.get_trust_profile("sec_lifecycle")
      refute profile.frozen
      assert profile.baseline == :ask
    end
  end
end
