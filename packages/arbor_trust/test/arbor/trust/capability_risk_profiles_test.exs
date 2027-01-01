defmodule Arbor.Trust.CapabilityRiskProfilesTest do
  use ExUnit.Case, async: false

  alias Arbor.Contracts.Security.CapabilityProfile
  alias Arbor.Trust.CapabilityRiskProfiles
  alias Arbor.Trust.Presets

  @moduletag :fast

  @high_risk_spec {"arbor://shell", :arbor_shell, :critical, :irreversible, :process_spawn,
                   :restricted, true, :require_human, false, :cheap}
  @low_friction_spec {"arbor://fs/read", :arbor_capabilities, :low, :read_only, :read,
                      :confidential, true, :auto, true, :cheap, %{rate_limit: 300}}
  @passive_specs %{high_risk: [@high_risk_spec], low_friction: [@low_friction_spec]}

  setup do
    previous = Application.get_env(:arbor_trust, :capability_profile_overrides)

    on_exit(fn ->
      if is_nil(previous) do
        Application.delete_env(:arbor_trust, :capability_profile_overrides)
      else
        Application.put_env(:arbor_trust, :capability_profile_overrides, previous)
      end
    end)

    Application.delete_env(:arbor_trust, :capability_profile_overrides)
    :ok
  end

  describe "admit_passive_profile_specs/2" do
    test "admits explicit high-risk and low-friction tuples as resolved profiles" do
      assert {:ok,
              %{
                high_risk: [%CapabilityProfile{} = shell],
                low_friction: [%CapabilityProfile{} = fs_read],
                profiles: profiles
              }} = CapabilityRiskProfiles.admit_passive_profile_specs(@passive_specs, %{})

      assert shell.uri_prefix == "arbor://shell"
      assert shell.owner == :arbor_shell
      assert shell.default_approval == :require_human
      assert shell.default_constraints == %{}
      assert fs_read.uri_prefix == "arbor://fs/read"
      assert fs_read.default_approval == :auto
      assert fs_read.default_constraints == %{rate_limit: 300}
      assert length(profiles) == 2
      assert MapSet.new(profiles) == MapSet.new([shell, fs_read])
    end

    test "applies canonicalized operator overrides only to the resolved snapshot" do
      overrides = %{"arbor://shell/" => %{default_approval: :forbid}}

      assert {:ok, %{high_risk: [shell], profiles: profiles}} =
               CapabilityRiskProfiles.admit_passive_profile_specs(@passive_specs, overrides)

      assert shell.uri_prefix == "arbor://shell"
      assert shell.default_approval == :forbid
      assert shell in profiles
    end

    test "allows one passive category to be empty and treats nil overrides as absent" do
      for specs <- [
            %{@passive_specs | high_risk: []},
            %{@passive_specs | low_friction: []}
          ] do
        assert {:ok, %{high_risk: high_risk, low_friction: low_friction, profiles: profiles}} =
                 CapabilityRiskProfiles.admit_passive_profile_specs(specs, nil)

        assert length(profiles) == 1
        assert profiles == high_risk ++ low_friction
      end
    end

    test "rejects absent, empty, and malformed catalogue containers" do
      invalid = [
        nil,
        [],
        %{},
        %{high_risk: [], low_friction: []},
        %{high_risk: [@high_risk_spec]},
        %{low_friction: [@low_friction_spec]},
        %{high_risk: @high_risk_spec, low_friction: [@low_friction_spec]},
        %{high_risk: [@high_risk_spec], low_friction: @low_friction_spec},
        Map.put(@passive_specs, :unexpected, [])
      ]

      for specs <- invalid do
        assert {:error, :malformed_policy_snapshot} =
                 CapabilityRiskProfiles.admit_passive_profile_specs(specs, %{})
      end
    end

    test "rejects malformed tuples, invalid metadata, and boolean owners without raising" do
      invalid = [
        :not_a_spec,
        %{uri_prefix: "arbor://shell"},
        Tuple.delete_at(@high_risk_spec, 9),
        Tuple.insert_at(@high_risk_spec, tuple_size(@high_risk_spec), :not_constraints),
        put_elem(@high_risk_spec, 0, "arbor://shell/**"),
        put_elem(@high_risk_spec, 2, :unclassified),
        put_elem(@high_risk_spec, 6, :yes),
        put_elem(@high_risk_spec, 1, true),
        put_elem(@high_risk_spec, 1, false),
        put_elem(@high_risk_spec, 1, nil)
      ]

      for spec <- invalid do
        assert {:error, :malformed_policy_snapshot} =
                 CapabilityRiskProfiles.admit_passive_profile_specs(
                   %{@passive_specs | high_risk: [spec]},
                   %{}
                 )
      end
    end

    test "rejects duplicate prefixes after URI canonicalization within or across categories" do
      duplicate = put_elem(@high_risk_spec, 0, "arbor://shell/")
      across = put_elem(@low_friction_spec, 0, "arbor://shell/")

      for specs <- [
            %{@passive_specs | high_risk: [@high_risk_spec, duplicate]},
            %{@passive_specs | low_friction: [across]}
          ] do
        assert {:error, :malformed_policy_snapshot} =
                 CapabilityRiskProfiles.admit_passive_profile_specs(specs, %{})
      end
    end

    test "retains existing acceptance of canonical override collisions and boolean owner overrides" do
      colliding_keys = %{
        "arbor://shell" => %{default_approval: :forbid},
        "arbor://shell/" => %{default_approval: :forbid}
      }

      assert {:ok, %{high_risk: [shell]}} =
               CapabilityRiskProfiles.admit_passive_profile_specs(@passive_specs, colliding_keys)

      assert shell.default_approval == :forbid

      assert {:ok, %{high_risk: [shell_with_owner_override]}} =
               CapabilityRiskProfiles.admit_passive_profile_specs(
                 @passive_specs,
                 %{"arbor://shell" => %{owner: true}}
               )

      assert shell_with_owner_override.owner == true
    end

    test "rejects invalid or unknown override keys without raising" do
      invalid_overrides = [
        [],
        %{"arbor://other" => %{default_approval: :forbid}},
        %{"arbor://shell/**" => %{default_approval: :forbid}}
      ]

      for overrides <- invalid_overrides do
        assert {:error, :malformed_policy_snapshot} =
                 CapabilityRiskProfiles.admit_passive_profile_specs(@passive_specs, overrides)
      end
    end
  end

  describe "profiles/0" do
    test "returns Level-0 CapabilityProfile structs with the resolved field set" do
      profile =
        CapabilityRiskProfiles.profiles()
        |> Enum.find(&(&1.uri_prefix == "arbor://fs/write"))

      assert %CapabilityProfile{} = profile
      assert profile.owner == :arbor_capabilities
      assert profile.data_class == :confidential
      assert profile.graduation_eligible
      refute Map.has_key?(Map.from_struct(profile), :trust_floor)
    end

    test "declares low-friction read profiles with default constraints" do
      profile =
        CapabilityRiskProfiles.profiles()
        |> Enum.find(&(&1.uri_prefix == "arbor://fs/read"))

      assert %CapabilityProfile{} = profile
      assert profile.blast_radius == :low
      assert profile.reversibility == :read_only
      assert profile.effect_class == :read
      assert profile.default_approval == :auto
      assert profile.default_constraints == %{rate_limit: 300}

      refute profile in CapabilityRiskProfiles.high_risk_profiles()
    end

    test "layers operator profile overrides over inline defaults" do
      Application.put_env(:arbor_trust, :capability_profile_overrides, %{
        "arbor://fs/write/" => %{
          default_approval: :forbid,
          default_constraints: %{ttl_seconds: 60}
        }
      })

      profile =
        CapabilityRiskProfiles.profiles()
        |> Enum.find(&(&1.uri_prefix == "arbor://fs/write"))

      assert profile.default_approval == :forbid
      assert profile.default_constraints == %{ttl_seconds: 60}
      assert CapabilityRiskProfiles.security_ceilings()["arbor://fs/write"] == :block
    end

    test "rejects operator profile overrides for unknown profile URIs" do
      Application.put_env(:arbor_trust, :capability_profile_overrides, %{
        "arbor://action/not_registered" => %{default_approval: :auto}
      })

      assert_raise ArgumentError, ~r/unknown profile URIs/, fn ->
        CapabilityRiskProfiles.profiles()
      end
    end

    test "rejects operator profile overrides with wildcard URIs" do
      Application.put_env(:arbor_trust, :capability_profile_overrides, %{
        "arbor://fs/read/**" => %{default_approval: :auto}
      })

      assert_raise ArgumentError, ~r/wildcards are not allowed/, fn ->
        CapabilityRiskProfiles.profiles()
      end
    end

    test "rejects non-map operator profile overrides" do
      Application.put_env(:arbor_trust, :capability_profile_overrides, [
        {"arbor://fs/read", %{default_approval: :auto}}
      ])

      assert_raise ArgumentError, ~r/must be a map/, fn ->
        CapabilityRiskProfiles.profiles()
      end
    end
  end

  describe "security_ceilings/0" do
    test "generates ceilings from declared high-risk profiles" do
      generated =
        CapabilityRiskProfiles.high_risk_profiles()
        |> Enum.flat_map(fn profile ->
          case CapabilityRiskProfiles.ceiling_mode(profile) do
            nil -> []
            mode -> [{profile.uri_prefix, mode}]
          end
        end)
        |> Map.new()

      assert CapabilityRiskProfiles.security_ceilings() == generated
      assert Presets.default_security_ceilings() == generated
    end

    test "covers the highest-blast-radius URI classes" do
      ceilings = CapabilityRiskProfiles.security_ceilings()

      assert ceilings["arbor://shell"] == :ask
      assert ceilings["arbor://governance"] == :ask
      assert ceilings["arbor://trust/write"] == :ask
      assert ceilings["arbor://trust/auto_promote"] == :ask
      assert ceilings["arbor://agent/create"] == :ask
      assert ceilings["arbor://agent/destroy"] == :ask
      assert ceilings["arbor://agent/spawn"] == :ask
      assert ceilings["arbor://agent/spawn_worker"] == :ask
      assert ceilings["arbor://agent/dispatch"] == :ask
      assert ceilings["arbor://agent/task/adopt"] == :ask
      assert ceilings["arbor://consensus/admin"] == :ask
      assert ceilings["arbor://monitor/remediate"] == :ask
      assert ceilings["arbor://code/write"] == :ask
      assert ceilings["arbor://code/compile"] == :ask
      assert ceilings["arbor://code/reload"] == :ask
      assert ceilings["arbor://code/hot_load"] == :ask
      assert ceilings["arbor://fs/write"] == :ask
      assert ceilings["arbor://action/git/commit"] == :ask
      assert ceilings["arbor://action/git/branch"] == :ask
      assert ceilings["arbor://action/git/pr"] == :ask
      assert ceilings["arbor://action/github/pr"] == :ask
      assert ceilings["arbor://action/mix/format"] == :ask
      assert ceilings["arbor://action/code_review/apply_changes"] == :ask
    end

    test "maps profile default approval to ceiling mode" do
      assert CapabilityRiskProfiles.ceiling_mode(%{default_approval: :forbid}) == :block
      assert CapabilityRiskProfiles.ceiling_mode(%{default_approval: :require_human}) == :ask
      assert CapabilityRiskProfiles.ceiling_mode(%{default_approval: :notify}) == :allow
      assert CapabilityRiskProfiles.ceiling_mode(%{default_approval: :auto}) == nil
    end
  end

  describe "profile-derived policy projections" do
    test "every profile has non-ceiling policy projections" do
      profile_uris = CapabilityRiskProfiles.profiles() |> Enum.map(& &1.uri_prefix) |> Enum.sort()

      projections = [
        CapabilityRiskProfiles.graduation_thresholds(),
        CapabilityRiskProfiles.default_constraints(),
        CapabilityRiskProfiles.delegation_defaults(),
        CapabilityRiskProfiles.approval_defaults()
      ]

      for projection <- projections do
        assert profile_uris -- (projection |> Map.keys() |> Enum.sort()) == []
      end
    end

    test "every high-risk profile has a security ceiling projection" do
      profile_uris =
        CapabilityRiskProfiles.high_risk_profiles() |> Enum.map(& &1.uri_prefix) |> Enum.sort()

      ceiling_uris = CapabilityRiskProfiles.security_ceilings() |> Map.keys() |> Enum.sort()
      assert profile_uris -- ceiling_uris == []
    end

    test "derives graduation thresholds from profile metadata" do
      thresholds = CapabilityRiskProfiles.graduation_thresholds()

      assert thresholds["arbor://shell"] == :never
      assert thresholds["arbor://governance"] == :never
      assert thresholds["arbor://code/hot_load"] == :never
      assert thresholds["arbor://code/write"] == 3
      assert thresholds["arbor://fs/write"] == 3
      assert thresholds["arbor://code/compile"] == 5
      assert thresholds["arbor://action/git/pr"] == 5
      assert thresholds["arbor://action/github/pr"] == 5
      assert thresholds["arbor://fs/read"] == 0
      assert thresholds["arbor://agent/dispatch"] == :never
      assert thresholds["arbor://agent/task/read"] == 0
      assert thresholds["arbor://agent/task/adopt"] == 3
    end

    test "projects constraints, delegation, and approval defaults" do
      assert CapabilityRiskProfiles.default_constraints()["arbor://fs/write"] == %{}
      assert CapabilityRiskProfiles.default_constraints()["arbor://fs/read"] == %{rate_limit: 300}

      assert CapabilityRiskProfiles.default_constraints()["arbor://agent/task/read"] == %{
               rate_limit: 300
             }

      assert CapabilityRiskProfiles.delegation_defaults()["arbor://fs/write"] == false
      assert CapabilityRiskProfiles.delegation_defaults()["arbor://agent/dispatch"] == false
      assert CapabilityRiskProfiles.approval_defaults()["arbor://fs/write"] == :require_human
      assert CapabilityRiskProfiles.approval_defaults()["arbor://fs/read"] == :auto

      assert CapabilityRiskProfiles.approval_defaults()["arbor://agent/dispatch"] ==
               :require_human

      assert CapabilityRiskProfiles.approval_defaults()["arbor://agent/task/read"] == :auto

      assert CapabilityRiskProfiles.approval_defaults()["arbor://agent/task/adopt"] ==
               :require_human
    end

    test "operator profile overrides flow through all projections" do
      Application.put_env(:arbor_trust, :capability_profile_overrides, %{
        "arbor://fs/write" => %{
          default_approval: :forbid,
          default_constraints: %{ttl_seconds: 60},
          delegable: true,
          graduation_eligible: false
        }
      })

      assert CapabilityRiskProfiles.security_ceilings()["arbor://fs/write"] == :block
      assert CapabilityRiskProfiles.graduation_thresholds()["arbor://fs/write"] == :never

      assert CapabilityRiskProfiles.default_constraints()["arbor://fs/write"] == %{
               ttl_seconds: 60
             }

      assert CapabilityRiskProfiles.delegation_defaults()["arbor://fs/write"]
      assert CapabilityRiskProfiles.approval_defaults()["arbor://fs/write"] == :forbid
    end
  end
end
