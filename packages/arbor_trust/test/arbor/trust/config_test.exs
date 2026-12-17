defmodule Arbor.Trust.ConfigTest do
  # async: false because these tests modify shared Application config keys
  use ExUnit.Case, async: false

  @moduletag :fast

  alias Arbor.Trust.Config

  @base_templates [
    %{resource_uri: "arbor://code/read/self/*", constraints: %{}},
    %{resource_uri: "arbor://consensus/propose/self", constraints: %{rate_limit: 10}},
    %{resource_uri: "arbor://agent/profile/self/*", constraints: %{}},
    %{resource_uri: "arbor://comms/notify/session", constraints: %{rate_limit: 30}}
  ]

  @passive_specs %{
    high_risk: [
      {"arbor://shell", :arbor_shell, :critical, :irreversible, :process_spawn, :restricted, true,
       :require_human, false, :cheap}
    ],
    low_friction: [
      {"arbor://fs/read", :arbor_capabilities, :low, :read_only, :read, :confidential, true,
       :auto, true, :cheap, %{rate_limit: 300}}
    ]
  }

  setup do
    previous = Application.fetch_env(:arbor_trust, :base_capability_templates)
    Application.put_env(:arbor_trust, :base_capability_templates, @base_templates)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:arbor_trust, :base_capability_templates, value)
        :error -> Application.delete_env(:arbor_trust, :base_capability_templates)
      end
    end)

    :ok
  end

  describe "base_capability_templates startup data" do
    test "both closed profiles require an explicit nonempty list" do
      for data <- [:missing, nil, []], profile <- [:full, :activation_only] do
        case data do
          :missing -> Application.delete_env(:arbor_trust, :base_capability_templates)
          value -> Application.put_env(:arbor_trust, :base_capability_templates, value)
        end

        assert {:error, :malformed_policy_snapshot} = Config.startup_policy_snapshot(profile)
      end
    end

    test "both closed profiles reject malformed, duplicate, and improper templates" do
      first = hd(@base_templates)

      invalid = [
        %{},
        [first | :improper_tail],
        [first, first],
        [%{resource_uri: "not-a-capability-uri", constraints: %{}}],
        [%{resource_uri: "arbor://code/read/self/*"}],
        [%{resource_uri: "arbor://code/read/self/*", constraints: []}],
        [%{resource_uri: "arbor://code/read/self/*", constraints: %URI{path: "/bad"}}],
        [%{resource_uri: "arbor://code/read/self/*", constraints: %{rate_limit: 0}}],
        [%{resource_uri: "arbor://code/read/self/*", constraints: %{rate_limit: "10"}}],
        [%{resource_uri: "arbor://code/read/self/*", constraints: %{"rate_limit" => 0}}],
        [%{resource_uri: "arbor://code/read/self/*", constraints: %{allowed_paths: :bad}}],
        [%{resource_uri: "arbor://code/read/self/*", constraints: %{allowed_paths: [42]}}],
        [
          %{
            resource_uri: "arbor://code/read/self/*",
            constraints: %{allowed_paths: ["ok" | :bad]}
          }
        ],
        [
          %{
            resource_uri: "arbor://code/read/self/*",
            constraints: %{time_window: %{start_hour: "0", end_hour: 1}}
          }
        ],
        [%{resource_uri: "arbor://code/read/self/*", constraints: %{requires_approval: :maybe}}],
        [%{resource_uri: "arbor://code/read/self/*", constraints: %{taint_policy: "strict"}}],
        [
          %{
            resource_uri: "arbor://code/read/self/*",
            constraints: %{"rate_limit" => 0, rate_limit: 10}
          }
        ],
        [
          %{
            resource_uri: "arbor://code/read/self/*",
            constraints: %{"rate_limit" => 20, rate_limit: 10}
          }
        ]
      ]

      for data <- invalid, profile <- [:full, :activation_only] do
        Application.put_env(:arbor_trust, :base_capability_templates, data)
        assert {:error, :malformed_policy_snapshot} = Config.startup_policy_snapshot(profile)
      end
    end

    test "both closed profiles snapshot the exact admitted host templates" do
      for profile <- [:full, :activation_only] do
        assert {:ok, %{base_capability_templates: @base_templates}} =
                 Config.startup_policy_snapshot(profile)
      end
    end

    test "known string constraint keys are normalized before the frozen projection" do
      templates = [
        %{
          resource_uri: "arbor://fixture/read/self",
          constraints: %{
            "rate_limit" => 10,
            "allowed_paths" => ["arbor://fixture/read"],
            "time_window" => %{start_hour: 0, end_hour: 24},
            "requires_approval" => true,
            "taint_policy" => :strict
          }
        }
      ]

      Application.put_env(:arbor_trust, :base_capability_templates, templates)

      for profile <- [:full, :activation_only] do
        assert {:ok, %{base_capability_templates: [normalized]}} =
                 Config.startup_policy_snapshot(profile)

        assert normalized.constraints == %{
                 rate_limit: 10,
                 allowed_paths: ["arbor://fixture/read"],
                 time_window: %{start_hour: 0, end_hour: 24},
                 requires_approval: true,
                 taint_policy: :strict
               }
      end
    end

    test "both closed profiles reject unsupported constraint keys before freezing grants" do
      for constraints <- [
            %{rate_limt: 30},
            %{"rate_limt" => 30},
            %{time_window: %{start_hour: 0, end_hour: 24, start_horu: 0}}
          ],
          profile <- [:full, :activation_only] do
        Application.put_env(:arbor_trust, :base_capability_templates, [
          %{resource_uri: "arbor://comms/notify/session", constraints: constraints}
        ])

        assert {:error, :malformed_policy_snapshot} = Config.startup_policy_snapshot(profile)
      end
    end
  end

  describe "infrastructure_auto_prefixes startup data" do
    setup do
      previous = Application.fetch_env(:arbor_trust, :infrastructure_auto_prefixes)

      on_exit(fn ->
        case previous do
          {:ok, value} -> Application.put_env(:arbor_trust, :infrastructure_auto_prefixes, value)
          :error -> Application.delete_env(:arbor_trust, :infrastructure_auto_prefixes)
        end
      end)

      :ok
    end

    test "both closed profiles require an explicit list and accept an intentional empty list" do
      Application.delete_env(:arbor_trust, :infrastructure_auto_prefixes)

      for profile <- [:full, :activation_only] do
        assert {:error, :malformed_policy_snapshot} = Config.startup_policy_snapshot(profile)
      end

      Application.put_env(:arbor_trust, :infrastructure_auto_prefixes, [])

      for profile <- [:full, :activation_only] do
        assert {:ok, %{infrastructure_auto_prefixes: []}} =
                 Config.startup_policy_snapshot(profile)
      end
    end

    test "both closed profiles freeze the exact canonical host prefix list" do
      prefixes = ["arbor://agent/discover_tools", "arbor://fixture/status"]
      Application.put_env(:arbor_trust, :infrastructure_auto_prefixes, prefixes)

      for profile <- [:full, :activation_only] do
        assert {:ok, %{infrastructure_auto_prefixes: ^prefixes}} =
                 Config.startup_policy_snapshot(profile)
      end
    end

    test "both closed profiles reject malformed, duplicate, or noncanonical prefix data" do
      prefix = "arbor://agent/discover_tools"

      for invalid <- [
            nil,
            %{},
            [prefix | :improper_tail],
            [prefix, prefix],
            [nil],
            [<<255>>],
            ["agent/discover_tools"],
            ["arbor://agent/discover_tools/*"],
            ["arbor://agent/discover_tools/"]
          ],
          profile <- [:full, :activation_only] do
        Application.put_env(:arbor_trust, :infrastructure_auto_prefixes, invalid)
        assert {:error, :malformed_policy_snapshot} = Config.startup_policy_snapshot(profile)
      end
    end
  end

  describe "not_profileable_reasons startup data" do
    setup do
      previous = Application.fetch_env(:arbor_trust, :not_profileable_reasons)

      on_exit(fn ->
        case previous do
          {:ok, value} -> Application.put_env(:arbor_trust, :not_profileable_reasons, value)
          :error -> Application.delete_env(:arbor_trust, :not_profileable_reasons)
        end
      end)

      :ok
    end

    test "both closed profiles accept absence as an empty frozen map and preserve valid host data" do
      Application.delete_env(:arbor_trust, :not_profileable_reasons)

      for profile <- [:full, :activation_only] do
        assert {:ok, %{not_profileable_reasons: %{}}} = Config.startup_policy_snapshot(profile)
      end

      reasons = %{"arbor://egress/disclose" => "host supplied explanation"}
      Application.put_env(:arbor_trust, :not_profileable_reasons, reasons)

      for profile <- [:full, :activation_only] do
        assert {:ok, %{not_profileable_reasons: ^reasons}} =
                 Config.startup_policy_snapshot(profile)
      end
    end

    test "both closed profiles reject malformed configured reason maps" do
      malformed = [
        nil,
        [],
        %{:egress => "reason"},
        %{<<255>> => "reason"},
        %{"arbor://egress/*" => "reason"},
        %{"arbor://egress/disclose/" => "reason"},
        %{"arbor://egress/disclose" => "   "},
        %{"arbor://egress/disclose" => <<255>>},
        %{"arbor://egress/disclose" => :reason}
      ]

      for reasons <- malformed, profile <- [:full, :activation_only] do
        Application.put_env(:arbor_trust, :not_profileable_reasons, reasons)
        assert {:error, :malformed_policy_snapshot} = Config.startup_policy_snapshot(profile)
      end
    end
  end

  describe "passive_profile_specs startup data" do
    setup do
      keys = [
        :passive_profile_specs,
        :capability_profile_overrides,
        :canonical_domain_owners,
        :action_profile_provider,
        :security_ceilings
      ]

      previous = Map.new(keys, &{&1, Application.fetch_env(:arbor_trust, &1)})

      on_exit(fn ->
        Enum.each(previous, fn
          {key, {:ok, value}} -> Application.put_env(:arbor_trust, key, value)
          {key, :error} -> Application.delete_env(:arbor_trust, key)
        end)
      end)

      Application.put_env(:arbor_trust, :canonical_domain_owners, %{
        "shell" => :arbor_shell,
        "fs" => :arbor_capabilities
      })

      Application.put_env(:arbor_trust, :action_profile_provider, nil)
      Application.put_env(:arbor_trust, :security_ceilings, %{})
      Application.put_env(:arbor_trust, :capability_profile_overrides, %{})
      :ok
    end

    test "both closed profiles require explicit nonempty passive data" do
      for data <- [:missing, nil, %{}, %{high_risk: [], low_friction: []}],
          profile <- [:full, :activation_only] do
        case data do
          :missing -> Application.delete_env(:arbor_trust, :passive_profile_specs)
          value -> Application.put_env(:arbor_trust, :passive_profile_specs, value)
        end

        assert {:error, :malformed_policy_snapshot} = Config.startup_policy_snapshot(profile)
      end
    end

    test "both closed profiles reject malformed passive data" do
      malformed = [
        %{
          high_risk: [put_elem(hd(@passive_specs.high_risk), 1, true)],
          low_friction: @passive_specs.low_friction
        },
        %{
          high_risk: @passive_specs.high_risk,
          low_friction: [put_elem(hd(@passive_specs.low_friction), 0, "arbor://shell/")]
        },
        %{high_risk: [:not_a_spec], low_friction: @passive_specs.low_friction}
      ]

      for data <- malformed, profile <- [:full, :activation_only] do
        Application.put_env(:arbor_trust, :passive_profile_specs, data)
        assert {:error, :malformed_policy_snapshot} = Config.startup_policy_snapshot(profile)
      end
    end

    test "both snapshots project ceilings and registry profiles from the same admitted data" do
      Application.put_env(:arbor_trust, :passive_profile_specs, @passive_specs)

      Application.put_env(:arbor_trust, :capability_profile_overrides, %{
        "arbor://shell/" => %{default_approval: :forbid}
      })

      for profile <- [:full, :activation_only] do
        assert {:ok, snapshot} = Config.startup_policy_snapshot(profile)

        assert %{
                 high_risk: [shell],
                 low_friction: [fs_read]
               } = snapshot.passive_profile_catalogue

        assert shell.uri_prefix == "arbor://shell"
        assert shell.default_approval == :forbid
        assert fs_read.uri_prefix == "arbor://fs/read"
        assert snapshot.security_ceilings["arbor://shell"] == :block
        assert snapshot.capability_profiles == Enum.sort_by([shell, fs_read], & &1.uri_prefix)
      end
    end
  end

  describe "pubsub/0" do
    test "omits PubSub integration when no app env is configured" do
      original = Application.get_env(:arbor_trust, :pubsub)
      Application.delete_env(:arbor_trust, :pubsub)

      on_exit(fn ->
        if original,
          do: Application.put_env(:arbor_trust, :pubsub, original),
          else: Application.delete_env(:arbor_trust, :pubsub)
      end)

      assert Config.pubsub() == nil
    end

    test "returns overridden PubSub module from app env" do
      original = Application.get_env(:arbor_trust, :pubsub)
      Application.put_env(:arbor_trust, :pubsub, MyApp.CustomPubSub)

      on_exit(fn ->
        if original,
          do: Application.put_env(:arbor_trust, :pubsub, original),
          else: Application.delete_env(:arbor_trust, :pubsub)
      end)

      assert Config.pubsub() == MyApp.CustomPubSub
    end
  end

  describe "capability_templates/0" do
    test "returns empty map as default when no app env set" do
      original = Application.get_env(:arbor_trust, :capability_templates)
      Application.delete_env(:arbor_trust, :capability_templates)

      on_exit(fn ->
        if original,
          do: Application.put_env(:arbor_trust, :capability_templates, original),
          else: Application.delete_env(:arbor_trust, :capability_templates)
      end)

      assert Config.capability_templates() == %{}
    end

    test "returns overridden capability templates from app env" do
      original = Application.get_env(:arbor_trust, :capability_templates)
      custom = %{trusted: [:read, :write], autonomous: [:read, :write, :admin]}
      Application.put_env(:arbor_trust, :capability_templates, custom)

      on_exit(fn ->
        if original,
          do: Application.put_env(:arbor_trust, :capability_templates, original),
          else: Application.delete_env(:arbor_trust, :capability_templates)
      end)

      assert Config.capability_templates() == custom
    end
  end

  describe "circuit_breaker_config/0" do
    test "returns default circuit breaker config when no app env set" do
      original = Application.get_env(:arbor_trust, :circuit_breaker)
      Application.delete_env(:arbor_trust, :circuit_breaker)

      on_exit(fn ->
        if original,
          do: Application.put_env(:arbor_trust, :circuit_breaker, original),
          else: Application.delete_env(:arbor_trust, :circuit_breaker)
      end)

      expected = %{
        rapid_failure_threshold: 5,
        rapid_failure_window_seconds: 60,
        security_violation_threshold: 3,
        security_violation_window_seconds: 3600,
        rollback_threshold: 3,
        rollback_window_seconds: 3600,
        test_failure_threshold: 5,
        test_failure_window_seconds: 300,
        freeze_duration_seconds: 86_400,
        half_open_duration_seconds: 3600
      }

      assert Config.circuit_breaker_config() == expected
    end

    test "returns overridden circuit breaker config from app env" do
      original = Application.get_env(:arbor_trust, :circuit_breaker)

      custom = %{
        rapid_failure_threshold: 10,
        rapid_failure_window_seconds: 120,
        security_violation_threshold: 5,
        security_violation_window_seconds: 7200,
        rollback_threshold: 5,
        rollback_window_seconds: 7200,
        test_failure_threshold: 10,
        test_failure_window_seconds: 600,
        freeze_duration_seconds: 172_800,
        half_open_duration_seconds: 7200
      }

      Application.put_env(:arbor_trust, :circuit_breaker, custom)

      on_exit(fn ->
        if original,
          do: Application.put_env(:arbor_trust, :circuit_breaker, original),
          else: Application.delete_env(:arbor_trust, :circuit_breaker)
      end)

      assert Config.circuit_breaker_config() == custom
    end
  end

  describe "feature_domain_owners startup data" do
    setup do
      previous =
        Map.new([:feature_domain_owners, :action_profile_provider], fn key ->
          {key, Application.fetch_env(:arbor_trust, key)}
        end)

      Application.put_env(:arbor_trust, :action_profile_provider, nil)

      on_exit(fn ->
        Enum.each(previous, fn
          {key, {:ok, value}} -> Application.put_env(:arbor_trust, key, value)
          {key, :error} -> Application.delete_env(:arbor_trust, key)
        end)
      end)

      :ok
    end

    test "library default contains no feature-domain owner" do
      Application.delete_env(:arbor_trust, :feature_domain_owners)
      assert Config.feature_domain_owners() == %{}

      for profile <- [:full, :activation_only] do
        assert {:ok, %{feature_domain_owners: owners}} = Config.startup_policy_snapshot(profile)
        assert owners == %{}
      end
    end

    test "both closed profiles admit exact data-only ownership annotations" do
      owners = %{"coding" => :arbor_orchestrator, "my_feature_2" => :custom_feature_app}
      Application.put_env(:arbor_trust, :feature_domain_owners, owners)

      for profile <- [:full, :activation_only] do
        assert {:ok, %{feature_domain_owners: ^owners}} = Config.startup_policy_snapshot(profile)
      end
    end

    test "security regression: malformed or over-limit feature ownership fails startup admission" do
      malformed = [
        nil,
        [],
        [{"coding", :arbor_orchestrator}],
        %{coding: :arbor_orchestrator},
        %{"Coding" => :arbor_orchestrator},
        %{"arbor://coding" => :arbor_orchestrator},
        %{"coding/read" => :arbor_orchestrator},
        %{"coding/*" => :arbor_orchestrator},
        %{" coding" => :arbor_orchestrator},
        %{"" => :arbor_orchestrator},
        %{<<255>> => :arbor_orchestrator},
        %{String.duplicate("x", 65) => :arbor_orchestrator},
        Map.new(1..129, &{"feature_#{&1}", :feature_app})
      ]

      invalid_owners =
        Enum.map([nil, true, false, :"", "feature_app", 1, %{}, []], &%{"coding" => &1})

      for owners <- malformed ++ invalid_owners, profile <- [:full, :activation_only] do
        Application.put_env(:arbor_trust, :feature_domain_owners, owners)
        assert {:error, :malformed_policy_snapshot} = Config.startup_policy_snapshot(profile)
      end
    end
  end

  describe "canonical_domain_owners startup data" do
    setup do
      previous = Application.fetch_env(:arbor_trust, :canonical_domain_owners)

      on_exit(fn ->
        case previous do
          {:ok, value} -> Application.put_env(:arbor_trust, :canonical_domain_owners, value)
          :error -> Application.delete_env(:arbor_trust, :canonical_domain_owners)
        end
      end)

      :ok
    end

    test "both closed profiles require nonempty host data" do
      for data <- [:missing, %{}], profile <- [:full, :activation_only] do
        case data do
          :missing -> Application.delete_env(:arbor_trust, :canonical_domain_owners)
          value -> Application.put_env(:arbor_trust, :canonical_domain_owners, value)
        end

        assert {:error, :malformed_policy_snapshot} = Config.startup_policy_snapshot(profile)
      end
    end

    test "both closed profiles reject malformed canonical ownership" do
      malformed = [
        nil,
        [],
        %{shell: :arbor_shell},
        %{"arbor://shell" => :arbor_shell},
        %{"shell" => nil},
        %{"shell" => true},
        %{"shell" => "arbor_shell"},
        Map.new(1..129, &{"domain_#{&1}", :fixture_app})
      ]

      for owners <- malformed, profile <- [:full, :activation_only] do
        Application.put_env(:arbor_trust, :canonical_domain_owners, owners)
        assert {:error, :malformed_policy_snapshot} = Config.startup_policy_snapshot(profile)
      end
    end

    test "both closed profiles preserve exact passive owner data" do
      owners = %{"shell" => :arbor_shell, "fixture" => :fixture_app}
      Application.put_env(:arbor_trust, :canonical_domain_owners, owners)

      for profile <- [:full, :activation_only] do
        assert {:ok, %{canonical_domain_owners: ^owners}} =
                 Config.startup_policy_snapshot(profile)
      end
    end
  end

  describe "base_capabilities/0 — A1 proactive notify channel" do
    test "the universal baseline grants arbor://comms/notify/session with a rate-limit constraint" do
      assert {:ok, caps} = Config.base_capabilities()
      notify = Enum.find(caps, &(&1.resource_uri == "arbor://comms/notify/session"))

      assert notify, "baseline is missing the notify capability"
      # The anti-spam budget is applied as a :rate_limit constraint on the grant.
      assert notify.constraints[:rate_limit] == 30
    end
  end

  describe "generate_capabilities/1" do
    test "expands self-scoped URIs to the agent id" do
      assert {:ok, caps} = Config.generate_capabilities("agent_abc")
      uris = Enum.map(caps, & &1.resource_uri)

      assert "arbor://code/read/agent_abc/*" in uris
      assert Enum.all?(caps, &(&1.principal_id == "agent_abc"))
      assert Enum.all?(caps, &(&1.metadata.source == :trust_baseline))
    end
  end
end
