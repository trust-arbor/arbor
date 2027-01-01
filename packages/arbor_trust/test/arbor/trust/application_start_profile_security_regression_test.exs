defmodule Arbor.Trust.ApplicationStartProfileSecurityRegressionTest do
  @moduledoc """
  P1B-1: the closed Trust runtime profile selects the policy host, freezes
  ceilings, and fails closed when the host is gone. Public callers cannot
  weaken host ceilings with opts or post-start Application env.
  """

  use ExUnit.Case, async: false

  @moduletag :fast

  alias Arbor.Contracts.Security.Classification
  alias Arbor.Trust.{CapabilityProfileRegistry, CapabilityRiskProfiles, Policy, PolicyHost}
  import Arbor.Trust.TestHelpers, only: [actor_authority!: 0, stop_trust_application: 0]

  @invalid_start_profiles [:unknown, "full", "activation_only", nil, 1, %{}]
  @unknown_egress_tiers [:cloud, :internet, :not_a_tier, "external_provider", nil]
  @malformed_policy_opt_containers [
    %{egress_mode: :auto},
    [{:egress_mode, :auto} | :not_a_keyword],
    [:egress_mode, :auto]
  ]
  @malformed_proper_keyword_opts [
    [egress_tier: :absent],
    [egress_mode: :absent],
    [security_ceilings: :absent],
    [allow_permissive_baseline: :absent],
    [egress_mode: "allow"],
    [egress_mode: nil],
    [security_ceilings: []],
    [security_ceilings: %{"arbor://shell" => :absent}],
    [security_ceilings: %{:atom_key => :ask}],
    [allow_permissive_baseline: 1]
  ]
  @provider_names [
    Arbor.Trust.Manager,
    Arbor.Trust.Store,
    Arbor.Trust.EventStore,
    Arbor.Trust.EventHandler,
    Arbor.Trust.CapabilitySync,
    Arbor.Trust.ConfirmationTracker,
    Arbor.Trust.CircuitBreaker,
    :arbor_trust_profiles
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
  @base_templates [
    %{resource_uri: "arbor://code/read/self/*", constraints: %{}},
    %{resource_uri: "arbor://consensus/propose/self", constraints: %{rate_limit: 10}},
    %{resource_uri: "arbor://agent/profile/self/*", constraints: %{}},
    %{resource_uri: "arbor://comms/notify/session", constraints: %{rate_limit: 30}}
  ]
  @discover_tools "arbor://agent/discover_tools"

  defmodule MockConsensus do
    def healthy?, do: true

    def submit(%{proposer: _} = _proposal, _opts \\ []) do
      {:ok, "proposal_#{System.unique_integer([:positive])}"}
    end
  end

  defmodule ActionProfileProvider do
    def action_namespace_capability_profiles do
      :persistent_term.put({__MODULE__, :invoked}, true)

      [
        Arbor.Contracts.Security.CapabilityProfile.new!(%{
          uri_prefix: "arbor://action/browser/navigate",
          owner: :arbor_actions,
          blast_radius: :medium,
          reversibility: :read_only,
          effect_class: :read,
          data_class: :internal,
          arg_dependent: true,
          default_approval: :require_human,
          delegable: false,
          cost_class: :cheap,
          graduation_eligible: true
        })
      ]
    end
  end

  setup do
    originals = %{
      start_children: Application.get_env(:arbor_trust, :start_children),
      runtime: Application.fetch_env(:arbor_trust, :runtime),
      runtime_host: Application.fetch_env(:arbor_trust, :runtime_host),
      profile_store: Application.fetch_env(:arbor_trust, :profile_store),
      profile_sync_transport: Application.fetch_env(:arbor_trust, :profile_sync_transport),
      pubsub: Application.fetch_env(:arbor_trust, :pubsub),
      security_ceilings: Application.get_env(:arbor_trust, :security_ceilings),
      default_egress_modes: Application.get_env(:arbor_trust, :default_egress_modes),
      allow_permissive_baseline: Application.get_env(:arbor_trust, :allow_permissive_baseline),
      action_profile_provider: Application.get_env(:arbor_trust, :action_profile_provider),
      canonical_domain_owners: Application.fetch_env(:arbor_trust, :canonical_domain_owners),
      feature_domain_owners: Application.fetch_env(:arbor_trust, :feature_domain_owners),
      passive_profile_specs: Application.fetch_env(:arbor_trust, :passive_profile_specs),
      base_capability_templates: Application.fetch_env(:arbor_trust, :base_capability_templates),
      infrastructure_auto_prefixes:
        Application.fetch_env(:arbor_trust, :infrastructure_auto_prefixes),
      not_profileable_reasons: Application.fetch_env(:arbor_trust, :not_profileable_reasons),
      capability_profile_overrides:
        Application.fetch_env(:arbor_trust, :capability_profile_overrides)
    }

    Application.put_env(:arbor_trust, :runtime_host, nil)
    Application.put_env(:arbor_trust, :profile_store, mode: :memory)
    Application.put_env(:arbor_trust, :profile_sync_transport, nil)
    Application.put_env(:arbor_trust, :pubsub, nil)
    Application.put_env(:arbor_trust, :base_capability_templates, @base_templates)
    on_exit(fn -> restore_trust_app(originals) end)
    :ok
  end

  test "activation_only starts only the policy host and stays healthy without providers" do
    assert {:ok, _} = restart_trust!(:activation_only, true)

    assert application_child_ids() == MapSet.new([Arbor.Trust.PolicyHost])
    refute_providers()
    refute Process.whereis(Arbor.Trust.ProviderGate)
    assert Arbor.Trust.healthy?()

    assert {:ok, _} = Arbor.Trust.start_link([])
    refute Process.whereis(Arbor.Trust.Manager)

    unknown = "agent_activation_#{System.unique_integer([:positive])}"
    assert Policy.effective_mode(unknown, "arbor://shell/exec/ls") == :ask
    assert Policy.egress_mode(unknown, :external_provider) == :ask
  end

  test "post-start env and action providers cannot weaken an activation-only host" do
    assert {:ok, _} = restart_trust!(:activation_only, true)

    unknown = "agent_frozen_#{System.unique_integer([:positive])}"

    Application.put_env(:arbor_trust, :default_egress_modes, %{external_provider: :allow})
    Application.put_env(:arbor_trust, :security_ceilings, %{"arbor://shell" => :auto})
    Application.put_env(:arbor_trust, :allow_permissive_baseline, true)
    Application.put_env(:arbor_trust, :action_profile_provider, ActionProfileProvider)

    assert Policy.egress_mode(unknown, :external_provider) == :ask
    assert Policy.effective_mode(unknown, "arbor://shell/exec/ls") == :ask

    profile_uris =
      Arbor.Trust.CapabilityProfileRegistry.profiles()
      |> Enum.map(& &1.uri_prefix)

    refute "arbor://action/browser/navigate" in profile_uris
  end

  test ":full with start_children false still starts the policy host" do
    assert {:ok, _} = restart_trust!(:full, false)

    assert application_child_ids() == MapSet.new([Arbor.Trust.PolicyHost])
    refute_providers()
    refute Process.whereis(Arbor.Trust.Supervisor)
    refute Process.whereis(Arbor.Trust.ProviderGate)
    refute Arbor.Trust.healthy?()

    assert {:ok, %{start_profile: :full}} = Arbor.Trust.PolicyHost.snapshot()

    unknown = "agent_full_no_children_#{System.unique_integer([:positive])}"
    assert Policy.effective_mode(unknown, "arbor://shell/exec/ls") == :ask
  end

  test "activation_only with start_children false starts only the policy host" do
    :persistent_term.erase({ActionProfileProvider, :invoked})
    Application.put_env(:arbor_trust, :action_profile_provider, ActionProfileProvider)
    assert {:ok, _} = restart_trust!(:activation_only, false)

    assert application_child_ids() == MapSet.new([Arbor.Trust.PolicyHost])
    refute_providers()

    assert {:ok, %{start_profile: :activation_only, action_profiles_admitted: false}} =
             Arbor.Trust.PolicyHost.snapshot()

    refute :persistent_term.get({ActionProfileProvider, :invoked}, false)

    profile_uris =
      Arbor.Trust.CapabilityProfileRegistry.profiles()
      |> Enum.map(& &1.uri_prefix)

    refute "arbor://action/browser/navigate" in profile_uris
  end

  test "security regression: retained legacy policy never adopts live feature ownership" do
    Application.put_env(:arbor_trust, :feature_domain_owners, %{})
    Application.put_env(:arbor_trust, :security_ceilings, %{"arbor://shell" => :ask})
    Application.put_env(:arbor_trust, :default_egress_modes, %{external_provider: :ask})
    Application.put_env(:arbor_trust, :allow_permissive_baseline, false)
    assert {:ok, _} = restart_trust!(:activation_only, false)
    assert {:ok, original} = PolicyHost.snapshot()

    # Represent the exact pre-feature VM-lifetime claim retained across reload.
    # Test claims are public so the fixture can retain the old map unchanged.
    legacy = Map.delete(original, :feature_domain_owners)
    table = :arbor_trust_policy_host_claim
    assert true = :ets.insert(table, {:claimed, legacy})
    binding = Process.whereis(Arbor.Trust.PolicyHost)
    owner = :ets.info(table, :owner)

    Application.put_env(:arbor_trust, :feature_domain_owners, %{"coding" => :arbor_orchestrator})
    Application.put_env(:arbor_trust, :security_ceilings, %{"arbor://shell" => :auto})
    Application.put_env(:arbor_trust, :default_egress_modes, %{external_provider: :allow})
    Application.put_env(:arbor_trust, :allow_permissive_baseline, true)

    normalized = Map.put(legacy, :feature_domain_owners, %{})
    assert {:ok, ^normalized} = PolicyHost.snapshot()
    assert {:ok, ^normalized} = PolicyHost.snapshot()

    assert CapabilityProfileRegistry.owner_for("arbor://coding/reconciliation/read") ==
             nil

    assert Policy.effective_mode("agent_legacy_claim", "arbor://shell/exec/ls") == :ask
    assert Policy.egress_mode("agent_legacy_claim", :external_provider) == :ask
    assert :ets.lookup(table, :claimed) == [{:claimed, legacy}]
    assert :ets.info(table, :owner) == owner
    assert Process.whereis(Arbor.Trust.PolicyHost) == binding
  end

  test "retained claim without canonical ownership refuses a live policy swap" do
    assert {:ok, _} = restart_trust!(:activation_only, false)
    assert {:ok, original} = PolicyHost.snapshot()

    legacy = Map.delete(original, :canonical_domain_owners)
    table = :arbor_trust_policy_host_claim
    assert true = :ets.insert(table, {:claimed, legacy})

    Application.put_env(:arbor_trust, :canonical_domain_owners, %{
      "shell" => :new_shell_owner
    })

    assert {:error, :unavailable} = PolicyHost.snapshot()
    assert CapabilityProfileRegistry.owner_for("arbor://shell/exec") == nil
    assert :ets.lookup(table, :claimed) == [{:claimed, legacy}]
  end

  test "retained claim without passive catalogue fails closed instead of adopting live data" do
    Application.put_env(:arbor_trust, :passive_profile_specs, @passive_specs)

    Application.put_env(:arbor_trust, :canonical_domain_owners, %{
      "shell" => :arbor_shell,
      "fs" => :arbor_capabilities
    })

    assert {:ok, _} = restart_trust!(:activation_only, false)
    assert {:ok, original} = PolicyHost.snapshot()

    legacy = Map.delete(original, :passive_profile_catalogue)
    table = :arbor_trust_policy_host_claim
    assert true = :ets.insert(table, {:claimed, legacy})

    assert {:error, :unavailable} = PolicyHost.snapshot()
    assert Policy.effective_mode("agent_old_passive_claim", "arbor://shell/exec/ls") == :block
    assert :ets.lookup(table, :claimed) == [{:claimed, legacy}]
  end

  test "retained claim without baseline templates fails closed instead of adopting live data" do
    assert {:ok, _} = restart_trust!(:activation_only, false)
    assert {:ok, original} = PolicyHost.snapshot()

    legacy = Map.delete(original, :base_capability_templates)
    table = :arbor_trust_policy_host_claim
    assert true = :ets.insert(table, {:claimed, legacy})

    Application.put_env(:arbor_trust, :base_capability_templates, [
      %{resource_uri: "arbor://fixture/changed", constraints: %{}}
    ])

    assert {:error, :unavailable} = PolicyHost.snapshot()
    assert {:error, :unavailable} = Arbor.Trust.Config.base_capabilities()
    assert {:error, :unavailable} = Arbor.Trust.Config.generate_capabilities("agent_old_claim")
    assert :ets.lookup(table, :claimed) == [{:claimed, legacy}]
  end

  test "retained claim without optional coverage reasons uses an empty map, not live data" do
    reasons = %{"arbor://egress/disclose" => "original host explanation"}
    Application.put_env(:arbor_trust, :not_profileable_reasons, reasons)
    assert {:ok, _} = restart_trust!(:activation_only, false)
    assert {:ok, %{not_profileable_reasons: ^reasons} = original} = PolicyHost.snapshot()

    legacy = Map.delete(original, :not_profileable_reasons)
    table = :arbor_trust_policy_host_claim
    assert true = :ets.insert(table, {:claimed, legacy})

    Application.put_env(:arbor_trust, :not_profileable_reasons, %{
      "arbor://egress/disclose" => "changed live explanation"
    })

    normalized = Map.put(legacy, :not_profileable_reasons, %{})
    assert {:ok, ^normalized} = PolicyHost.snapshot()

    row =
      CapabilityProfileRegistry.coverage_rows()
      |> Enum.find(&(&1.uri_prefix == "arbor://egress/disclose"))

    assert row.not_profileable_reason =~ "no dedicated risk profile is declared"
    assert :ets.lookup(table, :claimed) == [{:claimed, legacy}]
  end

  test "malformed present coverage reasons make a retained claim unavailable" do
    assert {:ok, _} = restart_trust!(:activation_only, false)
    assert {:ok, original} = PolicyHost.snapshot()

    for malformed <- [nil, %{"arbor://egress/disclose" => "  "}] do
      corrupted = Map.put(original, :not_profileable_reasons, malformed)
      assert true = :ets.insert(:arbor_trust_policy_host_claim, {:claimed, corrupted})
      assert {:error, :unavailable} = PolicyHost.snapshot()
      assert :ets.lookup(:arbor_trust_policy_host_claim, :claimed) == [{:claimed, corrupted}]
    end
  end

  test "security regression: explicit malformed feature ownership is not treated as legacy absence" do
    assert {:ok, _} = restart_trust!(:activation_only, false)
    assert {:ok, original} = PolicyHost.snapshot()
    legacy = Map.delete(original, :feature_domain_owners)

    for bad_owners <- [nil, false, true, [], %{"coding" => nil}, %{coding: :arbor_orchestrator}] do
      corrupted = Map.put(legacy, :feature_domain_owners, bad_owners)
      assert true = :ets.insert(:arbor_trust_policy_host_claim, {:claimed, corrupted})
      assert {:error, :unavailable} = PolicyHost.snapshot()

      assert CapabilityProfileRegistry.owner_for("arbor://coding/reconciliation/read") ==
               nil

      assert Policy.effective_mode("agent_bad_feature_claim", "arbor://shell/exec/ls") == :block
      assert :ets.lookup(:arbor_trust_policy_host_claim, :claimed) == [{:claimed, corrupted}]
    end
  end

  test "security regression: feature-owner app atoms are never loaded by either startup profile" do
    probe = unloaded_feature_owner_probe!()
    owners = %{"coding" => probe}
    canonical = %{"fixture_probe" => probe}
    Application.put_env(:arbor_trust, :feature_domain_owners, owners)
    Application.put_env(:arbor_trust, :canonical_domain_owners, canonical)

    for {profile, action_provider} <- [{:full, nil}, {:activation_only, probe}] do
      Application.put_env(:arbor_trust, :action_profile_provider, action_provider)
      assert {:ok, _} = restart_trust!(profile, false)

      assert {:ok,
              %{
                start_profile: ^profile,
                canonical_domain_owners: ^canonical,
                feature_domain_owners: ^owners,
                action_profiles_admitted: false
              }} = PolicyHost.snapshot()

      assert CapabilityProfileRegistry.owner_for("arbor://coding/reconciliation/read") ==
               probe

      assert CapabilityProfileRegistry.owner_for("arbor://fixture_probe/review") == probe

      _ = CapabilityProfileRegistry.profiles()
      refute_providers()
      assert :code.is_loaded(probe) == false
      refute :persistent_term.get({probe, :loaded}, false)
    end

    # Positive control: the code-path probe is loadable and its callback works.
    assert {:module, ^probe} = Code.ensure_loaded(probe)
    assert :persistent_term.get({probe, :loaded}, false)
  end

  test "full profile admits a preconfigured action provider without provider children" do
    :persistent_term.erase({ActionProfileProvider, :invoked})
    Application.put_env(:arbor_trust, :action_profile_provider, ActionProfileProvider)
    assert {:ok, _} = restart_trust!(:full, false)

    assert application_child_ids() == MapSet.new([Arbor.Trust.PolicyHost])
    refute_providers()
    assert :persistent_term.get({ActionProfileProvider, :invoked}, false)

    assert {:ok, %{start_profile: :full, action_profiles_admitted: true}} =
             Arbor.Trust.PolicyHost.snapshot()

    assert %Arbor.Contracts.Security.CapabilityProfile{
             owner: :arbor_actions,
             uri_prefix: "arbor://action/browser/navigate"
           } =
             Arbor.Trust.CapabilityProfileRegistry.profile_for("arbor://action/browser/navigate")
  end

  test "full profile with start_children true still admits a preconfigured action provider" do
    :persistent_term.erase({ActionProfileProvider, :invoked})
    Application.put_env(:arbor_trust, :action_profile_provider, ActionProfileProvider)
    assert {:ok, _} = restart_trust!(:full, true)

    ids = application_child_ids()
    assert MapSet.member?(ids, Arbor.Trust.PolicyHost)
    assert MapSet.member?(ids, Arbor.Trust.Supervisor)
    assert :persistent_term.get({ActionProfileProvider, :invoked}, false)

    assert {:ok, %{start_profile: :full, action_profiles_admitted: true}} =
             Arbor.Trust.PolicyHost.snapshot()
  end

  test "caller more-specific :auto cannot weaken the frozen shell ceiling" do
    assert {:ok, _} = restart_trust!(:activation_only, true)
    start_memory_profile_stack!()

    agent_id = "agent_ceiling_#{System.unique_integer([:positive])}"
    assert {:ok, _} = Arbor.Trust.create_trust_profile(agent_id)

    {:ok, _} =
      Arbor.Trust.Store.update_profile(agent_id, fn profile ->
        %{
          profile
          | baseline: :ask,
            rules: %{
              "arbor://shell" => :auto,
              "arbor://shell/exec/ls" => :auto
            }
        }
      end)

    assert Policy.effective_mode(agent_id, "arbor://shell/exec/ls",
             security_ceilings: %{"arbor://shell/exec/ls" => :auto}
           ) == :ask

    assert Policy.effective_mode(agent_id, "arbor://shell/exec/ls", security_ceilings: %{}) ==
             :ask
  end

  test "unknown or malformed start profiles fail closed even when start_children is false" do
    Enum.each(@invalid_start_profiles, fn value ->
      Application.put_env(:arbor_trust, :start_children, false)
      put_runtime(start_profile: value)
      _ = stop_trust_application()
      maybe_release_claim()

      assert {:error, {:arbor_trust, {reason, {Arbor.Trust.Application, :start, _}}}} =
               Application.ensure_all_started(:arbor_trust)

      assert reason == {:invalid_start_profile, value}
      refute Process.whereis(Arbor.Trust.ApplicationSupervisor)
    end)
  end

  test "host loss fails closed" do
    assert {:ok, _} = restart_trust!(:activation_only, true)
    _ = stop_trust_application()

    assert Policy.effective_mode("agent_lost", "arbor://shell/exec/ls") == :block
    refute Arbor.Trust.healthy?()
  end

  test "bind rejects a frozen start_profile that does not match the requested profile" do
    assert Code.ensure_loaded?(Arbor.Trust.PolicyHost)
    _ = stop_trust_application()
    maybe_release_claim()

    {:ok, snapshot} = Arbor.Trust.Config.startup_policy_snapshot(:activation_only)
    expected = {:policy_host_profile_mismatch, :activation_only, :full}

    Process.flag(:trap_exit, true)

    assert {:error, ^expected} =
             Arbor.Trust.PolicyHost.start_link(start_profile: :full, snapshot: snapshot)

    receive do
      {:EXIT, _pid, ^expected} -> :ok
    after
      100 -> :ok
    end
  end

  test "preconfigured action provider is not invoked on activation_only" do
    :persistent_term.erase({ActionProfileProvider, :invoked})
    Application.put_env(:arbor_trust, :action_profile_provider, ActionProfileProvider)
    assert {:ok, _} = restart_trust!(:activation_only, true)

    _ = Arbor.Trust.CapabilityProfileRegistry.profiles()
    refute :persistent_term.get({ActionProfileProvider, :invoked}, false)

    profile_uris =
      Arbor.Trust.CapabilityProfileRegistry.profiles()
      |> Enum.map(& &1.uri_prefix)

    refute "arbor://action/browser/navigate" in profile_uris
  end

  test "post-start permissive-baseline env cannot weaken a frozen host" do
    assert {:ok, _} = restart_trust!(:activation_only, true)
    start_memory_profile_stack!()

    agent_id = "agent_baseline_#{System.unique_integer([:positive])}"
    assert {:ok, _} = Arbor.Trust.create_trust_profile(agent_id)

    {:ok, _} =
      Arbor.Trust.Store.update_profile(agent_id, fn profile ->
        %{profile | baseline: :allow, rules: %{}}
      end)

    assert Policy.effective_mode(agent_id, "arbor://code/read") == :block
    Application.put_env(:arbor_trust, :allow_permissive_baseline, true)
    assert Policy.effective_mode(agent_id, "arbor://code/read") == :block
  end

  test "malformed startup egress overrides fail closed" do
    Application.put_env(:arbor_trust, :start_children, true)
    Application.put_env(:arbor_trust, :default_egress_modes, %{external_provider: :not_a_mode})
    put_runtime(start_profile: :activation_only)
    _ = stop_trust_application()
    maybe_release_claim()

    assert {:error, _} = Application.ensure_all_started(:arbor_trust)
    refute Process.whereis(Arbor.Trust.ApplicationSupervisor)
  end

  test "both startup profiles refuse missing, empty, or malformed canonical owners" do
    Application.put_env(:arbor_trust, :action_profile_provider, ActionProfileProvider)

    for profile <- [:full, :activation_only], data <- [:missing, %{}, nil] do
      Application.put_env(:arbor_trust, :start_children, false)
      put_runtime(start_profile: profile)
      _ = stop_trust_application()
      maybe_release_claim()
      :persistent_term.erase({ActionProfileProvider, :invoked})

      case data do
        :missing -> Application.delete_env(:arbor_trust, :canonical_domain_owners)
        value -> Application.put_env(:arbor_trust, :canonical_domain_owners, value)
      end

      assert {:error, _} = Application.ensure_all_started(:arbor_trust)
      refute Process.whereis(Arbor.Trust.ApplicationSupervisor)
      refute Process.whereis(Arbor.Trust.PolicyHost)
      refute_providers()
      refute :persistent_term.get({ActionProfileProvider, :invoked}, false)
    end
  end

  test "both startup profiles reject absent or malformed passive data before claim or providers" do
    Application.put_env(:arbor_trust, :action_profile_provider, ActionProfileProvider)
    Application.put_env(:arbor_trust, :capability_profile_overrides, %{})
    Application.put_env(:arbor_trust, :security_ceilings, %{})

    Application.put_env(:arbor_trust, :canonical_domain_owners, %{
      "shell" => :arbor_shell,
      "fs" => :arbor_capabilities
    })

    invalid = [
      :missing,
      nil,
      %{},
      %{high_risk: [], low_friction: []},
      %{@passive_specs | high_risk: [put_elem(hd(@passive_specs.high_risk), 1, true)]},
      %{
        @passive_specs
        | low_friction: [put_elem(hd(@passive_specs.low_friction), 0, "arbor://shell/")]
      }
    ]

    for profile <- [:full, :activation_only], data <- invalid do
      Application.put_env(:arbor_trust, :start_children, true)
      put_runtime(start_profile: profile)
      _ = stop_trust_application()
      maybe_release_claim()
      :persistent_term.erase({ActionProfileProvider, :invoked})

      case data do
        :missing -> Application.delete_env(:arbor_trust, :passive_profile_specs)
        value -> Application.put_env(:arbor_trust, :passive_profile_specs, value)
      end

      assert {:error, _} = Application.ensure_all_started(:arbor_trust)
      refute Process.whereis(Arbor.Trust.ApplicationSupervisor)
      refute Process.whereis(PolicyHost)
      refute_providers()
      refute :persistent_term.get({ActionProfileProvider, :invoked}, false)

      case :ets.whereis(:arbor_trust_policy_host_claim) do
        :undefined -> :ok
        table -> assert :ets.lookup(table, :claimed) == []
      end
    end
  end

  test "both startup profiles reject absent or malformed baseline templates before claim or providers" do
    Application.put_env(:arbor_trust, :action_profile_provider, ActionProfileProvider)
    first = hd(@base_templates)

    invalid = [
      :missing,
      nil,
      [],
      [first | :improper_tail],
      [first, first],
      [%{resource_uri: "not-a-capability-uri", constraints: %{}}],
      [%{resource_uri: "arbor://code/read/self/*", constraints: []}],
      [%{resource_uri: "arbor://code/read/self/*", constraints: %{rate_limit: 0}}]
    ]

    for profile <- [:full, :activation_only], data <- invalid do
      Application.put_env(:arbor_trust, :start_children, true)
      put_runtime(start_profile: profile)
      _ = stop_trust_application()
      maybe_release_claim()
      :persistent_term.erase({ActionProfileProvider, :invoked})

      case data do
        :missing -> Application.delete_env(:arbor_trust, :base_capability_templates)
        value -> Application.put_env(:arbor_trust, :base_capability_templates, value)
      end

      assert {:error, _} = Application.ensure_all_started(:arbor_trust)
      refute Process.whereis(Arbor.Trust.ApplicationSupervisor)
      refute Process.whereis(PolicyHost)
      refute_providers()
      refute :persistent_term.get({ActionProfileProvider, :invoked}, false)

      case :ets.whereis(:arbor_trust_policy_host_claim) do
        :undefined -> :ok
        table -> assert :ets.lookup(table, :claimed) == []
      end
    end
  end

  test "baseline grant templates stay frozen while the direct host data changes" do
    assert {:ok, _} = restart_trust!(:activation_only, false)
    assert {:ok, %{base_capability_templates: @base_templates} = frozen} = PolicyHost.snapshot()

    Application.put_env(:arbor_trust, :base_capability_templates, [
      %{resource_uri: "arbor://fixture/changed", constraints: %{rate_limit: 1}}
    ])

    assert {:ok, ^frozen} = PolicyHost.snapshot()
    assert {:ok, @base_templates} = Arbor.Trust.Config.base_capabilities()
    assert {:ok, expanded} = Arbor.Trust.Config.generate_capabilities("agent_frozen")

    assert Enum.map(expanded, & &1.resource_uri) == [
             "arbor://code/read/agent_frozen/*",
             "arbor://consensus/propose/agent_frozen",
             "arbor://agent/profile/agent_frozen/*",
             "arbor://comms/notify/session"
           ]

    assert Enum.map(expanded, & &1.constraints) == Enum.map(@base_templates, & &1.constraints)
    assert Enum.all?(expanded, &(&1.metadata.source == :trust_baseline))
  end

  test "both startup profiles refuse missing or malformed infrastructure-auto prefixes before providers" do
    Application.put_env(:arbor_trust, :action_profile_provider, ActionProfileProvider)

    for profile <- [:full, :activation_only],
        data <- [
          :missing,
          nil,
          %{},
          [@discover_tools | :improper_tail],
          [@discover_tools, @discover_tools]
        ] do
      Application.put_env(:arbor_trust, :start_children, true)
      put_runtime(start_profile: profile)
      _ = stop_trust_application()
      maybe_release_claim()
      :persistent_term.erase({ActionProfileProvider, :invoked})

      case data do
        :missing -> Application.delete_env(:arbor_trust, :infrastructure_auto_prefixes)
        value -> Application.put_env(:arbor_trust, :infrastructure_auto_prefixes, value)
      end

      assert {:error, _} = Application.ensure_all_started(:arbor_trust)
      refute Process.whereis(Arbor.Trust.ApplicationSupervisor)
      refute Process.whereis(PolicyHost)
      refute_providers()
      refute :persistent_term.get({ActionProfileProvider, :invoked}, false)

      case :ets.whereis(:arbor_trust_policy_host_claim) do
        :undefined -> :ok
        table -> assert :ets.lookup(table, :claimed) == []
      end
    end
  end

  test "an explicit empty list denies infrastructure auto while a frozen host list preserves it" do
    for profile <- [:full, :activation_only] do
      Application.put_env(:arbor_trust, :infrastructure_auto_prefixes, [])
      assert {:ok, _} = restart_trust!(profile, false)
      assert {:ok, %{infrastructure_auto_prefixes: []} = empty_host} = PolicyHost.snapshot()
      assert Policy.effective_mode("agent_empty_prefixes", @discover_tools) == :ask

      Application.put_env(:arbor_trust, :infrastructure_auto_prefixes, [@discover_tools])
      assert {:ok, ^empty_host} = PolicyHost.snapshot()

      assert Policy.effective_mode("agent_empty_prefixes", @discover_tools,
               infrastructure_auto_prefixes: [@discover_tools]
             ) == :ask

      assert Policy.effective_mode("agent_empty_prefixes", @discover_tools,
               infrastructure_auto_prefixes: %{}
             ) == :ask

      assert {:ok, _} = restart_trust!(profile, false)

      assert {:ok, %{infrastructure_auto_prefixes: [@discover_tools]} = granted_host} =
               PolicyHost.snapshot()

      assert Policy.effective_mode("agent_product_prefix", @discover_tools) == :auto

      Application.put_env(:arbor_trust, :infrastructure_auto_prefixes, [])
      assert {:ok, ^granted_host} = PolicyHost.snapshot()
      assert Policy.effective_mode("agent_product_prefix", @discover_tools) == :auto
    end
  end

  test "a retained claim without the new prefix field refuses live policy substitution" do
    Application.put_env(:arbor_trust, :infrastructure_auto_prefixes, [])
    assert {:ok, _} = restart_trust!(:activation_only, false)
    assert {:ok, original} = PolicyHost.snapshot()

    legacy = Map.delete(original, :infrastructure_auto_prefixes)
    table = :arbor_trust_policy_host_claim
    assert true = :ets.insert(table, {:claimed, legacy})
    Application.put_env(:arbor_trust, :infrastructure_auto_prefixes, [@discover_tools])

    assert {:error, :unavailable} = PolicyHost.snapshot()
    assert Policy.effective_mode("agent_old_prefix_claim", @discover_tools) == :block
    assert :ets.lookup(table, :claimed) == [{:claimed, legacy}]
  end

  test "a malformed prefix field in a retained claim is unavailable" do
    Application.put_env(:arbor_trust, :infrastructure_auto_prefixes, [@discover_tools])
    assert {:ok, _} = restart_trust!(:activation_only, false)
    assert {:ok, original} = PolicyHost.snapshot()

    for invalid <- [nil, [@discover_tools, @discover_tools], ["arbor://agent/discover_tools/*"]] do
      corrupted = Map.put(original, :infrastructure_auto_prefixes, invalid)
      assert true = :ets.insert(:arbor_trust_policy_host_claim, {:claimed, corrupted})
      assert {:error, :unavailable} = PolicyHost.snapshot()
      assert Policy.effective_mode("agent_bad_prefix_claim", @discover_tools) == :block
      assert :ets.lookup(:arbor_trust_policy_host_claim, :claimed) == [{:claimed, corrupted}]
    end
  end

  test "both startup profiles reject malformed configured coverage reasons before claiming policy" do
    malformed = [nil, [], %{"arbor://egress/*" => "wildcard reason"}]

    for profile <- [:full, :activation_only], reasons <- malformed do
      Application.put_env(:arbor_trust, :not_profileable_reasons, reasons)
      assert {:error, _} = restart_trust!(profile, false)
      refute Process.whereis(Arbor.Trust.ApplicationSupervisor)
      refute Process.whereis(PolicyHost)

      case :ets.whereis(:arbor_trust_policy_host_claim) do
        :undefined -> :ok
        table -> assert :ets.lookup(table, :claimed) == []
      end
    end
  end

  test "passive profiles and ceilings stay frozen while direct helpers reread overrides" do
    Application.put_env(:arbor_trust, :passive_profile_specs, @passive_specs)

    Application.put_env(:arbor_trust, :canonical_domain_owners, %{
      "shell" => :arbor_shell,
      "fs" => :arbor_capabilities
    })

    Application.put_env(:arbor_trust, :action_profile_provider, nil)
    Application.put_env(:arbor_trust, :capability_profile_overrides, %{})
    Application.put_env(:arbor_trust, :security_ceilings, %{})

    assert {:ok, _} = restart_trust!(:activation_only, false)
    assert {:ok, frozen} = PolicyHost.snapshot()
    assert frozen.security_ceilings["arbor://shell"] == :ask

    assert [%{default_approval: :require_human}] = frozen.passive_profile_catalogue.high_risk

    assert %{default_approval: :require_human} =
             CapabilityProfileRegistry.profile_for("arbor://shell/exec/ls")

    Application.put_env(:arbor_trust, :capability_profile_overrides, %{
      "arbor://shell/" => %{default_approval: :forbid}
    })

    assert CapabilityRiskProfiles.security_ceilings()["arbor://shell"] == :block

    assert %{default_approval: :forbid} =
             Enum.find(CapabilityRiskProfiles.profiles(), &(&1.uri_prefix == "arbor://shell"))

    assert {:ok, ^frozen} = PolicyHost.snapshot()

    assert %{default_approval: :require_human} =
             CapabilityProfileRegistry.profile_for("arbor://shell/exec/ls")

    assert Policy.effective_mode("agent_frozen_passive", "arbor://shell/exec/ls") == :ask
  end

  test "security regression: startup default_egress_modes rejects keys outside Classification.egress_tiers/0" do
    Enum.each([%{cloud: :allow}, %{"not_a_tier" => :ask}], fn overrides ->
      Application.put_env(:arbor_trust, :start_children, true)
      Application.put_env(:arbor_trust, :default_egress_modes, overrides)
      put_runtime(start_profile: :activation_only)
      _ = stop_trust_application()
      maybe_release_claim()

      assert {:error, _} = Application.ensure_all_started(:arbor_trust)
      refute Process.whereis(Arbor.Trust.ApplicationSupervisor)
    end)
  end

  test "security regression: arbor_trust required runtime applications omit persistence and pubsub" do
    applications = Application.spec(:arbor_trust, :applications) || []
    optional = Application.spec(:arbor_trust, :optional_applications) || []
    included = Application.spec(:arbor_trust, :included_applications) || []

    assert MapSet.new(applications -- optional) ==
             MapSet.new([
               :arbor_capabilities,
               :arbor_kernel,
               :arbor_support,
               :elixir,
               :jason,
               :kernel,
               :logger,
               :stdlib,
               :telemetry
             ])

    Enum.each(
      [
        :arbor_persistence_host,
        :arbor_persistence,
        :arbor_persistence_sql,
        :arbor_persistence_eventstore,
        :ecto,
        :ecto_sql,
        :postgrex,
        :exqlite,
        :sqlite_vec,
        :pgvector,
        :stream_data,
        :mox
      ],
      fn app ->
        refute app in applications
        refute app in optional
        refute app in included
      end
    )

    assert optional == [:phoenix_pubsub]
    assert :phoenix_pubsub in applications
    assert included == []
  end

  test "caller egress_mode cannot weaken authorize_egress or authorize" do
    previous_enforcing = Application.get_env(:arbor_capabilities, :egress_gate_enforcing)
    Application.put_env(:arbor_capabilities, :egress_gate_enforcing, true)

    on_exit(fn ->
      restore_security_env(:egress_gate_enforcing, previous_enforcing)
    end)

    assert {:ok, _} = restart_trust!(:activation_only, true)
    unknown = "agent_egress_#{System.unique_integer([:positive])}"

    # egress_taint: :trusted isolates the standing layer; a missing taint is
    # decided as :untrusted by the kernel (Imp review D3).
    assert Arbor.Trust.authorize_egress(unknown, :external_provider,
             egress_mode: :auto,
             egress_taint: :trusted
           ) == {:requires_approval, :egress}

    assert {:error, :malformed_policy_opts} =
             Arbor.Trust.authorize(unknown, "arbor://ai/generate", :execute,
               egress_tier: :external_provider,
               egress_mode: :bogus
             )
  end

  test "security regression: unknown egress tiers fail closed before Security" do
    previous_enforcing = Application.get_env(:arbor_capabilities, :egress_gate_enforcing)
    Application.put_env(:arbor_capabilities, :egress_gate_enforcing, true)

    on_exit(fn ->
      restore_security_env(:egress_gate_enforcing, previous_enforcing)
    end)

    assert {:ok, _} = restart_trust!(:activation_only, true)
    unknown = "agent_unknown_tier_#{System.unique_integer([:positive])}"
    valid = MapSet.new(Classification.egress_tiers())

    Enum.each(@unknown_egress_tiers, fn tier ->
      refute MapSet.member?(valid, tier)

      assert {:error, {:egress_blocked, ^tier, :malformed_policy_opts}} =
               Arbor.Trust.authorize_egress(unknown, tier)

      assert {:error, :malformed_policy_opts} =
               Arbor.Trust.authorize(unknown, "arbor://ai/generate", :execute,
                 egress_tier: tier,
                 verify_identity: false
               )
    end)
  end

  test "security regression: valid caller :auto cannot relax frozen :ask through authorize/4" do
    previous = %{
      enforcing: Application.get_env(:arbor_capabilities, :egress_gate_enforcing),
      escalation: Application.get_env(:arbor_capabilities, :consensus_escalation_enabled),
      module: Application.get_env(:arbor_capabilities, :consensus_module),
      router: Application.get_env(:arbor_capabilities, :use_interaction_router_for_approval)
    }

    Application.put_env(:arbor_capabilities, :egress_gate_enforcing, true)
    Application.put_env(:arbor_capabilities, :consensus_escalation_enabled, true)
    Application.put_env(:arbor_capabilities, :consensus_module, MockConsensus)
    Application.put_env(:arbor_capabilities, :use_interaction_router_for_approval, false)

    on_exit(fn ->
      restore_security_env(:egress_gate_enforcing, previous.enforcing)
      restore_security_env(:consensus_escalation_enabled, previous.escalation)
      restore_security_env(:consensus_module, previous.module)
      restore_security_env(:use_interaction_router_for_approval, previous.router)
    end)

    ensure_security_children()
    assert {:ok, _} = restart_trust!(:activation_only, true)
    start_memory_profile_stack!()
    {_identity, actor_authority} = actor_authority!()

    agent_id = "agent_auto_tighten_#{System.unique_integer([:positive])}"
    resource = "arbor://ai/generate"
    assert {:ok, _} = Arbor.Trust.create_trust_profile(agent_id)

    {:ok, _} =
      Arbor.Trust.Store.update_profile(agent_id, fn profile ->
        %{
          profile
          | baseline: :ask,
            rules: %{resource => :auto},
            egress_modes: %{external_provider: :ask}
        }
      end)

    {:ok, _cap} =
      Arbor.Security.grant(
        principal: agent_id,
        resource: resource,
        actor_authority: actor_authority
      )

    assert {:ok, tightened} =
             Policy.tighten_public_opts(agent_id,
               egress_tier: :external_provider,
               egress_mode: :auto
             )

    assert tightened[:egress_mode] == :ask

    assert {:error, {:pending_approval, _proposal_id}} =
             Arbor.Trust.authorize(agent_id, resource, :execute,
               egress_tier: :external_provider,
               egress_mode: :auto,
               egress_taint: :trusted,
               verify_identity: false
             )
  end

  test "malformed ceiling and permissive opts fail closed" do
    assert {:ok, _} = restart_trust!(:activation_only, true)
    unknown = "agent_opts_#{System.unique_integer([:positive])}"

    assert Policy.effective_mode(unknown, "arbor://shell/exec/ls", security_ceilings: :not_a_map) ==
             :block

    assert Policy.effective_mode(unknown, "arbor://shell/exec/ls",
             allow_permissive_baseline: :yes
           ) == :block

    assert {:error, {:egress_blocked, :external_provider, :malformed_policy_opts}} =
             Arbor.Trust.authorize_egress(unknown, :external_provider, egress_mode: :invalid)
  end

  test "security regression: malformed option containers return typed closed outcomes" do
    assert {:ok, _} = restart_trust!(:activation_only, true)
    unknown = "agent_malformed_opts_#{System.unique_integer([:positive])}"
    resource = "arbor://ai/generate"

    Enum.each(@malformed_policy_opt_containers, fn opts ->
      assert {:error, {:egress_blocked, :external_provider, :malformed_policy_opts}} =
               Arbor.Trust.authorize_egress(unknown, :external_provider, opts)

      assert {:error, :malformed_policy_opts} =
               Arbor.Trust.authorize(unknown, resource, :execute, opts)
    end)

    assert %{
             resource_uri: ^resource,
             error: :malformed_policy_opts,
             effective_mode: :block
           } = Policy.explain(unknown, resource, %{egress_mode: :auto})

    assert %{
             resource_uri: ^resource,
             error: :malformed_policy_opts,
             effective_mode: :block
           } = Policy.explain(unknown, resource, egress_tier: :cloud)
  end

  test "security regression: :absent egress tier fails closed before Security" do
    previous_enforcing = Application.get_env(:arbor_capabilities, :egress_gate_enforcing)
    Application.put_env(:arbor_capabilities, :egress_gate_enforcing, true)

    on_exit(fn ->
      restore_security_env(:egress_gate_enforcing, previous_enforcing)
    end)

    assert {:ok, _} = restart_trust!(:activation_only, true)
    unknown = "agent_absent_tier_#{System.unique_integer([:positive])}"

    refute :absent in Classification.egress_tiers()

    assert {:error, {:egress_blocked, :absent, :malformed_policy_opts}} =
             Arbor.Trust.authorize_egress(unknown, :absent)

    assert {:error, :malformed_policy_opts} =
             Arbor.Trust.authorize(unknown, "arbor://ai/generate", :execute,
               egress_tier: :absent,
               verify_identity: false
             )
  end

  test "security regression: supplied :absent and malformed proper-keyword values fail closed" do
    previous_enforcing = Application.get_env(:arbor_capabilities, :egress_gate_enforcing)
    Application.put_env(:arbor_capabilities, :egress_gate_enforcing, true)

    on_exit(fn ->
      restore_security_env(:egress_gate_enforcing, previous_enforcing)
    end)

    assert {:ok, _} = restart_trust!(:activation_only, true)
    unknown = "agent_absent_opts_#{System.unique_integer([:positive])}"
    resource = "arbor://ai/generate"

    Enum.each(@malformed_proper_keyword_opts, fn opts ->
      assert {:error, :malformed_policy_opts} =
               Arbor.Trust.authorize(
                 unknown,
                 resource,
                 :execute,
                 opts ++ [verify_identity: false]
               )

      unless opts == [egress_tier: :absent] do
        assert {:error, {:egress_blocked, :external_provider, :malformed_policy_opts}} =
                 Arbor.Trust.authorize_egress(unknown, :external_provider, opts)
      end

      assert Policy.effective_mode(unknown, resource, opts) == :block

      assert %{error: :malformed_policy_opts, effective_mode: :block} =
               Policy.explain(unknown, resource, opts)
    end)

    assert Policy.effective_mode(unknown, "arbor://shell/exec/ls") == :ask

    assert Policy.effective_mode(unknown, "arbor://shell/exec/ls", security_ceilings: %{}) ==
             :ask

    assert Policy.effective_mode(unknown, "arbor://shell/exec/ls",
             allow_permissive_baseline: false
           ) == :ask

    assert Arbor.Trust.authorize_egress(unknown, :external_provider, egress_taint: :trusted) ==
             {:requires_approval, :egress}

    assert Policy.tighten_public_opts(unknown, []) == {:ok, []}
  end

  defp unloaded_feature_owner_probe! do
    probe = :arbor_trust_feature_owner_load_probe
    assert :code.is_loaded(probe) == false
    :persistent_term.erase({probe, :loaded})

    root =
      Path.join(System.tmp_dir!(), "trust-feature-owner-#{System.unique_integer([:positive])}")

    File.mkdir_p!(root)

    # Fixed literal Erlang forms compile without loading the module. Its
    # on_load callback witnesses even a discarded Code.ensure_loaded? attempt.
    forms = [
      {:attribute, 1, :module, probe},
      {:attribute, 1, :on_load, {:loaded, 0}},
      {:attribute, 1, :export, [loaded: 0, action_namespace_capability_profiles: 0]},
      {:function, 1, :loaded, 0,
       [
         {:clause, 1, [], [],
          [
            {:call, 1, {:remote, 1, {:atom, 1, :persistent_term}, {:atom, 1, :put}},
             [{:tuple, 1, [{:atom, 1, probe}, {:atom, 1, :loaded}]}, {:atom, 1, true}]},
            {:atom, 1, :ok}
          ]}
       ]},
      {:function, 1, :action_namespace_capability_profiles, 0, [{:clause, 1, [], [], [{nil, 1}]}]}
    ]

    {:ok, ^probe, beam} = :compile.forms(forms, [:binary, :return_errors])
    File.write!(Path.join(root, Atom.to_string(probe) <> ".beam"), beam)
    assert true = :code.add_patha(String.to_charlist(root))

    on_exit(fn ->
      :code.del_path(String.to_charlist(root))
      :code.purge(probe)
      :code.delete(probe)
      :persistent_term.erase({probe, :loaded})
      File.rm_rf!(root)
    end)

    probe
  end

  defp start_memory_profile_stack! do
    stop_named(Arbor.Trust.Manager)
    stop_named(Arbor.Trust.Store)
    delete_profile_cache()

    start_supervised!({Arbor.Trust.Store, [persistence: :memory]})

    start_supervised!(
      {Arbor.Trust.Manager, [circuit_breaker: false, decay: false, event_store: false]}
    )

    on_exit(fn ->
      stop_named(Arbor.Trust.Manager)
      stop_named(Arbor.Trust.Store)
      delete_profile_cache()
    end)

    :ok
  end

  defp stop_named(name) when is_atom(name) do
    case Process.whereis(name) do
      pid when is_pid(pid) ->
        GenServer.stop(pid)

      _ ->
        :ok
    end
  catch
    :exit, _ -> :ok
  end

  defp delete_profile_cache do
    if :ets.info(:trust_profile_cache) != :undefined do
      :ets.delete(:trust_profile_cache)
    end

    :ok
  end

  defp ensure_security_children do
    ensure_started(Arbor.Security.Identity.Registry)
    ensure_started(Arbor.Security.SystemAuthority)
    ensure_started(Arbor.Security.CapabilityStore)
    ensure_started(Arbor.Security.Reflex.Registry)
    ensure_started(Arbor.Security.Constraint.RateLimiter)
  end

  defp ensure_started(module, opts \\ []) do
    if Process.whereis(module) do
      :already_running
    else
      start_supervised!({module, opts})
    end
  end

  defp restart_trust!(profile, start_children) do
    Application.put_env(:arbor_trust, :start_children, start_children)
    put_runtime(start_profile: profile)
    _ = stop_trust_application()
    maybe_release_claim()
    Application.ensure_all_started(:arbor_trust)
  end

  defp put_runtime(updates) do
    current = Application.get_env(:arbor_trust, :runtime, []) || []
    value = Enum.reduce(updates, current, fn {key, item}, acc -> Keyword.put(acc, key, item) end)
    Application.put_env(:arbor_trust, :runtime, value)
  end

  defp application_child_ids do
    Arbor.Trust.ApplicationSupervisor
    |> Supervisor.which_children()
    |> Enum.map(&elem(&1, 0))
    |> MapSet.new()
  end

  defp refute_providers do
    Enum.each(@provider_names, fn name ->
      refute Process.whereis(name)
    end)
  end

  defp maybe_release_claim do
    if function_exported?(Arbor.Trust.PolicyHost, :release_claim, 0) do
      Arbor.Trust.PolicyHost.release_claim()
    end
  end

  defp restore_trust_app(originals) do
    _ = stop_trust_application()
    maybe_release_claim()
    :persistent_term.erase({ActionProfileProvider, :invoked})

    restore_env(:start_children, originals.start_children)
    restore_env(:security_ceilings, originals.security_ceilings)
    restore_env(:default_egress_modes, originals.default_egress_modes)
    restore_env(:allow_permissive_baseline, originals.allow_permissive_baseline)
    restore_env(:action_profile_provider, originals.action_profile_provider)

    case originals.passive_profile_specs do
      {:ok, value} -> Application.put_env(:arbor_trust, :passive_profile_specs, value)
      :error -> Application.delete_env(:arbor_trust, :passive_profile_specs)
    end

    case originals.base_capability_templates do
      {:ok, value} -> Application.put_env(:arbor_trust, :base_capability_templates, value)
      :error -> Application.delete_env(:arbor_trust, :base_capability_templates)
    end

    case originals.infrastructure_auto_prefixes do
      {:ok, value} -> Application.put_env(:arbor_trust, :infrastructure_auto_prefixes, value)
      :error -> Application.delete_env(:arbor_trust, :infrastructure_auto_prefixes)
    end

    case originals.not_profileable_reasons do
      {:ok, value} -> Application.put_env(:arbor_trust, :not_profileable_reasons, value)
      :error -> Application.delete_env(:arbor_trust, :not_profileable_reasons)
    end

    case originals.capability_profile_overrides do
      {:ok, value} -> Application.put_env(:arbor_trust, :capability_profile_overrides, value)
      :error -> Application.delete_env(:arbor_trust, :capability_profile_overrides)
    end

    case originals.canonical_domain_owners do
      {:ok, value} -> Application.put_env(:arbor_trust, :canonical_domain_owners, value)
      :error -> Application.delete_env(:arbor_trust, :canonical_domain_owners)
    end

    case originals.feature_domain_owners do
      {:ok, value} -> Application.put_env(:arbor_trust, :feature_domain_owners, value)
      :error -> Application.delete_env(:arbor_trust, :feature_domain_owners)
    end

    for key <- [:runtime, :runtime_host, :profile_store, :profile_sync_transport, :pubsub] do
      case Map.fetch!(originals, key) do
        {:ok, value} -> Application.put_env(:arbor_trust, key, value)
        :error -> Application.delete_env(:arbor_trust, key)
      end
    end

    {:ok, _} = Application.ensure_all_started(:arbor_trust)
    :ok
  end

  defp restore_env(key, nil), do: Application.delete_env(:arbor_trust, key)
  defp restore_env(key, value), do: Application.put_env(:arbor_trust, key, value)

  defp restore_security_env(key, nil), do: Application.delete_env(:arbor_capabilities, key)
  defp restore_security_env(key, value), do: Application.put_env(:arbor_capabilities, key, value)
end
