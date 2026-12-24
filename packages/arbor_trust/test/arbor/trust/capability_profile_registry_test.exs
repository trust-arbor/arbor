defmodule Arbor.Trust.CapabilityProfileRegistryTest do
  use ExUnit.Case, async: false

  alias Arbor.Contracts.Security.{CapabilityProfile, CapabilityUri}
  alias Arbor.Trust.{CapabilityProfileRegistry, PolicyHost}

  import Arbor.Trust.TestHelpers, only: [stop_trust_application: 0]

  @moduletag :fast

  @probe_reason "owned by arbor_llm; the exact OpenCode Zen probe URI requires an explicit " <>
                  "direct human :execute grant, with no Trust standing profile or automatic " <>
                  "grant; the Agent host revalidates the human key and grant before each " <>
                  "model dispatch"

  defmodule ActionProfileProvider do
    def action_namespace_capability_profiles do
      [
        CapabilityProfile.new!(%{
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

  defmodule FeaturePrefixProvider do
    def capability_uri_prefixes, do: ["arbor://fixture_feature/review"]
  end

  defmodule DisclosurePrefixProvider do
    def capability_uri_prefixes,
      do: ["arbor://egress/disclose/export", "arbor://egress/disclosed"]
  end

  setup do
    originals = %{
      provider: Application.get_env(:arbor_trust, :action_profile_provider),
      feature_owners: Application.fetch_env(:arbor_trust, :feature_domain_owners),
      canonical_owners: Application.fetch_env(:arbor_trust, :canonical_domain_owners),
      not_profileable_reasons: Application.fetch_env(:arbor_trust, :not_profileable_reasons),
      start_children: Application.get_env(:arbor_trust, :start_children),
      runtime: Application.fetch_env(:arbor_trust, :runtime),
      runtime_host: Application.fetch_env(:arbor_trust, :runtime_host)
    }

    on_exit(fn ->
      restore_env(:action_profile_provider, originals.provider)
      restore_env(:start_children, originals.start_children)

      case originals.feature_owners do
        {:ok, value} -> Application.put_env(:arbor_trust, :feature_domain_owners, value)
        :error -> Application.delete_env(:arbor_trust, :feature_domain_owners)
      end

      case originals.canonical_owners do
        {:ok, value} -> Application.put_env(:arbor_trust, :canonical_domain_owners, value)
        :error -> Application.delete_env(:arbor_trust, :canonical_domain_owners)
      end

      case originals.not_profileable_reasons do
        {:ok, value} -> Application.put_env(:arbor_trust, :not_profileable_reasons, value)
        :error -> Application.delete_env(:arbor_trust, :not_profileable_reasons)
      end

      for key <- [:runtime, :runtime_host] do
        case Map.fetch!(originals, key) do
          {:ok, value} -> Application.put_env(:arbor_trust, key, value)
          :error -> Application.delete_env(:arbor_trust, key)
        end
      end

      rebind_trust!()
    end)

    Application.put_env(:arbor_trust, :runtime_host, nil)
    Application.put_env(:arbor_trust, :action_profile_provider, nil)
    rebind_trust!(:full, false)
    :ok
  end

  describe "coverage_rows/0" do
    test "every canonical registered prefix has a profile or explicit owner/reason row" do
      assert CapabilityProfileRegistry.coverage_complete?()
      assert CapabilityProfileRegistry.coverage_gaps() == []
    end

    test "the exact OpenCode Zen probe has its library owner and no standing profile" do
      rows = Map.new(CapabilityProfileRegistry.coverage_rows(), &{&1.uri_prefix, &1})

      assert %{
               owner: :arbor_llm,
               profile: nil,
               not_profileable_reason: @probe_reason
             } = Map.fetch!(rows, "arbor://llm/opencode_zen/probe")
    end

    test "high-risk registered prefixes resolve to contract profiles" do
      assert %CapabilityProfile{owner: :arbor_shell, uri_prefix: "arbor://shell"} =
               CapabilityProfileRegistry.profile_for("arbor://shell/exec")

      assert %CapabilityProfile{owner: :arbor_capabilities, uri_prefix: "arbor://fs/write"} =
               CapabilityProfileRegistry.profile_for("arbor://fs/write")
    end

    test "non-profiled registered prefixes carry owning library annotations" do
      rows = Map.new(CapabilityProfileRegistry.coverage_rows(), &{&1.uri_prefix, &1})

      assert rows["arbor://persistence/read"].owner == :arbor_persistence_host
      assert rows["arbor://persistence/read"].profile == nil

      assert rows["arbor://persistence/read"].not_profileable_reason =~
               "owned by arbor_persistence"
    end

    test "absent action provider annotates arbor://action ownership without granting a profile" do
      assert CapabilityProfileRegistry.owner_for("arbor://action/browser/navigate") ==
               :arbor_actions

      assert CapabilityProfileRegistry.profile_for("arbor://action/browser/navigate") == nil
      assert CapabilityProfileRegistry.owner_for("arbor://agent/action") == :arbor_agent
      assert CapabilityProfileRegistry.owner_for("arbor://identity/alias") == :arbor_agent
      assert CapabilityProfileRegistry.coverage_complete?()
      assert CapabilityProfileRegistry.coverage_gaps() == []
    end

    test "runtime action profile provider participates in profile resolution after host rebind" do
      Application.put_env(:arbor_trust, :action_profile_provider, ActionProfileProvider)
      rebind_trust!(:full, false)

      assert %CapabilityProfile{
               owner: :arbor_actions,
               uri_prefix: "arbor://action/browser/navigate",
               effect_class: :read
             } = CapabilityProfileRegistry.profile_for("arbor://action/browser/navigate")

      profile_uris =
        CapabilityProfileRegistry.profiles()
        |> Enum.map(& &1.uri_prefix)

      assert "arbor://action/browser/navigate" in profile_uris
    end
  end

  describe "profile_for/1" do
    test "preserves canonical selection while skipping cross-domain matcher calls" do
      profiles = CapabilityProfileRegistry.profiles()
      assert length(profiles) > 20

      uris =
        profiles
        |> Enum.flat_map(fn %{uri_prefix: prefix} ->
          [
            prefix,
            prefix <> "/",
            prefix <> "/resource",
            prefix <> "/resource/child",
            prefix <> "er",
            prefix <> "/**",
            prefix <> "/*",
            prefix <> "//resource"
          ]
        end)
        |> Enum.concat([
          "arbor://**",
          "arbor://**/",
          "arbor://*",
          "arbor://fs",
          "arbor://fs/read/**",
          "arbor://fs/reader",
          "arbor://f*/read",
          "arbor://filesystem/read",
          "arbor:///fs/read",
          "arbor://",
          "arbor://invalid/READ",
          "other://fs/read",
          "arbor://external/path",
          ""
        ])
        |> Enum.uniq()
        |> Enum.sort()

      reference = Enum.map(uris, &full_scan_profile_for(&1, profiles))

      {selected, matcher_calls} =
        observe_matcher_calls(fn -> Enum.map(uris, &CapabilityProfileRegistry.profile_for/1) end)

      assert selected == reference
      assert matcher_calls < div(length(profiles) * length(uris), 2)
    end
  end

  describe "host-owned not-profileable coverage reasons" do
    test "an absent optional map uses the generic owner annotation" do
      Application.delete_env(:arbor_trust, :not_profileable_reasons)
      rebind_trust!()

      rows = Map.new(CapabilityProfileRegistry.coverage_rows(), &{&1.uri_prefix, &1})
      row = rows["arbor://egress/disclose"]

      assert row.owner == :arbor_capabilities
      assert row.profile == nil
      assert row.not_profileable_reason =~ "no dedicated risk profile is declared"
      refute row.not_profileable_reason =~ "interactive-disclosure"
    end

    test "a configured reason covers its URI and children but not a sibling" do
      reason = "host supplied disclosure coverage explanation"

      Application.put_env(:arbor_trust, :not_profileable_reasons, %{
        "arbor://egress/disclose" => reason
      })

      rebind_trust!()
      refute Process.whereis(Arbor.Security.UriRegistry)

      start_supervised!(
        {Arbor.Security.UriRegistry,
         start_profile: :full,
         registration_providers: [DisclosurePrefixProvider],
         bootstrap_providers: [DisclosurePrefixProvider]}
      )

      rows = Map.new(CapabilityProfileRegistry.coverage_rows(), &{&1.uri_prefix, &1})

      assert rows["arbor://egress/disclose"].not_profileable_reason == reason
      assert rows["arbor://egress/disclose/export"].not_profileable_reason == reason

      assert rows["arbor://egress/disclosed"].not_profileable_reason =~
               "no dedicated risk profile is declared"
    end

    test "the most specific configured prefix supplies a child's reason" do
      Application.put_env(:arbor_trust, :not_profileable_reasons, %{
        "arbor://egress/disclose" => "parent explanation",
        "arbor://egress/disclose/export" => "child explanation"
      })

      rebind_trust!()
      refute Process.whereis(Arbor.Security.UriRegistry)

      start_supervised!(
        {Arbor.Security.UriRegistry,
         start_profile: :full,
         registration_providers: [DisclosurePrefixProvider],
         bootstrap_providers: [DisclosurePrefixProvider]}
      )

      rows = Map.new(CapabilityProfileRegistry.coverage_rows(), &{&1.uri_prefix, &1})
      assert rows["arbor://egress/disclose"].not_profileable_reason == "parent explanation"

      assert rows["arbor://egress/disclose/export"].not_profileable_reason ==
               "child explanation"
    end

    test "both startup profiles freeze reasons instead of rereading live host data" do
      original = %{"arbor://egress/disclose" => "frozen host reason"}

      for profile <- [:full, :activation_only] do
        Application.put_env(:arbor_trust, :not_profileable_reasons, original)
        rebind_trust!(profile, false)

        assert {:ok, %{not_profileable_reasons: ^original}} = PolicyHost.snapshot()

        rows = Map.new(CapabilityProfileRegistry.coverage_rows(), &{&1.uri_prefix, &1})
        assert rows["arbor://egress/disclose"].not_profileable_reason == "frozen host reason"

        Application.put_env(:arbor_trust, :not_profileable_reasons, %{
          "arbor://egress/disclose" => "changed after startup"
        })

        assert {:ok, %{not_profileable_reasons: ^original}} = PolicyHost.snapshot()

        rows = Map.new(CapabilityProfileRegistry.coverage_rows(), &{&1.uri_prefix, &1})
        assert rows["arbor://egress/disclose"].not_profileable_reason == "frozen host reason"
      end
    end
  end

  describe "feature-domain ownership" do
    test "security regression: coding has no implicit owner when the feature is absent" do
      Application.delete_env(:arbor_trust, :feature_domain_owners)
      rebind_trust!()

      assert CapabilityProfileRegistry.owner_for("arbor://coding/reconciliation/read") == nil
      assert CapabilityProfileRegistry.profile_for("arbor://coding/reconciliation/read") == nil
      assert CapabilityProfileRegistry.owner_for("arbor://shell/exec") == :arbor_shell
    end

    test "configured feature owners are frozen and cannot override core ownership" do
      owners = %{"coding" => :arbor_orchestrator, "shell" => :feature_shell_shadow}
      Application.put_env(:arbor_trust, :feature_domain_owners, owners)
      rebind_trust!()

      assert {:ok, %{feature_domain_owners: ^owners}} = PolicyHost.snapshot()

      assert CapabilityProfileRegistry.owner_for("arbor://coding/reconciliation/read") ==
               :arbor_orchestrator

      assert CapabilityProfileRegistry.owner_for("arbor://coding_other/reconciliation/read") ==
               nil

      assert CapabilityProfileRegistry.owner_for("arbor://shell/exec") == :arbor_shell
      assert CapabilityProfileRegistry.profile_for("arbor://coding/reconciliation/read") == nil

      Application.put_env(:arbor_trust, :feature_domain_owners, %{
        "coding" => :changed_after_start
      })

      assert CapabilityProfileRegistry.owner_for("arbor://coding/reconciliation/read") ==
               :arbor_orchestrator

      assert {:ok, %{feature_domain_owners: ^owners}} = PolicyHost.snapshot()

      _ = stop_trust_application()
      assert CapabilityProfileRegistry.owner_for("arbor://coding/reconciliation/read") == nil
    end

    test "coverage includes a feature's runtime prefix without granting it a risk profile" do
      refute Process.whereis(Arbor.Security.UriRegistry)
      owners = %{"fixture_feature" => :feature_app}
      Application.put_env(:arbor_trust, :feature_domain_owners, owners)
      rebind_trust!()

      start_supervised!(
        {Arbor.Security.UriRegistry,
         start_profile: :full,
         registration_providers: [FeaturePrefixProvider],
         bootstrap_providers: [FeaturePrefixProvider]}
      )

      prefix = "arbor://fixture_feature/review"
      refute prefix in Arbor.Security.UriCatalog.canonical_prefixes()
      assert prefix in Arbor.Security.UriCatalog.registered_prefixes()
      rows = CapabilityProfileRegistry.coverage_rows()
      row = Enum.find(rows, &(&1.uri_prefix == prefix))
      assert row.owner == :feature_app
      assert row.profile == nil
      assert row.not_profileable_reason =~ "owned by feature_app"

      expected =
        Arbor.Security.UriCatalog.registered_prefixes()
        |> Enum.map(&(CapabilityUri.parse!(&1) |> CapabilityUri.canonical()))
        |> Enum.uniq()
        |> Enum.sort()

      assert Enum.map(rows, & &1.uri_prefix) == expected
    end
  end

  describe "canonical-domain ownership" do
    test "host owners are frozen and take precedence over feature owners" do
      canonical = %{"shell" => :arbor_shell, "fixture" => :canonical_fixture_owner}
      features = %{"shell" => :feature_shell_shadow, "fixture" => :feature_fixture_shadow}
      Application.put_env(:arbor_trust, :canonical_domain_owners, canonical)
      Application.put_env(:arbor_trust, :feature_domain_owners, features)
      rebind_trust!()

      assert {:ok, %{canonical_domain_owners: ^canonical, feature_domain_owners: ^features}} =
               PolicyHost.snapshot()

      assert CapabilityProfileRegistry.owner_for("arbor://shell/exec") == :arbor_shell

      assert CapabilityProfileRegistry.owner_for("arbor://fixture/review") ==
               :canonical_fixture_owner

      Application.put_env(:arbor_trust, :canonical_domain_owners, %{
        "shell" => :changed_shell_owner,
        "fixture" => :changed_fixture_owner
      })

      assert CapabilityProfileRegistry.owner_for("arbor://shell/exec") == :arbor_shell

      assert CapabilityProfileRegistry.owner_for("arbor://fixture/review") ==
               :canonical_fixture_owner
    end
  end

  defp rebind_trust!(profile \\ :full, start_children \\ false) do
    Application.put_env(:arbor_trust, :start_children, start_children)
    current = Application.get_env(:arbor_trust, :runtime, []) || []

    Application.put_env(
      :arbor_trust,
      :runtime,
      Keyword.put(current, :start_profile, profile)
    )

    _ = stop_trust_application()

    if function_exported?(Arbor.Trust.PolicyHost, :release_claim, 0) do
      Arbor.Trust.PolicyHost.release_claim()
    end

    {:ok, _} = Application.ensure_all_started(:arbor_trust)
  end

  defp full_scan_profile_for(uri, profiles) do
    profiles
    |> Enum.filter(&CapabilityUri.prefix_match?(&1.uri_prefix, uri))
    |> Enum.sort_by(
      fn profile ->
        profile.uri_prefix |> CapabilityUri.parse!() |> Map.fetch!(:segments) |> length()
      end,
      :desc
    )
    |> List.first()
  end

  defp observe_matcher_calls(fun) do
    Code.ensure_loaded!(CapabilityUri)
    session = :trace.session_create(__MODULE__, self(), [])
    run_ref = make_ref()

    task =
      Task.async(fn ->
        receive do
          {:run, ^run_ref} -> fun.()
        end
      end)

    try do
      assert 1 = :trace.function(session, {CapabilityUri, :prefix_match?, 2}, true, [:local])
      assert 1 = :trace.process(session, task.pid, true, [:call])
      send(task.pid, {:run, run_ref})

      result = Task.await(task, 30_000)
      delivered = :trace.delivered(session, :all)
      assert_receive {:trace_delivered, :all, ^delivered}, 5_000

      {result, count_matcher_calls(task.pid, 0)}
    after
      if Process.alive?(task.pid), do: Task.shutdown(task, :brutal_kill)
      :trace.session_destroy(session)
    end
  end

  defp count_matcher_calls(pid, count) do
    receive do
      {:trace, ^pid, :call, {CapabilityUri, :prefix_match?, _args}} ->
        count_matcher_calls(pid, count + 1)
    after
      0 -> count
    end
  end

  defp restore_env(key, nil), do: Application.delete_env(:arbor_trust, key)
  defp restore_env(key, value), do: Application.put_env(:arbor_trust, key, value)
end
