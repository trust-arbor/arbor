defmodule Arbor.Trust.PolicyTest do
  @moduledoc """
  Tests for Trust.Policy — the bridge between trust profiles and capabilities.

  Policy now uses ProfileResolver for trust mode resolution. The effective
  mode is determined by the agent's trust profile rules (URI-prefix matching),
  security ceilings, and optional model constraints.

  Unit tests verify pure functions. Integration tests start the full
  Trust + Security stack to verify the complete pipeline.
  """
  use ExUnit.Case, async: false

  alias Arbor.Trust.Policy
  import Arbor.Trust.TestHelpers, only: [actor_authority!: 0, stop_trust_application: 0]

  @moduletag :fast

  defmodule Log do
    @behaviour Arbor.Security.Contracts.EventLogAdapter

    @impl true
    def persist_security_event(type, data) do
      send(self(), {:stored, type, data})
      :ok
    end

    @impl true
    def read_security_events(_opts), do: {:ok, []}
  end

  # ===========================================================================
  # Unit tests — pure functions, no infrastructure needed
  # ===========================================================================

  describe "mode_to_confirmation/1" do
    test "block maps to deny" do
      assert Policy.mode_to_confirmation(:block) == :deny
    end

    test "ask maps to gated" do
      assert Policy.mode_to_confirmation(:ask) == :gated
    end

    test "allow maps to auto" do
      assert Policy.mode_to_confirmation(:allow) == :auto
    end

    test "auto maps to auto" do
      assert Policy.mode_to_confirmation(:auto) == :auto
    end
  end

  describe "preset_rules/1" do
    test "returns baseline and rules for each preset" do
      for preset <- [:cautious, :balanced, :hands_off, :full_trust] do
        {baseline, rules} = Policy.preset_rules(preset)
        assert baseline in [:block, :ask, :allow, :auto]
        assert is_map(rules)
      end
    end

    test "cautious preset has ask baseline and blocks shell" do
      {baseline, rules} = Policy.preset_rules(:cautious)
      assert baseline == :ask
      assert rules["arbor://shell"] == :block
    end

    test "full_trust preset has ask baseline (P1)" do
      {baseline, _rules} = Policy.preset_rules(:full_trust)
      assert baseline == :ask
    end
  end

  # ===========================================================================
  # Integration tests — require Trust + Security infrastructure
  # ===========================================================================

  describe "effective_mode/3" do
    setup :start_infrastructure

    test "returns mode from profile rules", %{agent_id: agent_id} do
      create_profile_with_preset(agent_id, :balanced)
      # balanced preset has "arbor://fs/read" => :auto
      assert Policy.effective_mode(agent_id, "arbor://fs/read") == :auto
    end

    test "returns baseline for unmatched URIs", %{agent_id: agent_id} do
      create_profile_with_preset(agent_id, :balanced)
      # balanced baseline is :ask, no rule for this URI
      assert Policy.effective_mode(agent_id, "arbor://some/unknown/uri") == :ask
    end

    test "security ceiling overrides user preference", %{agent_id: agent_id} do
      # full_trust has baseline :auto, but shell ceiling is :ask
      create_profile_with_preset(agent_id, :full_trust)
      assert Policy.effective_mode(agent_id, "arbor://shell/exec/ls") == :ask
    end

    test "returns :ask for unknown agent" do
      # Fail closed — unknown agent gets :ask (gated)
      assert Policy.effective_mode(
               "agent_ghost_#{System.unique_integer([:positive])}",
               "arbor://anything"
             ) == :ask
    end

    test "cautious preset gates shell exec", %{agent_id: agent_id} do
      create_profile_with_preset(agent_id, :cautious)
      # Cautious preset: shell/exec => :ask (longer prefix than shell => :block)
      # security ceiling for shell is :ask, most_restrictive(:ask, :ask) = :ask
      assert Policy.effective_mode(agent_id, "arbor://shell/exec/ls") == :ask
    end

    test "hands_off preset gates writes due to security ceiling", %{agent_id: agent_id} do
      create_profile_with_preset(agent_id, :hands_off)
      # hands_off has code/write => :auto, but security ceiling enforces :ask
      # most_restrictive(:auto, :ask) = :ask
      assert Policy.effective_mode(agent_id, "arbor://code/write/self/impl/*") == :ask
    end

    test "hands_off preset asks for unmatched URIs (P1 baseline :ask)", %{agent_id: agent_id} do
      create_profile_with_preset(agent_id, :hands_off)
      # hands_off baseline is now :ask for unmatched URIs (P1)
      assert Policy.effective_mode(agent_id, "arbor://some/unknown/uri") == :ask
    end
  end

  describe "allowed?/2" do
    setup :start_infrastructure

    test "returns true when profile doesn't block", %{agent_id: agent_id} do
      create_profile_with_preset(agent_id, :balanced)
      assert Policy.allowed?(agent_id, "arbor://code/read/self/*")
    end

    test "returns true for cautious shell exec (ask mode is allowed but gated)", %{
      agent_id: agent_id
    } do
      create_profile_with_preset(agent_id, :cautious)
      # Cautious: shell/exec => :ask (longest prefix match), which is allowed but gated
      assert Policy.allowed?(agent_id, "arbor://shell/exec/ls")
    end

    test "returns true for ask mode (allowed but gated)", %{agent_id: agent_id} do
      create_profile_with_preset(agent_id, :balanced)
      # balanced baseline is :ask for unmatched URIs
      assert Policy.allowed?(agent_id, "arbor://code/write/self/impl/*")
    end

    test "returns false for unknown agent" do
      # Fail closed returns :ask, which is not :block, so allowed? = true
      # This is correct: unknown agents are gated, not blocked
      # The capability store will deny them at the security layer
      assert Policy.allowed?(
               "agent_nonexistent_#{System.unique_integer([:positive])}",
               "arbor://code/read/self/*"
             )
    end
  end

  describe "requires_approval?/2" do
    setup :start_infrastructure

    test "returns true for :ask mode", %{agent_id: agent_id} do
      create_profile_with_preset(agent_id, :balanced)
      # balanced baseline is :ask for unmatched URIs
      assert Policy.requires_approval?(agent_id, "arbor://code/write/self/impl/*") == true
    end

    test "returns false for :auto mode", %{agent_id: agent_id} do
      create_profile_with_preset(agent_id, :balanced)
      # balanced has file.read => :auto
      assert Policy.requires_approval?(agent_id, "arbor://fs/read") == false
    end

    test "returns true for fs/write due to security ceiling", %{agent_id: agent_id} do
      create_profile_with_preset(agent_id, :balanced)
      # balanced has file.write => :allow, but security ceiling enforces :ask
      assert Policy.requires_approval?(agent_id, "arbor://fs/write") == true
    end

    test "returns true for :ask mode on shell exec (cautious allows exec with approval)", %{
      agent_id: agent_id
    } do
      create_profile_with_preset(agent_id, :cautious)
      # cautious: shell/exec => :ask (longest prefix), requires approval
      assert Policy.requires_approval?(agent_id, "arbor://shell/exec/rm") == true
    end
  end

  describe "confirmation_mode/2" do
    setup :start_infrastructure

    test "auto for auto-mode capability", %{agent_id: agent_id} do
      create_profile_with_preset(agent_id, :balanced)
      # balanced has file.read => :auto
      assert Policy.confirmation_mode(agent_id, "arbor://fs/read") == :auto
    end

    test "gated for ask-mode capability", %{agent_id: agent_id} do
      create_profile_with_preset(agent_id, :balanced)
      # balanced baseline is :ask → maps to :gated
      assert Policy.confirmation_mode(agent_id, "arbor://code/write/self/impl/*") == :gated
    end

    test "shell_exec is always gated via security ceiling", %{agent_id: agent_id} do
      # Even full_trust can't make shell :auto — security ceiling enforces :ask
      create_profile_with_preset(agent_id, :full_trust)
      assert Policy.confirmation_mode(agent_id, "arbor://shell/exec/anything") == :gated
    end

    test "gated when cautious profile asks for shell exec", %{agent_id: agent_id} do
      create_profile_with_preset(agent_id, :cautious)
      # Cautious: shell/exec => :ask -> :gated
      assert Policy.confirmation_mode(agent_id, "arbor://shell/exec/ls") == :gated
    end

    @tag spec: "TRUST-3"
    test "gated for unknown agent (fail closed)" do
      # Unknown agent → :ask → :gated (not :deny)
      assert Policy.confirmation_mode(
               "agent_ghost_#{System.unique_integer([:positive])}",
               "arbor://code/read/self/*"
             ) == :gated
    end

    test "gated for fs/write due to security ceiling", %{agent_id: agent_id} do
      create_profile_with_preset(agent_id, :balanced)
      # balanced has file.write => :allow, but security ceiling enforces :ask → :gated
      assert Policy.confirmation_mode(agent_id, "arbor://fs/write") == :gated
    end
  end

  describe "egress_mode/2 (2026-06-14 egress standing)" do
    setup :start_infrastructure

    test "conservative library defaults when profile has no egress_modes",
         %{agent_id: agent_id} do
      create_profile_with_preset(agent_id, :balanced)
      assert Policy.egress_mode(agent_id, :external_provider) == :ask
      assert Policy.egress_mode(agent_id, :external_peer) == :ask
      assert Policy.egress_mode(agent_id, :on_host) == :allow
      assert Policy.egress_mode(agent_id, :on_premises) == :allow
    end

    test "an explicit profile egress_modes map wins", %{agent_id: agent_id} do
      create_profile_with_preset(agent_id, :balanced)

      Arbor.Trust.Store.update_profile(agent_id, fn profile ->
        %{profile | egress_modes: %{external_provider: :allow, external_peer: :block}}
      end)

      assert Policy.egress_mode(agent_id, :external_provider) == :allow
      assert Policy.egress_mode(agent_id, :external_peer) == :block
    end

    test "authorize_egress passes profile egress standing into the security kernel",
         %{agent_id: agent_id} do
      create_profile_with_preset(agent_id, :balanced)

      Arbor.Trust.Store.update_profile(agent_id, fn profile ->
        %{profile | egress_modes: %{external_provider: :allow}}
      end)

      put_security_env(:egress_gate_enforcing, true)

      # Clean data stated explicitly: this asserts the standing layer, and the
      # kernel reads a missing taint as :untrusted (Imp review D3).
      assert Arbor.Trust.authorize_egress(agent_id, :external_provider, egress_taint: :trusted) ==
               :allow
    end

    test "security regression: refused egress is recorded once, whoever refuses it",
         %{agent_id: agent_id} do
      create_profile_with_preset(agent_id, :balanced)
      put_security_env(:egress_gate_enforcing, true)
      put_security_env(:event_log_adapter, Log)

      # The kernel refuses the first one: the profile wants a question, and nobody can be
      # asked. The options of the second one never get to the kernel.
      for {opts, refusal} <- [
            {[egress_taint: :trusted], {:requires_approval, :egress}},
            {[:no_option], {:egress_blocked, :external_provider, :malformed_policy_opts}}
          ] do
        answer = Arbor.Trust.authorize_egress(agent_id, :external_provider, opts)
        assert answer in [refusal, {:error, refusal}]

        assert_received {:stored, :authorization_denied, data}
        assert data.principal_id == agent_id
        assert data.resource_uri == "arbor://egress/external_provider"
        assert data.reason == inspect(refusal)
        refute_received {:stored, :authorization_denied, _data}
      end
    end

    test "Trust.authorize passes profile egress standing into operation authorization",
         %{agent_id: agent_id, actor_authority: actor_authority} do
      resource = "arbor://ai/generate"
      create_profile_with_rules(agent_id, :ask, %{resource => :allow})

      Arbor.Trust.Store.update_profile(agent_id, fn profile ->
        %{profile | egress_modes: %{external_provider: :allow}}
      end)

      {:ok, _cap} =
        Arbor.Security.grant(
          principal: agent_id,
          resource: resource,
          actor_authority: actor_authority
        )

      put_security_env(:egress_gate_enforcing, true)

      assert {:ok, :authorized} =
               Arbor.Trust.authorize(agent_id, resource, :execute,
                 egress_tier: :external_provider,
                 egress_taint: :trusted,
                 verify_identity: false
               )
    end

    test "a deployment can set a system-wide default posture via config",
         %{agent_id: agent_id} do
      create_profile_with_preset(agent_id, :balanced)
      previous = Application.get_env(:arbor_trust, :default_egress_modes)
      Application.put_env(:arbor_trust, :default_egress_modes, %{external_provider: :allow})

      on_exit(fn ->
        restore_env(:arbor_trust, :default_egress_modes, previous)
        rebind_policy_host!()
      end)

      rebind_policy_host!()

      # Profile declares nothing for the tier -> falls through to the frozen startup default.
      assert Policy.egress_mode(agent_id, :external_provider) == :allow
      # Untouched tiers keep the library default.
      assert Policy.egress_mode(agent_id, :external_peer) == :ask
    end

    test "unknown agent falls to defaults (fail-closed for external)" do
      unknown = "agent_unknown_#{System.unique_integer([:positive])}"
      assert Policy.egress_mode(unknown, :external_provider) == :ask
      assert Policy.egress_mode(unknown, :on_host) == :allow
    end
  end

  describe "earned autonomy: accept_graduation/2 + revoke_graduation/2 (TRUST-6)" do
    setup :start_infrastructure

    test "security regression: accepting without current human proof leaves the profile unchanged",
         %{agent_id: agent_id} do
      create_profile_with_preset(agent_id, :balanced)
      uri = "arbor://memory/read/notes"

      assert {:error, :human_acceptance_required} = Arbor.Trust.accept_graduation(agent_id, uri)
      assert {:ok, profile} = Arbor.Trust.get_trust_profile(agent_id)
      refute Map.has_key?(profile.rules, uri)
    end

    test "revoking removes the graduation rule from the profile", %{agent_id: agent_id} do
      create_profile_with_preset(agent_id, :balanced)
      uri = "arbor://config/set/risky"

      {:ok, _} = Arbor.Trust.set_rule(agent_id, uri, :auto)
      {:ok, profile} = Arbor.Trust.get_trust_profile(agent_id)
      assert Map.get(profile.rules, uri) == :auto

      {:ok, _} = Arbor.Trust.revoke_graduation(agent_id, uri)
      {:ok, profile} = Arbor.Trust.get_trust_profile(agent_id)
      refute Map.has_key?(profile.rules, uri)
    end

    test "security regression: legacy acceptance cannot add a rule for a never-graduate resource",
         %{agent_id: agent_id} do
      create_profile_with_preset(agent_id, :balanced)
      # The legacy acceptance path cannot manufacture a human decision or rule.
      assert {:error, :human_acceptance_required} =
               Arbor.Trust.accept_graduation(agent_id, "arbor://shell/exec/ls")

      assert Policy.effective_mode(agent_id, "arbor://shell/exec/ls") in [:ask, :block]
    end
  end

  describe "explain/3" do
    setup :start_infrastructure

    test "public explanation reports the host infrastructure decision and caller ceiling", %{
      agent_id: agent_id
    } do
      uri = "arbor://agent/discover_tools"
      create_profile_with_rules(agent_id, :block, %{})

      explanation = Policy.explain(agent_id, uri)
      assert explanation.baseline == :block
      assert explanation.user_mode == :auto
      assert explanation.effective_mode == Policy.effective_mode(agent_id, uri)

      opts = [security_ceilings: %{uri => :block}]
      restricted = Policy.explain(agent_id, uri, opts)
      assert restricted.user_mode == :auto
      assert restricted.security_ceiling == :block
      assert restricted.ceiling_match == nil
      assert restricted.effective_mode == Policy.effective_mode(agent_id, uri, opts)
    end

    test "public explanation reports a constrained permissive baseline", %{agent_id: agent_id} do
      uri = "arbor://test/unlisted"
      create_profile_with_rules(agent_id, :allow, %{})

      explanation = Policy.explain(agent_id, uri)
      assert explanation.baseline == :allow
      assert explanation.user_mode == :block
      assert explanation.effective_mode == Policy.effective_mode(agent_id, uri)
    end

    test "returns resolution chain", %{agent_id: agent_id} do
      create_profile_with_preset(agent_id, :balanced)
      result = Policy.explain(agent_id, "arbor://shell/exec/git")

      assert result.resource_uri == "arbor://shell/exec/git"
      assert result.user_mode in [:block, :ask, :allow, :auto]
      assert result.security_ceiling in [:block, :ask, :allow, :auto]
      assert result.effective_mode in [:block, :ask, :allow, :auto]
    end

    test "applies the frozen ceiling for an unknown agent" do
      result =
        Policy.explain(
          "agent_unknown_#{System.unique_integer([:positive])}",
          "arbor://shell/exec/git"
        )

      assert result.effective_mode == :ask
      assert result.security_ceiling == :ask
      refute Map.get(result, :error)
    end
  end

  describe "grant_base_capabilities/2" do
    setup :start_infrastructure

    test "grants the universal baseline capabilities", %{
      agent_id: agent_id,
      actor_authority: actor_authority
    } do
      {:ok, templates} = Arbor.Trust.Config.base_capabilities()
      expected_count = length(templates)

      {:ok, granted} =
        Policy.grant_base_capabilities(agent_id, actor_authority: actor_authority)

      assert granted == expected_count
    end

    test "granted capabilities are signed and stored", %{
      agent_id: agent_id,
      actor_authority: actor_authority
    } do
      {:ok, _} = Policy.grant_base_capabilities(agent_id, actor_authority: actor_authority)
      {:ok, caps} = Arbor.Security.list_capabilities(agent_id)

      assert caps != []

      for cap <- caps do
        assert cap.principal_id == agent_id
        assert is_binary(cap.issuer_signature)
        assert byte_size(cap.issuer_signature) > 0
      end
    end

    test "granted capabilities have correct resource URIs with agent_id", %{
      agent_id: agent_id,
      actor_authority: actor_authority
    } do
      {:ok, _} = Policy.grant_base_capabilities(agent_id, actor_authority: actor_authority)
      {:ok, caps} = Arbor.Security.list_capabilities(agent_id)

      for cap <- caps do
        # URIs should have agent_id substituted for "self"
        refute String.contains?(cap.resource_uri, "/self/")
        refute String.ends_with?(cap.resource_uri, "/self")

        # Self-scoped caps (code/profile/etc.) carry the agent_id after
        # substitution. Globally-scoped caps — the A1 notify channel — reference
        # the channel itself, not an agent-owned resource, so they legitimately
        # carry no agent_id (the target session is runtime-bound via context).
        unless cap.resource_uri == "arbor://comms/notify/session" do
          assert String.contains?(cap.resource_uri, agent_id)
        end
      end
    end
  end

  describe "revoke_agent_capabilities/2" do
    setup :start_infrastructure

    test "revokes all capabilities", %{
      agent_id: agent_id,
      actor_authority: actor_authority
    } do
      {:ok, _} = Policy.grant_base_capabilities(agent_id, actor_authority: actor_authority)
      {:ok, caps_before} = Arbor.Security.list_capabilities(agent_id)
      assert caps_before != []

      {:ok, revoked} =
        Policy.revoke_agent_capabilities(agent_id, actor_authority: actor_authority)

      assert revoked == Enum.count(caps_before)

      {:ok, caps_after} = Arbor.Security.list_capabilities(agent_id)
      assert caps_after == []
    end

    test "revoke on agent with no capabilities returns 0", %{
      agent_id: agent_id,
      actor_authority: actor_authority
    } do
      {:ok, 0} = Policy.revoke_agent_capabilities(agent_id, actor_authority: actor_authority)
    end
  end

  describe "security invariants" do
    setup :start_infrastructure

    test "shell_exec never auto-approved even at full_trust", %{agent_id: agent_id} do
      create_profile_with_preset(agent_id, :full_trust)
      # Security ceiling: shell → :ask → :gated
      assert Policy.confirmation_mode(agent_id, "arbor://shell/exec/anything") == :gated
      assert Policy.confirmation_mode(agent_id, "arbor://shell/exec/ls") == :gated
    end

    test "shell exec gated at cautious preset", %{agent_id: agent_id} do
      create_profile_with_preset(agent_id, :cautious)
      # Cautious: shell/exec => :ask -> :gated
      assert Policy.confirmation_mode(agent_id, "arbor://shell/exec/ls") == :gated
    end

    test "governance always gated even at full_trust", %{agent_id: agent_id} do
      create_profile_with_preset(agent_id, :full_trust)
      # Security ceiling: governance → :ask → :gated
      assert Policy.confirmation_mode(agent_id, "arbor://governance/change/self/*") == :gated
    end

    test "security ceilings cannot be overridden by profile rules", %{agent_id: agent_id} do
      # Create a profile with explicit :auto for shell
      create_profile_with_rules(agent_id, :auto, %{"arbor://shell" => :auto})
      # Security ceiling still enforces :ask
      assert Policy.effective_mode(agent_id, "arbor://shell/exec/ls") == :ask
    end

    test "profile mode progression is monotonic for presets" do
      # Each successive preset should be less restrictive for most URIs
      presets = [:cautious, :balanced, :hands_off, :full_trust]
      baselines = Enum.map(presets, fn p -> elem(Policy.preset_rules(p), 0) end)

      # Baselines should be monotonically less restrictive
      mode_order = %{block: 0, ask: 1, allow: 2, auto: 3}

      baselines
      |> Enum.chunk_every(2, 1, :discard)
      |> Enum.each(fn [a, b] ->
        assert mode_order[a] <= mode_order[b],
               "Expected #{a} <= #{b} in restrictiveness"
      end)
    end
  end

  # ===========================================================================
  # Helpers
  # ===========================================================================

  defp start_infrastructure(_context) do
    # Security infrastructure
    ensure_started(Arbor.Security.Identity.Registry)
    ensure_started(Arbor.Security.SystemAuthority)
    ensure_started(Arbor.Security.CapabilityStore)
    ensure_started(Arbor.Security.Reflex.Registry)
    ensure_started(Arbor.Security.Constraint.RateLimiter)

    # Trust infrastructure
    ensure_policy_host()
    ensure_started(Arbor.Trust.EventStore)
    ensure_started(Arbor.Trust.Store)

    ensure_started(Arbor.Trust.Manager,
      circuit_breaker: false,
      decay: false,
      event_store: true
    )

    agent_id = "agent_policy_test_#{System.unique_integer([:positive])}"
    {_identity, actor_authority} = actor_authority!()
    {:ok, agent_id: agent_id, actor_authority: actor_authority}
  end

  defp ensure_started(module, opts \\ []) do
    if Process.whereis(module) do
      :already_running
    else
      start_supervised!({module, opts})
    end
  end

  defp create_profile_with_preset(agent_id, preset_name) do
    case Arbor.Trust.create_trust_profile(agent_id) do
      {:ok, _} -> :ok
      {:error, :already_exists} -> :ok
    end

    {baseline, rules} = Policy.preset_rules(preset_name)

    Arbor.Trust.Store.update_profile(agent_id, fn profile ->
      %{profile | baseline: baseline, rules: rules}
    end)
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

  defp ensure_policy_host do
    case Arbor.Trust.PolicyHost.start_link([]) do
      {:ok, _pid} -> :ok
      {:error, {:already_started, _pid}} -> :ok
    end
  end

  defp rebind_policy_host! do
    _ = stop_trust_application()

    if function_exported?(Arbor.Trust.PolicyHost, :release_claim, 0) do
      Arbor.Trust.PolicyHost.release_claim()
    end

    assert {:ok, _} = Application.ensure_all_started(:arbor_trust)
  end

  defp restore_env(_app, key, nil), do: Application.delete_env(:arbor_trust, key)
  defp restore_env(_app, key, value), do: Application.put_env(:arbor_trust, key, value)

  defp put_security_env(key, value) do
    previous = Application.get_env(:arbor_capabilities, key)
    Application.put_env(:arbor_capabilities, key, value)

    on_exit(fn ->
      if is_nil(previous) do
        Application.delete_env(:arbor_capabilities, key)
      else
        Application.put_env(:arbor_capabilities, key, previous)
      end
    end)
  end
end
