defmodule Arbor.Trust.InfrastructureAutoPrefixSecurityRegressionTest do
  @moduledoc """
  Security regression: which resources inherit the host's infrastructure
  `:auto` default.

  A host names the lookups that only expose infrastructure. When no profile
  rule matches such a resource, it resolves to `:auto` instead of the profile
  baseline. The comparison used to be a raw string prefix, so a different
  resource whose URI only starts with the same characters
  (`arbor://agent/discover_toolsmith/run`) inherited unattended standing too.

  The prefix reaches these tests the way a host supplies it: application
  config, frozen into the policy host's snapshot at startup.
  """
  use ExUnit.Case, async: false

  alias Arbor.Trust
  alias Arbor.Trust.{ApprovalGuard, Manager, PolicyHost, Store}

  @moduletag :fast
  @moduletag :security_regression

  @prefix "arbor://agent/discover_tools"
  @covered [@prefix, @prefix <> "/sub", @prefix <> "/sub/leaf"]
  @look_alikes ["arbor://agent/discover_tools_x", "arbor://agent/discover_toolsmith/run"]
  # Segment-wise these start with the prefix, but the first names another
  # resource and the second is not a well-formed capability URI.
  @not_descendants [@prefix <> "/../create", @prefix <> "//sub"]

  setup do
    if Process.whereis(PolicyHost) == nil, do: start_supervised!(PolicyHost)
    start_supervised!({Store, []})

    start_supervised!({Manager, [circuit_breaker: false, decay: false, event_store: false]})

    assert {:ok, %{infrastructure_auto_prefixes: [@prefix]}} = PolicyHost.snapshot()

    {:ok, agent_id: "agent_infrastructure_auto_#{System.unique_integer([:positive])}"}
  end

  test "security regression: a resource that only shares leading characters keeps the baseline",
       %{agent_id: agent_id} do
    for {baseline, confirmation} <- [ask: :gated, block: :deny], uri <- @look_alikes do
      put_baseline!(agent_id, baseline)

      assert {uri, Arbor.Trust.Policy.effective_mode(agent_id, uri)} == {uri, baseline}
      assert {uri, Arbor.Trust.Policy.confirmation_mode(agent_id, uri)} == {uri, confirmation}
    end
  end

  test "security regression: explain reports the baseline for look-alike resources",
       %{agent_id: agent_id} do
    put_baseline!(agent_id, :ask)

    for uri <- @look_alikes do
      assert %{
               resource_uri: ^uri,
               baseline: :ask,
               user_mode: :ask,
               user_match: nil,
               effective_mode: :ask
             } = Arbor.Trust.Policy.explain(agent_id, uri)
    end
  end

  test "security regression: the approval gate does not let a look-alike resource run unattended",
       %{agent_id: agent_id} do
    enable_approval_guard()
    put_baseline!(agent_id, :ask)

    for uri <- @look_alikes do
      refute {uri, ApprovalGuard.check(capability(agent_id, uri), agent_id, uri)} == {uri, :ok}
    end

    # The same capability shape on the named resource still runs unattended, so
    # the refusals above are the mode's doing.
    assert ApprovalGuard.check(capability(agent_id, @prefix), agent_id, @prefix) == :ok
  end

  test "security regression: a traversal or malformed URI under the prefix keeps the baseline",
       %{agent_id: agent_id} do
    put_baseline!(agent_id, :ask)

    for uri <- @not_descendants do
      assert {uri, Arbor.Trust.Policy.effective_mode(agent_id, uri)} == {uri, :ask}
      assert %{user_mode: :ask, effective_mode: :ask} = Arbor.Trust.Policy.explain(agent_id, uri)
    end
  end

  test "the named resource and its descendants still resolve to :auto", %{agent_id: agent_id} do
    for baseline <- [:ask, :block], uri <- @covered do
      put_baseline!(agent_id, baseline)

      assert {uri, Arbor.Trust.Policy.effective_mode(agent_id, uri)} == {uri, :auto}
      assert {uri, Arbor.Trust.Policy.confirmation_mode(agent_id, uri)} == {uri, :auto}

      assert %{baseline: ^baseline, user_mode: :auto, user_match: nil, effective_mode: :auto} =
               Arbor.Trust.Policy.explain(agent_id, uri)
    end
  end

  defp put_baseline!(agent_id, baseline) do
    assert {:ok, %{baseline: ^baseline, rules: rules}} =
             Trust.ensure_trust_profile(agent_id, baseline: baseline, rules: %{})

    assert rules == %{}
  end

  defp capability(agent_id, uri) do
    %{
      id: "cap_infrastructure_auto_#{System.unique_integer([:positive])}",
      principal_id: agent_id,
      resource_uri: uri,
      constraints: %{},
      metadata: %{}
    }
  end

  defp enable_approval_guard do
    previous = Application.fetch_env(:arbor_trust, :approval_guard_enabled)
    Application.put_env(:arbor_trust, :approval_guard_enabled, true)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:arbor_trust, :approval_guard_enabled, value)
        :error -> Application.delete_env(:arbor_trust, :approval_guard_enabled)
      end
    end)
  end
end
