defmodule Arbor.Trust.AuthorityTest do
  use ExUnit.Case, async: true

  alias Arbor.Trust.Authority

  @discover_tools "arbor://agent/discover_tools"

  describe "new_profile/1" do
    test "creates profile with default (cautious) preset" do
      profile = Authority.new_profile("agent_123")
      assert profile.agent_id == "agent_123"
      assert profile.baseline == :ask
    end
  end

  describe "effective_mode/3" do
    test "returns baseline for unmatched URI" do
      profile = Authority.apply_preset(Authority.new_profile("agent_123"), :hands_off)
      assert Authority.effective_mode(profile, "arbor://unknown/thing") == :ask
    end

    test "returns specific rule for matched URI" do
      profile = Authority.apply_preset(Authority.new_profile("agent_123"), :hands_off)
      assert Authority.effective_mode(profile, "arbor://shell/exec") == :ask
    end

    test "security ceiling overrides user preference" do
      profile = Authority.apply_preset(Authority.new_profile("agent_123"), :full_trust)
      # full_trust baseline is :auto, but shell ceiling is :ask
      assert Authority.effective_mode(profile, "arbor://shell/exec") == :ask
    end

    test "longest prefix match wins" do
      # Start with a clean profile (no preset rules that might interfere)
      profile =
        %{Authority.new_profile("agent_123") | rules: %{}}
        |> Authority.set_rule("arbor://code", :ask)
        |> Authority.set_rule("arbor://code/read", :auto)

      assert Authority.effective_mode(profile, "arbor://code/read/file.ex") == :auto
      assert Authority.effective_mode(profile, "arbor://code/write/file.ex") == :ask
    end

    test "a direct resolver has no product infrastructure-auto default" do
      profile = %{Authority.new_profile("agent_123") | baseline: :ask, rules: %{}}

      assert Authority.effective_mode(profile, @discover_tools) == :ask
      assert Authority.explain(profile, @discover_tools).user_mode == :ask

      assert Authority.effective_mode(profile, @discover_tools, infrastructure_auto_prefixes: []) ==
               :ask

      opts = [infrastructure_auto_prefixes: [@discover_tools]]
      assert Authority.effective_mode(profile, @discover_tools, opts) == :auto
      assert Authority.explain(profile, @discover_tools, opts).user_mode == :auto

      # The prefix covers whole segments, so a sibling keeps the baseline.
      assert Authority.effective_mode(profile, @discover_tools <> "/next", opts) == :auto
      assert Authority.effective_mode(profile, @discover_tools <> "_next", opts) == :ask
    end

    test "an explicit profile rule still overrides a supplied infrastructure-auto prefix" do
      profile =
        %{Authority.new_profile("agent_123") | baseline: :ask, rules: %{}}
        |> Authority.set_rule(@discover_tools, :block)

      opts = [infrastructure_auto_prefixes: [@discover_tools]]
      assert Authority.effective_mode(profile, @discover_tools, opts) == :block
      assert Authority.explain(profile, @discover_tools, opts).effective_mode == :block
    end

    test "A1: proactive notify is allowed by default (cautious preset, no ceiling caps it)" do
      {_baseline, rules} = Authority.preset_rules(:cautious)
      # The preset grants notify allow-by-default (vs the :ask baseline).
      assert rules["arbor://comms/notify/session"] == :allow

      profile = %{Authority.new_profile("agent_a1") | rules: rules}
      # No security ceiling on comms/notify, so :allow survives most_restrictive.
      assert Authority.effective_mode(profile, "arbor://comms/notify/session") == :allow
    end
  end

  # Trust rules match by URI PREFIX, not glob. Authors naturally reach for a
  # trailing "/**" or "/*" (capabilities use it for path scope), but in a trust
  # rule that suffix is a literal that matches nothing real — the rule silently
  # never fires and the request falls to the baseline. Under a `block` baseline
  # that fails CLOSED (annoying); under an `allow` baseline a "/** block" rule
  # fails OPEN (a security hole). `canonical_trust_prefix/1` strips the trailing
  # glob at match time so the rule covers the subtree its author intended.
  # With the real store and security kernel: frozen_trust_security_regression_test.exs.
  describe "effective_mode/3 — frozen profiles" do
    setup do
      profile = Authority.apply_preset(Authority.new_profile("agent_frozen"), :full_trust)
      %{profile: profile, frozen: Authority.freeze(profile, :rapid_failures)}
    end

    test "what ran alone asks, and nothing gets looser", %{profile: profile, frozen: frozen} do
      frozen = Authority.set_rule(frozen, "arbor://net", :block)

      for {uri, before, now} <- [
            {"arbor://fs/read/notes", :auto, :ask},
            {"arbor://comms/send", :auto, :ask},
            {"arbor://shell/exec", :ask, :ask},
            {"arbor://net/http", :ask, :block}
          ] do
        assert {uri, Authority.effective_mode(profile, uri)} == {uri, before}
        assert {uri, Authority.effective_mode(frozen, uri)} == {uri, now}
        assert Authority.explain(frozen, uri).effective_mode == now
      end
    end

    test "the agent's own thinking and the host's infrastructure go on", %{frozen: frozen} do
      opts = [infrastructure_auto_prefixes: [@discover_tools]]

      for uri <- ["arbor://orchestrator/execute", "arbor://memory/write", @discover_tools],
          do: assert({uri, Authority.effective_mode(frozen, uri, opts)} == {uri, :auto})

      # A grant for all memory reaches that of other agents.
      for uri <- [@discover_tools, "arbor://memory/**", "arbor://memory/read/**"],
          do: assert({uri, Authority.effective_mode(frozen, uri)} == {uri, :ask})
    end

    test "only an explicit false is not frozen", %{profile: profile} do
      for {frozen, mode} <- [
            {false, :auto},
            {nil, :auto},
            {true, :ask},
            {"true", :ask},
            {0, :ask}
          ] do
        assert Authority.effective_mode(%{profile | frozen: frozen}, "arbor://fs/read") == mode
      end
    end

    test "a freeze survives the round trip through a store", %{frozen: frozen} do
      {:ok, loaded} =
        frozen
        |> Authority.for_persistence()
        |> Jason.encode!()
        |> Jason.decode!()
        |> Authority.from_persistence()

      assert Authority.effective_mode(loaded, "arbor://fs/read") == :ask
      assert Authority.explain(loaded, "arbor://fs/read").frozen_reason == "rapid_failures"
    end
  end

  # With the real store and security kernel: outside_content_security_regression_test.exs.
  describe "effective_mode/3 — after outside content" do
    @now ~U[2026-12-23 12:00:00Z]
    @alone [autonomous: true, now: @now]

    setup do
      profile =
        "agent_reader"
        |> Authority.new_profile()
        |> Map.merge(%{baseline: :ask, rules: %{"arbor://test" => :auto}})
        |> Authority.note_outside_content(DateTime.add(@now, -3600, :second))

      %{profile: profile}
    end

    test "what the agent chooses alone asks if the effect is a risky one", %{profile: profile} do
      for {effect_class, mode} <- [
            network_egress: :ask,
            process_spawn: :ask,
            financial: :ask,
            identity_mutating: :ask,
            read: :auto,
            local_write: :auto
          ] do
        opts = [effect_class: effect_class] ++ @alone
        assert {effect_class, mode_of(profile, opts)} == {effect_class, mode}
        assert Authority.explain(profile, "arbor://test/op", opts).effective_mode == mode
      end
    end

    test "the address says what an undeclared effect is", %{profile: profile} do
      profile = Authority.set_rule(profile, "arbor://agent", :auto)
      opts = [security_ceilings: %{}] ++ @alone

      assert Authority.effective_mode(profile, "arbor://agent/create", opts) == :ask
      assert Authority.effective_mode(profile, "arbor://agent/task/read", opts) == :auto
    end

    test "nothing gets looser", %{profile: profile} do
      profile = %{profile | rules: %{"arbor://test" => :block}}
      assert mode_of(profile, [effect_class: :network_egress] ++ @alone) == :block
    end

    test "it ends after 24 hours, and never applied to an agent that read nothing",
         %{profile: profile} do
      for {age_seconds, mode} <- [{0, :ask}, {86_399, :ask}, {86_400, :auto}, {-60, :ask}] do
        noted = Authority.note_outside_content(profile, DateTime.add(@now, -age_seconds, :second))

        assert {age_seconds, mode_of(noted, [effect_class: :financial] ++ @alone)} ==
                 {age_seconds, mode}
      end

      never = %{profile | outside_content_at: nil}
      assert mode_of(never, [effect_class: :financial] ++ @alone) == :auto
    end

    test "it is only about what the agent chooses alone", %{profile: profile} do
      for autonomous <- [[], [autonomous: false], [autonomous: nil]] do
        opts = [effect_class: :financial, now: @now] ++ autonomous
        assert {autonomous, mode_of(profile, opts)} == {autonomous, :auto}
      end
    end

    test "what stays at home is not asked about", %{profile: profile} do
      for {tier, mode} <- [
            on_host: :auto,
            on_premises: :auto,
            external_provider: :ask,
            external_peer: :ask,
            none: :ask,
            nonsense: :ask
          ] do
        opts = [effect_class: :network_egress, egress_tier: tier] ++ @alone
        assert {tier, mode_of(profile, opts)} == {tier, mode}
      end

      # That is about the network. A process at home is as risky as elsewhere.
      assert mode_of(profile, [effect_class: :process_spawn, egress_tier: :on_host] ++ @alone) ==
               :ask
    end

    test "the time survives the round trip through a store", %{profile: profile} do
      {:ok, loaded} =
        profile
        |> Authority.for_persistence()
        |> Jason.encode!()
        |> Jason.decode!()
        |> Authority.from_persistence()

      assert loaded.outside_content_at == profile.outside_content_at
    end

    test "a time that cannot be read counts as now", %{profile: profile} do
      for unreadable <- ["yesterday", 5, true] do
        opts = [effect_class: :financial] ++ @alone
        assert mode_of(%{profile | outside_content_at: unreadable}, opts) == :ask
      end
    end

    defp mode_of(profile, opts), do: Authority.effective_mode(profile, "arbor://test/op", opts)
  end

  describe "effective_mode/3 — trailing-glob canonicalization in trust rules" do
    test "regression: a '/**' allow rule under a :block baseline actually fires (was fail-closed)" do
      profile =
        %{
          Authority.new_profile("agent_glob_closed")
          | baseline: :block,
            rules: %{"arbor://fs/read/**" => :allow}
        }

      # Pre-fix, "/**" matched nothing so both fell through to the :block baseline.
      assert Authority.effective_mode(profile, "arbor://fs/read/anything") == :allow
      assert Authority.effective_mode(profile, "arbor://fs/read") == :allow
    end

    test "security regression: a '/** block' rule under an :allow baseline fails OPEN pre-fix" do
      # This is the dangerous case: the author wrote a rule to BLOCK writes under a
      # secret subtree, but the literal "/**" matched nothing, so the request fell
      # to the permissive :allow baseline — the secret path was writable. The fix
      # canonicalizes the prefix so the block rule actually covers the subtree.
      profile =
        %{
          Authority.new_profile("agent_glob_open")
          | baseline: :allow,
            rules: %{"arbor://fs/write/secret/**" => :block}
        }

      assert Authority.effective_mode(profile, "arbor://fs/write/secret/keys.txt") == :block
    end

    test "most-specific path rule wins (granular path trust: allow a project, ask for a subtree)" do
      profile =
        %{
          Authority.new_profile("agent_granular")
          | baseline: :block,
            rules: %{
              "arbor://code/read/my/project" => :allow,
              "arbor://code/read/my/project/subproject" => :ask
            }
        }

      # code/read is not ceiling-gated, so the ceiling does not interfere — this exercises most-specific-wins.
      assert Authority.effective_mode(profile, "arbor://code/read/my/project/x") == :allow

      assert Authority.effective_mode(profile, "arbor://code/read/my/project/subproject/x") ==
               :ask
    end

    test "on a canonical-length collision (bare vs '/**' for the same op) the most restrictive wins" do
      # Both keys canonicalize to the same prefix and length; the mode_index
      # tiebreak in resolve_prefix picks the fail-safe (more restrictive) mode.
      profile =
        %{
          Authority.new_profile("agent_collision")
          | baseline: :allow,
            rules: %{
              "arbor://fs/write/secret" => :allow,
              "arbor://fs/write/secret/**" => :block
            }
        }

      assert Authority.effective_mode(profile, "arbor://fs/write/secret/keys.txt") == :block
    end
  end

  describe "most_restrictive/1" do
    test "returns most restrictive mode" do
      assert Authority.most_restrictive([:auto, :allow, :ask]) == :ask
      assert Authority.most_restrictive([:auto, :block]) == :block
      assert Authority.most_restrictive([:auto, :auto]) == :auto
    end
  end

  describe "apply_preset/2" do
    test "explicitly resets baseline and merges preset rules" do
      profile = Authority.new_profile("agent_123")
      assert profile.baseline == :ask

      updated = Authority.apply_preset(profile, :hands_off)
      assert updated.baseline == :ask
      assert updated.rules["arbor://shell"] == :ask
    end

    test "preserves user-customized rules across preset application" do
      profile =
        "agent_123"
        |> Authority.new_profile()
        |> then(fn p ->
          # User customization: explicit allow on a URI not in any preset
          %{p | rules: Map.put(p.rules, "arbor://custom/private/api", :auto)}
        end)

      updated = Authority.apply_preset(profile, :hands_off)

      assert updated.rules["arbor://custom/private/api"] == :auto,
             "user customization should survive preset application"
    end
  end

  describe "freeze/unfreeze" do
    test "freeze sets frozen state" do
      profile = Authority.new_profile("agent_123")
      frozen = Authority.freeze(profile, :security_incident)
      assert frozen.frozen == true
      assert frozen.frozen_reason == :security_incident
    end

    test "unfreeze clears frozen state" do
      profile = Authority.new_profile("agent_123") |> Authority.freeze(:test)
      unfrozen = Authority.unfreeze(profile)
      assert unfrozen.frozen == false
      assert unfrozen.frozen_reason == nil
    end
  end

  describe "explain/3" do
    test "returns resolution chain" do
      profile = Authority.apply_preset(Authority.new_profile("agent_123"), :hands_off)
      explanation = Authority.explain(profile, "arbor://shell/exec")

      assert explanation.effective_mode == :ask
      assert explanation.user_mode == :ask
      assert explanation.ceiling_mode == :ask
      assert explanation.baseline == :ask
    end

    test "reports the rule that wins a canonical bare/glob collision" do
      uri = "arbor://fs/read/private/file"

      profile = %{
        Authority.new_profile("agent_explain_collision")
        | baseline: :ask,
          rules: %{
            "arbor://fs/read/private" => :block,
            "arbor://fs/read/private/**" => :auto
          }
      }

      assert Authority.effective_mode(profile, uri, security_ceilings: %{}) == :block
      explanation = Authority.explain(profile, uri, security_ceilings: %{})
      assert explanation.user_mode == :block
      assert explanation.effective_mode == :block
      assert explanation.matching_rule == {"arbor://fs/read/private", :block}
    end
  end

  describe "for_persistence/1 + from_persistence/1 round-trip" do
    test "round-trips a fresh profile preserving all material fields" do
      original = Authority.new_profile("agent_round_trip")

      serialized = Authority.for_persistence(original)
      assert is_map(serialized)
      # DateTime fields are ISO8601 strings in the serialized form
      assert is_binary(serialized.created_at)
      assert is_binary(serialized.updated_at)

      {:ok, restored} = Authority.from_persistence(serialized)

      assert restored.agent_id == original.agent_id
      assert restored.baseline == original.baseline
      assert restored.rules == original.rules
      assert %DateTime{} = restored.created_at
      assert %DateTime{} = restored.updated_at
    end

    test "round-trips a profile with custom rules" do
      original =
        "agent_custom"
        |> Authority.new_profile()
        |> then(fn p ->
          %{p | rules: Map.put(p.rules, "arbor://custom/api", :auto)}
        end)

      serialized = Authority.for_persistence(original)
      {:ok, restored} = Authority.from_persistence(serialized)

      assert restored.rules["arbor://custom/api"] == :auto
    end

    @tag spec: "TRUST-10"
    test "from_persistence accepts string-keyed maps (e.g. JSONB roundtrip)" do
      original = Authority.new_profile("agent_string_keyed")
      serialized = Authority.for_persistence(original)

      string_keyed =
        for {k, v} <- serialized, into: %{} do
          {to_string(k), v}
        end

      {:ok, restored} = Authority.from_persistence(string_keyed)
      assert restored.agent_id == "agent_string_keyed"
      assert restored.baseline == original.baseline
    end

    @tag spec: "TRUST-4,TRUST-10"
    test "from_persistence coerces invalid rule modes to :ask (safe default)" do
      data = %{
        agent_id: "agent_bad_mode",
        rules: %{"arbor://something" => "garbage_mode"}
      }

      {:ok, profile} = Authority.from_persistence(data)
      assert profile.rules["arbor://something"] == :ask
    end

    test "from_persistence rejects data without an agent_id" do
      assert {:error, :invalid_data} = Authority.from_persistence(%{})
      assert {:error, :invalid_data} = Authority.from_persistence(nil)
    end
  end

  describe "set_rule/3 — glob canonicalization (A3b, trust-rule-glob-footgun)" do
    import ExUnit.CaptureLog

    test "a /** rule is canonicalized to the bare prefix and warns loudly" do
      profile = Authority.new_profile("agent_a3b")

      {p, log} =
        with_log(fn -> Authority.set_rule(profile, "arbor://fs/read/**", :allow) end)

      # Stored under the bare prefix the matcher uses — NOT the dead glob literal.
      assert p.rules["arbor://fs/read"] == :allow
      refute Map.has_key?(p.rules, "arbor://fs/read/**")
      assert log =~ "glob"
    end

    test "a bare rule is stored unchanged with no warning" do
      profile = Authority.new_profile("agent_a3b")

      {p, log} = with_log(fn -> Authority.set_rule(profile, "arbor://fs/read", :allow) end)

      assert p.rules["arbor://fs/read"] == :allow
      refute log =~ "glob"
    end
  end
end
