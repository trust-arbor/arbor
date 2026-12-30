defmodule Arbor.Trust.PolicyReplacementSecurityRegressionTest do
  @moduledoc """
  Security regression: what the whole-policy writers accept.

  `Trust.update_existing_policy/3` and `Trust.ensure_trust_profile/2` used to
  store any baseline and any rules. A restrictive rule whose prefix can never
  match was stored and then never applied. A baseline or mode of `nil`, which is
  what an empty value in an agent template decodes to, resolved to `:auto` past
  the security ceiling.
  """
  use ExUnit.Case, async: false

  alias Arbor.Trust
  alias Arbor.Trust.{Manager, Store}

  @moduletag :fast
  @moduletag :security_regression

  @paths [:replace, :merge, :ensure]
  @secret "arbor://fs/read/home/secrets/key"
  @shell "arbor://shell/exec/git"

  # Security ceilings cap both of these at :ask.
  @capped [@shell, "arbor://fs/write/home/notes"]

  @unusable_prefixes [
    "arbor://fs/read/**",
    "arbor://fs/read/*",
    "arbor://fs/read/*/secrets",
    "arbor://fs/read/sec*",
    "arbor://**",
    "arbor://fs/read/../write",
    "arbor://fs/read/./home",
    "arbor://fs/read/",
    "arbor://fs//read",
    "arbor://Shell",
    "arbor://shell\n",
    "arbor://",
    "fs/read",
    "",
    :shell,
    nil
  ]

  @unknown_modes [nil, :nope, :deny, true, "auto", "block", 1]

  setup do
    start_supervised!({Store, []})
    start_supervised!({Manager, [circuit_breaker: false, decay: false, event_store: false]})

    agent_id = unique_id()

    {:ok, before} =
      Trust.ensure_trust_profile(agent_id, baseline: :block, rules: %{"arbor://fs/read" => :ask})

    {:ok, agent_id: agent_id, before: before}
  end

  for path <- @paths do
    test "security regression: #{path} does not store a restriction that can never apply",
         %{agent_id: agent_id} do
      # Free reading, except for the secrets. The second rule never matched, so
      # storing this policy left the secrets at :auto.
      rules = %{"arbor://fs/read" => :auto, "arbor://fs/read/*/secrets" => :block}
      result = write(unquote(path), agent_id, :ask, rules)

      assert Arbor.Trust.Policy.effective_mode(agent_id, @secret) == :ask
      assert result == {:error, :invalid_policy_update}
    end

    test "security regression: #{path} does not let an empty baseline lift the security ceiling",
         %{agent_id: agent_id} do
      result = write(unquote(path), agent_id, nil, %{})

      assert capped_modes(agent_id) == [:block, :block]
      assert result == {:error, :invalid_policy_update}
    end

    test "security regression: #{path} refuses a prefix, mode or baseline it cannot interpret",
         %{agent_id: agent_id, before: before} do
      refused =
        Enum.map(@unusable_prefixes, &{:ask, %{&1 => :block}}) ++
          Enum.map(@unknown_modes, &{:ask, %{"arbor://memory" => &1}}) ++
          Enum.map(@unknown_modes, &{&1, %{"arbor://memory" => :auto}})

      for {baseline, rules} = policy <- refused do
        assert {policy, write(unquote(path), agent_id, baseline, rules)} ==
                 {policy, {:error, :invalid_policy_update}}

        assert {policy, Trust.get_trust_profile(agent_id)} == {policy, {:ok, before}}
      end
    end
  end

  test "security regression: an empty mode on a rule does not lift the security ceiling",
       %{agent_id: agent_id} do
    for path <- @paths do
      rules = %{"arbor://shell" => :auto, "arbor://fs/write" => :auto}
      assert {:ok, _profile} = write(path, agent_id, :block, rules)
      assert {path, capped_modes(agent_id)} == {path, [:ask, :ask]}

      _ = write(path, agent_id, :block, Map.new(rules, fn {prefix, _mode} -> {prefix, nil} end))
      assert {path, capped_modes(agent_id)} == {path, [:ask, :ask]}
    end
  end

  # The Store itself takes any profile, and only a reload corrects its modes.
  test "security regression: an unknown mode already in the Store counts as :ask",
       %{agent_id: agent_id} do
    for unknown <- [nil, :nope, true], capped <- @capped do
      {:ok, _} = Store.update_profile(agent_id, &%{&1 | baseline: unknown, rules: %{}})
      assert {unknown, Arbor.Trust.Policy.effective_mode(agent_id, capped)} == {unknown, :ask}

      {:ok, _} =
        Store.update_profile(agent_id, &%{&1 | baseline: :block, rules: %{capped => unknown}})

      assert {unknown, Arbor.Trust.Policy.effective_mode(agent_id, capped)} == {unknown, :ask}
    end
  end

  test "security regression: rules that are not a plain map are refused",
       %{agent_id: agent_id, before: before} do
    # A list of pairs was stored as it came and then ignored, block rules included.
    for rules <- [nil, [], [{"arbor://fs/read", :block}], "arbor://fs/read", ~D[2026-12-22]] do
      assert {rules, Trust.ensure_trust_profile(agent_id, baseline: :ask, rules: rules)} ==
               {rules, {:error, :invalid_policy_update}}
    end

    assert Trust.update_existing_policy(agent_id, :ask, {:replace, ~D[2026-12-22]}) ==
             {:error, :invalid_policy_update}

    assert Trust.get_trust_profile(agent_id) == {:ok, before}
  end

  test "security regression: ensure does not create a profile from a refused policy" do
    agent_id = unique_id()

    assert Trust.ensure_trust_profile(agent_id,
             baseline: :block,
             rules: %{"arbor://shell/**" => :block}
           ) == {:error, :invalid_policy_update}

    assert Trust.get_trust_profile(agent_id) == {:error, :not_found}
  end

  test "security regression: set_rule/3 refuses a prefix that can never match too",
       %{agent_id: agent_id, before: before} do
    for {prefix, reason} <- [
          {"arbor://fs/read/", :non_canonical},
          {"arbor://fs/read/home/", :non_canonical},
          {"arbor://fs/read/./home", :unsafe_segment}
        ] do
      assert {prefix, Trust.set_rule(agent_id, prefix, :block)} ==
               {prefix, {:error, {:unsafe_prefix, reason}}}
    end

    assert Trust.get_trust_profile(agent_id) == {:ok, before}
  end

  test "a whole policy may name a namespace, a single rule may not", %{agent_id: agent_id} do
    rules = %{"arbor://shell" => :block, "arbor://orchestrator" => :auto}

    for path <- @paths, baseline <- [:block, :ask, :allow, :auto] do
      assert {:ok, %{baseline: ^baseline}} = write(path, agent_id, baseline, rules)
      assert Arbor.Trust.Policy.effective_mode(agent_id, @shell) == :block
      assert Arbor.Trust.Policy.effective_mode(agent_id, "arbor://orchestrator/execute") == :auto
    end

    assert Trust.set_rule(agent_id, "arbor://shell", :block) ==
             {:error, {:unsafe_prefix, :bare_namespace}}
  end

  test "every preset still applies through each path", %{agent_id: agent_id} do
    for preset <- [:cautious, :balanced, :hands_off, :full_trust], path <- @paths do
      {baseline, rules} = Arbor.Trust.Policy.preset_rules(preset)
      assert {:ok, stored} = write(path, agent_id, baseline, rules)

      assert {preset, path, stored.baseline, Map.take(stored.rules, Map.keys(rules))} ==
               {preset, path, baseline, rules}
    end
  end

  test "the policies the production callers write are accepted", %{agent_id: agent_id} do
    # Arbor.Actions.Agent.SpawnWorker: scoped action URIs plus two fixed rules.
    worker_rules = %{
      "arbor://fs/read" => :auto,
      "arbor://action/git/status" => :ask,
      "arbor://orchestrator" => :auto,
      "arbor://agent/spawn_worker" => :block
    }

    assert {:ok, %{baseline: :block, rules: ^worker_rules}} =
             Trust.update_existing_policy(agent_id, :block, {:replace, worker_rules})

    # Arbor.Agent.Eval.AgentTaskRunner: tool rules, capability rules, shell block.
    eval_changes = [
      {"arbor://eval/search", :allow},
      {"arbor://net/http", :allow},
      {"arbor://agent/spawn_worker", :allow},
      {"arbor://fs/read", :allow},
      {"arbor://fs/list", :allow},
      {"arbor://fs/write", :allow},
      {"arbor://net/http", :allow},
      {"arbor://comms/notify/session", :allow},
      {"arbor://shell/exec", :block}
    ]

    assert {:ok, %{baseline: :allow}} =
             Trust.update_existing_policy(agent_id, :allow, {:merge, eval_changes})

    assert Arbor.Trust.Policy.effective_mode(agent_id, "arbor://net/http/example.com") == :allow
    assert Arbor.Trust.Policy.effective_mode(agent_id, @shell) == :block
  end

  defp write(:replace, agent_id, baseline, rules),
    do: Trust.update_existing_policy(agent_id, baseline, {:replace, rules})

  defp write(:merge, agent_id, baseline, rules),
    do: Trust.update_existing_policy(agent_id, baseline, {:merge, Map.to_list(rules)})

  defp write(:ensure, agent_id, baseline, rules),
    do: Trust.ensure_trust_profile(agent_id, baseline: baseline, rules: rules)

  defp capped_modes(agent_id),
    do: Enum.map(@capped, &Arbor.Trust.Policy.effective_mode(agent_id, &1))

  defp unique_id, do: "policy_replacement_#{System.unique_integer([:positive])}"
end
