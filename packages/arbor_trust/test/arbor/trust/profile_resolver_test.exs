defmodule Arbor.Trust.ProfileResolverTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  import StreamData

  alias Arbor.Trust.ProfileResolver

  @moduletag :fast

  describe "resolve_prefix/3" do
    @tag spec: "TRUST-5"
    test "returns baseline when no rules match" do
      rules = %{"arbor://shell" => :block}
      assert ProfileResolver.resolve_prefix(rules, "arbor://memory/read", :auto) == :auto
    end

    test "matches exact prefix" do
      rules = %{"arbor://shell" => :block}
      assert ProfileResolver.resolve_prefix(rules, "arbor://shell", :auto) == :block
    end

    test "does not match sibling URI text that shares the prefix" do
      rules = %{"arbor://shell" => :block}

      assert ProfileResolver.resolve_prefix(rules, "arbor://shellEVIL/exec", :auto) == :auto
    end

    test "matches child paths only at slash segment boundaries" do
      rules = %{"arbor://shell" => :ask}

      assert ProfileResolver.resolve_prefix(rules, "arbor://shell/exec/git", :auto) == :ask
      assert ProfileResolver.resolve_prefix(rules, "arbor://shell", :auto) == :ask
    end

    @tag spec: "TRUST-5"
    test "matches longest prefix" do
      rules = %{
        "arbor://shell" => :block,
        "arbor://shell/exec/git" => :ask
      }

      assert ProfileResolver.resolve_prefix(rules, "arbor://shell/exec/git", :auto) == :ask
      assert ProfileResolver.resolve_prefix(rules, "arbor://shell/exec/rm", :auto) == :block
    end

    test "returns baseline for empty rules" do
      assert ProfileResolver.resolve_prefix(%{}, "arbor://anything", :allow) == :allow
    end

    test "prefix match is greedy (matches child paths)" do
      rules = %{"arbor://shell" => :ask}
      assert ProfileResolver.resolve_prefix(rules, "arbor://shell/exec/git/status", :auto) == :ask
    end

    property "security regression: prefix rules never bleed into sibling URI segments" do
      check all(
              prefix_segments <- list_of(uri_segment(), min_length: 1, max_length: 4),
              sibling_suffix <- uri_segment(),
              child_segments <- list_of(uri_segment(), min_length: 1, max_length: 3)
            ) do
        prefix = "arbor://" <> Enum.join(prefix_segments, "/")
        sibling_uri = prefix <> sibling_suffix <> "/" <> Enum.join(child_segments, "/")

        assert ProfileResolver.resolve_prefix(%{prefix => :block}, sibling_uri, :auto) == :auto
      end
    end
  end

  describe "most_restrictive/1" do
    test "block beats everything" do
      assert ProfileResolver.most_restrictive([:auto, :allow, :ask, :block]) == :block
    end

    test "ask beats allow and auto" do
      assert ProfileResolver.most_restrictive([:auto, :allow, :ask]) == :ask
    end

    test "allow beats auto" do
      assert ProfileResolver.most_restrictive([:auto, :allow]) == :allow
    end

    test "auto alone returns auto" do
      assert ProfileResolver.most_restrictive([:auto, :auto]) == :auto
    end

    test "ignores nil values" do
      assert ProfileResolver.most_restrictive([:auto, nil, :allow, nil]) == :allow
    end

    test "all nil returns :ask as default" do
      assert ProfileResolver.most_restrictive([nil, nil]) == :ask
    end

    test "empty list returns :ask as default" do
      assert ProfileResolver.most_restrictive([]) == :ask
    end
  end

  describe "at_least_as_restrictive?/2" do
    test "block is at least as restrictive as anything" do
      assert ProfileResolver.at_least_as_restrictive?(:block, :block)
      assert ProfileResolver.at_least_as_restrictive?(:block, :ask)
      assert ProfileResolver.at_least_as_restrictive?(:block, :allow)
      assert ProfileResolver.at_least_as_restrictive?(:block, :auto)
    end

    test "auto is only as restrictive as auto" do
      assert ProfileResolver.at_least_as_restrictive?(:auto, :auto)
      refute ProfileResolver.at_least_as_restrictive?(:auto, :allow)
      refute ProfileResolver.at_least_as_restrictive?(:auto, :ask)
      refute ProfileResolver.at_least_as_restrictive?(:auto, :block)
    end

    test "ask is at least as restrictive as ask, allow, auto" do
      assert ProfileResolver.at_least_as_restrictive?(:ask, :ask)
      assert ProfileResolver.at_least_as_restrictive?(:ask, :allow)
      assert ProfileResolver.at_least_as_restrictive?(:ask, :auto)
      refute ProfileResolver.at_least_as_restrictive?(:ask, :block)
    end
  end

  describe "effective_mode/3" do
    test "uses baseline when no rules match" do
      profile = %{rules: %{}, baseline: :ask}
      assert ProfileResolver.effective_mode(profile, "arbor://shell/exec/git") == :ask
    end

    test "user preference is used when no ceiling applies" do
      profile = %{rules: %{"arbor://memory" => :auto}, baseline: :ask}

      assert ProfileResolver.effective_mode(profile, "arbor://memory/read",
               security_ceilings: %{}
             ) == :auto
    end

    test "security ceiling caps user preference" do
      profile = %{rules: %{"arbor://shell" => :auto}, baseline: :auto}

      # Default ceilings: shell => :ask
      assert ProfileResolver.effective_mode(profile, "arbor://shell/exec/git") == :ask
    end

    test "custom security ceilings override defaults" do
      profile = %{rules: %{"arbor://shell" => :auto}, baseline: :auto}

      assert ProfileResolver.effective_mode(profile, "arbor://shell/exec/git",
               security_ceilings: %{"arbor://shell" => :block}
             ) == :block
    end

    test "user rules and security ceilings do not match sibling URI text" do
      profile = %{rules: %{"arbor://shell" => :block}, baseline: :ask}

      assert ProfileResolver.effective_mode(profile, "arbor://shellEVIL/exec",
               security_ceilings: %{"arbor://shell" => :ask}
             ) == :ask
    end

    test "model constraint applies when model_class provided" do
      profile = %{
        rules: %{"arbor://shell/exec/git" => :allow},
        baseline: :ask,
        model_constraints: %{{:frontier_cloud, "arbor://shell"} => :ask}
      }

      # Without model_class, model constraint doesn't apply
      result_no_model =
        ProfileResolver.effective_mode(profile, "arbor://shell/exec/git", security_ceilings: %{})

      assert result_no_model == :allow

      # With model_class, constraint applies
      result_with_model =
        ProfileResolver.effective_mode(profile, "arbor://shell/exec/git",
          security_ceilings: %{},
          model_class: :frontier_cloud
        )

      assert result_with_model == :ask
    end

    test "model constraints do not match sibling URI text" do
      profile = %{
        rules: %{},
        baseline: :ask,
        model_constraints: %{{:frontier_cloud, "arbor://shell"} => :block}
      }

      assert ProfileResolver.effective_mode(profile, "arbor://shellEVIL/exec",
               security_ceilings: %{},
               model_class: :frontier_cloud
             ) == :ask
    end

    @tag spec: "TRUST-1"
    test "most restrictive of all three layers wins" do
      profile = %{
        rules: %{"arbor://shell" => :allow},
        baseline: :auto,
        model_constraints: %{{:local, "arbor://shell"} => :block}
      }

      assert ProfileResolver.effective_mode(profile, "arbor://shell/exec/git",
               security_ceilings: %{"arbor://shell" => :ask},
               model_class: :local
             ) == :block
    end

    @tag spec: "TRUST-15"
    test "hostile operation taint degrades high-risk auto standing to ask" do
      profile = %{
        rules: %{"arbor://test/process" => :auto},
        baseline: :ask
      }

      assert ProfileResolver.effective_mode(profile, "arbor://test/process",
               security_ceilings: %{},
               effect_class: :process_spawn
             ) == :auto

      assert ProfileResolver.effective_mode(profile, "arbor://test/process",
               security_ceilings: %{},
               effect_class: :process_spawn,
               operation_taint: :hostile
             ) == :ask
    end

    @tag spec: "TRUST-15"
    test "profile-derived identity effects also degrade under hostile taint" do
      profile = %{
        rules: %{"arbor://agent/create" => :auto},
        baseline: :ask
      }

      assert ProfileResolver.effective_mode(profile, "arbor://agent/create",
               security_ceilings: %{},
               operation_taint: :hostile
             ) == :ask
    end

    test "defaults to :ask baseline when not specified" do
      profile = %{}

      assert ProfileResolver.effective_mode(profile, "arbor://anything", security_ceilings: %{}) ==
               :ask
    end
  end

  describe "explain/3" do
    test "reports the canonical decision for host infrastructure and constrained baselines" do
      discover = "arbor://agent/discover_tools"
      ordinary = "arbor://test/unlisted"

      for baseline <- [:ask, :block] do
        profile = %{baseline: baseline, rules: %{}}
        opts = [security_ceilings: %{}, infrastructure_auto_prefixes: [discover]]
        explanation = ProfileResolver.explain(profile, discover, opts)

        assert explanation.baseline == baseline
        assert explanation.user_mode == :auto
        assert explanation.user_match == nil

        assert explanation.effective_mode ==
                 ProfileResolver.effective_mode(profile, discover, opts)
      end

      for baseline <- [:auto, :allow] do
        profile = %{baseline: baseline, rules: %{}}
        opts = [security_ceilings: %{}]
        explanation = ProfileResolver.explain(profile, ordinary, opts)

        assert explanation.baseline == baseline
        assert explanation.user_mode == :block

        assert explanation.effective_mode ==
                 ProfileResolver.effective_mode(profile, ordinary, opts)
      end
    end

    test "reports the effective legacy-glob rule and leaves unmatched model ceilings nil" do
      uri = "arbor://fs/read/private/file"

      profile = %{
        baseline: :ask,
        rules: %{"arbor://fs/read/private/**" => :block},
        model_constraints: %{{:local, "arbor://unrelated"} => :ask}
      }

      opts = [security_ceilings: %{}, model_class: :local]
      explanation = ProfileResolver.explain(profile, uri, opts)

      assert explanation.user_mode == :block
      assert explanation.user_match == {"arbor://fs/read/private/**", :block}
      assert explanation.model_ceiling == nil
      assert explanation.effective_mode == ProfileResolver.effective_mode(profile, uri, opts)
    end

    test "returns full resolution chain" do
      profile = %{
        rules: %{"arbor://shell" => :allow, "arbor://shell/exec/git" => :auto},
        baseline: :ask,
        model_constraints: %{}
      }

      result = ProfileResolver.explain(profile, "arbor://shell/exec/git", security_ceilings: %{})

      assert result.resource_uri == "arbor://shell/exec/git"
      assert result.user_mode == :auto
      assert result.user_match == {"arbor://shell/exec/git", :auto}
      assert result.baseline == :ask
      assert result.security_ceiling == :auto
      assert result.taint_mode == :auto
      assert result.effective_mode == :auto
    end

    test "shows security ceiling impact" do
      profile = %{
        rules: %{"arbor://shell" => :auto},
        baseline: :auto,
        model_constraints: %{}
      }

      result = ProfileResolver.explain(profile, "arbor://shell/exec/git")

      assert result.user_mode == :auto
      # Default ceiling: shell => :ask
      assert result.security_ceiling == :ask
      assert result.effective_mode == :ask
    end

    test "shows boundary-aware behavior for user rules and security ceilings" do
      profile = %{
        rules: %{"arbor://shell" => :block},
        baseline: :auto,
        model_constraints: %{}
      }

      result =
        ProfileResolver.explain(profile, "arbor://shellEVIL/exec",
          security_ceilings: %{"arbor://shell" => :ask}
        )

      assert result.user_mode == :block
      assert result.user_match == nil
      assert result.security_ceiling == :auto
      assert result.ceiling_match == nil
      assert result.effective_mode == :block
    end

    test "shows boundary-aware behavior for model constraints" do
      profile = %{
        rules: %{},
        baseline: :auto,
        model_constraints: %{{:frontier_cloud, "arbor://shell"} => :block}
      }

      sibling =
        ProfileResolver.explain(profile, "arbor://shellEVIL/exec",
          security_ceilings: %{},
          model_class: :frontier_cloud
        )

      child =
        ProfileResolver.explain(profile, "arbor://shell/exec",
          security_ceilings: %{},
          model_class: :frontier_cloud
        )

      assert sibling.model_ceiling == nil
      assert sibling.effective_mode == :block
      assert child.model_ceiling == :block
      assert child.effective_mode == :block
    end

    test "shows TRUST-15 taint conjunct impact" do
      profile = %{
        rules: %{"arbor://test/process" => :auto},
        baseline: :ask,
        model_constraints: %{}
      }

      result =
        ProfileResolver.explain(profile, "arbor://test/process",
          security_ceilings: %{},
          effect_class: :process_spawn,
          operation_taint: :untrusted
        )

      assert result.effect_class == :process_spawn
      assert result.operation_taint == :untrusted
      assert result.taint_mode == :ask
      assert result.effective_mode == :ask
    end
  end

  describe "security_ceilings/0" do
    test "shell requires at least :ask" do
      ceilings = ProfileResolver.security_ceilings()
      assert Map.get(ceilings, "arbor://shell") == :ask
    end

    test "governance requires at least :ask" do
      ceilings = ProfileResolver.security_ceilings()
      assert Map.get(ceilings, "arbor://governance") == :ask
    end
  end

  describe "preset/1" do
    test ":cautious blocks shell, auto-allows reads" do
      preset = ProfileResolver.preset(:cautious)
      assert preset.baseline == :ask
      assert preset.rules["arbor://shell"] == :block
      assert preset.rules["arbor://fs/read"] == :auto
      assert preset.rules["arbor://memory"] == :auto
    end

    test ":balanced allows file writes, asks for shell" do
      preset = ProfileResolver.preset(:balanced)
      assert preset.baseline == :ask
      assert preset.rules["arbor://fs/write"] == :allow
      # All shell operations require asking (no separate shell/exec carve-out)
      assert preset.rules["arbor://shell"] == :ask
      assert preset.rules["arbor://memory"] == :auto
    end

    test ":hands_off allows most, asks for shell and governance" do
      preset = ProfileResolver.preset(:hands_off)
      assert preset.baseline == :ask
      assert preset.rules["arbor://shell"] == :ask
      assert preset.rules["arbor://governance"] == :ask
    end

    test ":full_trust auto-allows most, asks for shell and governance" do
      preset = ProfileResolver.preset(:full_trust)
      assert preset.baseline == :ask
      assert preset.rules["arbor://shell"] == :ask
      assert preset.rules["arbor://governance"] == :ask
    end

    test "unknown preset defaults to :cautious (most secure)" do
      preset = ProfileResolver.preset(:nonexistent)
      assert preset == ProfileResolver.preset(:cautious)
    end
  end

  describe "integration with Profile struct" do
    test "Profile struct has new trust profile fields" do
      {:ok, profile} = Arbor.Contracts.Trust.Profile.new("test_agent")
      assert profile.baseline == :ask
      assert profile.rules == %{}
      assert profile.model_constraints == %{}
    end

    test "effective_mode works with Profile struct" do
      {:ok, profile} = Arbor.Contracts.Trust.Profile.new("test_agent")
      # Should use defaults — baseline :ask, no rules
      result =
        ProfileResolver.effective_mode(profile, "arbor://memory/read", security_ceilings: %{})

      assert result == :ask
    end

    test "effective_mode works with Profile struct with custom rules" do
      {:ok, profile} = Arbor.Contracts.Trust.Profile.new("test_agent")
      profile = %{profile | rules: %{"arbor://memory" => :auto}, baseline: :allow}

      result =
        ProfileResolver.effective_mode(profile, "arbor://memory/read", security_ceilings: %{})

      assert result == :auto
    end
  end

  defp uri_segment do
    string(:alphanumeric, min_length: 1)
  end
end
