defmodule Arbor.Security.TrustPassiveProfileSpecsConfigTest do
  use ExUnit.Case, async: false

  # This is the pre-extraction policy, pinned independently of the host config.
  @expected_specs %{
    high_risk: [
      {"arbor://shell", :arbor_shell, :critical, :irreversible, :process_spawn, :restricted, true,
       :require_human, false, :cheap},
      {"arbor://governance", :arbor_trust, :critical, :irreversible, :governance, :restricted,
       false, :require_human, false, :cheap},
      {"arbor://trust/write", :arbor_trust, :critical, :irreversible, :trust_mutating,
       :restricted, false, :require_human, false, :cheap},
      {"arbor://trust/auto_promote", :arbor_trust, :critical, :irreversible, :trust_mutating,
       :restricted, true, :require_human, false, :cheap},
      {"arbor://agent/create", :arbor_agent, :high, :irreversible, :identity_mutating,
       :restricted, false, :require_human, false, :cheap},
      {"arbor://agent/destroy", :arbor_agent, :critical, :irreversible, :identity_mutating,
       :restricted, true, :require_human, false, :cheap},
      {"arbor://agent/spawn", :arbor_agent, :high, :reversible, :identity_mutating, :restricted,
       true, :require_human, false, :cheap},
      {"arbor://agent/spawn_worker", :arbor_agent, :high, :reversible, :identity_mutating,
       :restricted, true, :require_human, false, :cheap},
      {"arbor://agent/dispatch", :arbor_agent, :high, :reversible, :process_spawn, :restricted,
       true, :require_human, false, :metered},
      {"arbor://agent/task/adopt", :arbor_agent, :high, :reversible, :local_write, :confidential,
       true, :require_human, true, :cheap},
      {"arbor://consensus/admin", :arbor_consensus, :critical, :irreversible, :governance,
       :restricted, false, :require_human, false, :cheap},
      {"arbor://approval/answer", :arbor_agent, :critical, :irreversible, :governance,
       :restricted, false, :require_human, false, :cheap},
      {"arbor://monitor/remediate", :arbor_kernel_runtime, :high, :reversible, :process_spawn,
       :restricted, true, :require_human, false, :cheap},
      {"arbor://code/write", :arbor_actions, :high, :reversible, :local_write, :confidential,
       true, :require_human, true, :cheap},
      {"arbor://code/compile", :arbor_actions, :high, :reversible, :process_spawn, :confidential,
       true, :require_human, true, :cheap},
      {"arbor://code/reload", :arbor_actions, :critical, :reversible, :process_spawn, :restricted,
       true, :require_human, false, :cheap},
      {"arbor://code/hot_load", :arbor_actions, :critical, :irreversible, :process_spawn,
       :restricted, true, :require_human, false, :cheap},
      {"arbor://fs/write", :arbor_capabilities, :high, :reversible, :local_write, :confidential,
       true, :require_human, true, :cheap},
      {"arbor://action/git/commit", :arbor_actions, :high, :reversible, :local_write,
       :confidential, true, :require_human, true, :cheap},
      {"arbor://action/git/branch", :arbor_actions, :high, :reversible, :local_write,
       :confidential, true, :require_human, true, :cheap},
      {"arbor://action/git/pr", :arbor_actions, :high, :reversible, :network_egress,
       :confidential, true, :require_human, true, :metered},
      {"arbor://action/github/pr", :arbor_actions, :high, :reversible, :network_egress,
       :confidential, true, :require_human, true, :metered},
      {"arbor://action/mix/format", :arbor_actions, :high, :reversible, :local_write,
       :confidential, true, :require_human, true, :cheap},
      {"arbor://action/code_review/apply_changes", :arbor_actions, :high, :reversible,
       :local_write, :confidential, true, :require_human, true, :cheap},
      {"arbor://voice/realtime/xai", :arbor_voice, :high, :reversible, :network_egress,
       :confidential, true, :require_human, true, :metered}
    ],
    low_friction: [
      {"arbor://fs/read", :arbor_capabilities, :low, :read_only, :read, :confidential, true,
       :auto, true, :cheap, %{rate_limit: 300}},
      {"arbor://fs/list", :arbor_capabilities, :low, :read_only, :read, :confidential, true,
       :auto, true, :cheap, %{rate_limit: 300}},
      {"arbor://code/read", :arbor_actions, :low, :read_only, :read, :confidential, true, :auto,
       true, :cheap, %{rate_limit: 300}},
      {"arbor://historian/query", :arbor_historian, :low, :read_only, :read, :internal, true,
       :auto, true, :cheap, %{rate_limit: 300}},
      {"arbor://memory/read", :arbor_memory, :low, :read_only, :read, :confidential, true, :auto,
       true, :cheap, %{rate_limit: 300}},
      {"arbor://memory/search", :arbor_memory, :low, :read_only, :read, :confidential, true,
       :auto, true, :cheap, %{rate_limit: 300}},
      {"arbor://memory/recall", :arbor_memory, :low, :read_only, :read, :confidential, true,
       :auto, true, :cheap, %{rate_limit: 300}},
      {"arbor://memory/add_knowledge", :arbor_memory, :low, :reversible, :local_write,
       :confidential, true, :auto, true, :cheap, %{rate_limit: 300}},
      {"arbor://approval/read", :arbor_agent, :low, :read_only, :read, :confidential, true, :auto,
       true, :cheap, %{rate_limit: 300}},
      {"arbor://agent/task/read", :arbor_agent, :low, :read_only, :read, :confidential, true,
       :auto, true, :cheap, %{rate_limit: 300}},
      {"arbor://agent/discover_tools", :arbor_agent, :low, :read_only, :read, :internal, false,
       :auto, true, :cheap, %{rate_limit: 300}}
    ]
  }

  @graduation_thresholds %{
    "arbor://agent/task/adopt" => 3,
    "arbor://code/write" => 3,
    "arbor://code/compile" => 5,
    "arbor://fs/write" => 3,
    "arbor://action/git/commit" => 3,
    "arbor://action/git/branch" => 3,
    "arbor://action/git/pr" => 5,
    "arbor://action/github/pr" => 5,
    "arbor://action/mix/format" => 3,
    "arbor://action/code_review/apply_changes" => 3,
    "arbor://voice/realtime/xai" => 5
  }

  test "product config preserves all 36 passive profile specs" do
    assert Application.fetch_env!(:arbor_trust, :passive_profile_specs) == @expected_specs
    assert length(@expected_specs.high_risk) == 25
    assert length(@expected_specs.low_friction) == 11
  end

  test "the configured policy retains its ceiling and graduation projections" do
    specs = Application.fetch_env!(:arbor_trust, :passive_profile_specs)

    actual_ceilings =
      (specs.high_risk ++ specs.low_friction)
      |> Enum.flat_map(fn spec ->
        case ceiling_mode(elem(spec, 7)) do
          nil -> []
          mode -> [{elem(spec, 0), mode}]
        end
      end)
      |> Map.new()

    expected_ceilings = Map.new(@expected_specs.high_risk, &{elem(&1, 0), :ask})
    assert actual_ceilings == expected_ceilings

    actual_thresholds =
      Map.new(specs.high_risk ++ specs.low_friction, fn spec ->
        {elem(spec, 0), graduation_threshold(spec)}
      end)

    expected_thresholds =
      @expected_specs.high_risk
      |> Map.new(fn spec ->
        uri = elem(spec, 0)
        {uri, Map.get(@graduation_thresholds, uri, :never)}
      end)
      |> Map.merge(Map.new(@expected_specs.low_friction, &{elem(&1, 0), 0}))

    assert actual_thresholds == expected_thresholds
  end

  defp ceiling_mode(:forbid), do: :block
  defp ceiling_mode(:require_human), do: :ask
  defp ceiling_mode(:notify), do: :allow
  defp ceiling_mode(:auto), do: nil

  defp graduation_threshold(spec) do
    blast_radius = elem(spec, 2)
    reversibility = elem(spec, 3)
    effect_class = elem(spec, 4)
    default_approval = elem(spec, 7)
    graduation_eligible = elem(spec, 8)

    cond do
      not graduation_eligible or default_approval == :forbid -> :never
      default_approval == :auto -> 0
      effect_class in [:governance, :trust_mutating, :identity_mutating, :financial] -> :never
      reversibility == :irreversible or blast_radius == :critical -> :never
      effect_class in [:network_egress, :process_spawn] -> 5
      blast_radius == :high -> 3
      blast_radius == :medium -> 2
      blast_radius == :low -> 1
    end
  end
end
