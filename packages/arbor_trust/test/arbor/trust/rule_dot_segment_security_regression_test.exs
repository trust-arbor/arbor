defmodule Arbor.Trust.RuleDotSegmentSecurityRegressionTest do
  @moduledoc """
  Security regression: `Trust.set_rule/3` must not store a rule whose prefix
  carries a dot segment, plain or disguised.

  The guard compared segments with an exact `".."`, so a prefix such as
  `arbor://action/coding/%2e%2e` was stored as an ordinary rule. The capability
  URI parser now refuses these, and the facade must keep reporting them as
  `:unsafe_segment`, the shape it already used for an exact `..`.
  """

  use ExUnit.Case, async: false

  @moduletag :fast
  @moduletag security: :regression

  alias Arbor.Trust
  alias Arbor.Trust.EventStore
  alias Arbor.Trust.Manager
  alias Arbor.Trust.PolicyHost
  alias Arbor.Trust.Store

  setup do
    start_supervised!({EventStore, []})
    start_supervised!({Store, []})
    start_supervised!({Manager, [circuit_breaker: false, decay: false, event_store: true]})

    case PolicyHost.start_link([]) do
      {:ok, _pid} -> :ok
      {:error, {:already_started, _pid}} -> :ok
    end

    agent_id = "rule_dot_segment_#{System.unique_integer([:positive])}"
    {:ok, profile} = Trust.create_trust_profile(agent_id)
    {:ok, agent_id: agent_id, profile: profile}
  end

  test "security regression: set_rule/3 refuses plain and disguised dot segments",
       %{agent_id: agent_id, profile: profile} do
    for segment <- ["..", ".", "..;x", "%2e%2e", "%2e%2e%3b", "%252e%252e"] do
      prefix = "arbor://action/coding/#{segment}/sibling"

      assert {prefix, {:error, {:unsafe_prefix, :unsafe_segment}}} ==
               {prefix, Trust.set_rule(agent_id, prefix, :auto)}
    end

    assert {:ok, ^profile} = Trust.get_trust_profile(agent_id)
  end

  test "a prefix that merely contains dots is still stored", %{agent_id: agent_id} do
    prefix = "arbor://action/coding/v1..2"

    assert {:ok, stored} = Trust.set_rule(agent_id, prefix, :ask)
    assert stored.rules[prefix] == :ask
  end
end
