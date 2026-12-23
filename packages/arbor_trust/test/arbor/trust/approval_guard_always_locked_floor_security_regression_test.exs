defmodule Arbor.Trust.ApprovalGuardAlwaysLockedFloorSecurityRegressionTest do
  use ExUnit.Case, async: false

  @moduletag :fast

  alias Arbor.Security.{ApprovalReceipts, TestApprovalReceipts}
  alias Arbor.Trust.ApprovalGuard

  @principal "agent_test"
  @locked_uri "arbor://shell/exec/ls"

  # 2026-10-11 cross-library review F-015: the always-locked URI classes were
  # consulted only inside the `:gated` branch, so a profile/ceiling override
  # that resolved `:auto` made shell, governance, hot_load — and now trust
  # mutation — run unattended. The list is a floor, matched segment-aware.
  defmodule AutoPolicy do
    def confirmation_mode(_principal, _uri), do: :auto
  end

  defmodule GatedPolicy do
    def confirmation_mode(_principal, _uri), do: :gated
  end

  setup do
    prev_enabled = Application.get_env(:arbor_trust, :approval_guard_enabled)
    prev_policy = Application.get_env(:arbor_trust, :policy_module)

    Application.put_env(:arbor_trust, :approval_guard_enabled, true)
    Application.put_env(:arbor_trust, :policy_module, AutoPolicy)

    on_exit(fn ->
      restore(:approval_guard_enabled, prev_enabled)
      restore(:policy_module, prev_policy)
    end)

    :ok
  end

  defp restore(key, nil), do: Application.delete_env(:arbor_trust, key)
  defp restore(key, value), do: Application.put_env(:arbor_trust, key, value)

  defp make_capability(resource_uri) do
    %{
      id: "cap_floor_#{System.unique_integer([:positive])}",
      resource_uri: resource_uri,
      principal_id: "agent_test",
      constraints: %{},
      metadata: %{}
    }
  end

  for uri <- [
        "arbor://shell/exec/ls",
        "arbor://governance/policy/update",
        "arbor://code/hot_load/Some.Module",
        "arbor://trust/write",
        "arbor://trust/auto_promote/agent_x"
      ] do
    test "security regression (F-015): #{uri} is never unattended even when policy resolves :auto" do
      refute ApprovalGuard.check(make_capability(unquote(uri)), "agent_test", unquote(uri)) == :ok
    end
  end

  test "the floor is segment-aware: a sibling namespace with the same prefix bytes is not locked" do
    assert :ok =
             ApprovalGuard.check(
               make_capability("arbor://shellx/exec/ls"),
               "agent_test",
               "arbor://shellx/exec/ls"
             )

    assert :ok =
             ApprovalGuard.check(
               make_capability("arbor://trust/read"),
               "agent_test",
               "arbor://trust/read"
             )
  end

  # For these classes a receipt is the only way through, so what the guard
  # accepts as one is the whole gate. Each case differs from the accepted call
  # in one respect and must be refused whether policy resolves :auto or :gated.
  describe "an approval receipt on an always-locked URI" do
    test "passes the exact call it was consumed for, once" do
      for policy <- [AutoPolicy, GatedPolicy] do
        Application.put_env(:arbor_trust, :policy_module, policy)
        {receipt, digest} = consumed_receipt()

        assert :ok = check(receipt, digest)
        refute check(receipt, digest) == :ok
      end
    end

    test "security regression: a well-formed receipt nobody issued is refused" do
      digest = digest(%{command: "ls"})

      assert_refused(
        %{
          v: 1,
          token: Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false),
          request_id: "irq_forged",
          principal_id: @principal,
          resource_uri: @locked_uri,
          action: :execute,
          argument_digest: digest,
          expires_at_ms: System.monotonic_time(:millisecond) + 30_000,
          signature: Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)
        },
        digest
      )
    end

    test "security regression: a receipt altered after it was issued is refused" do
      {receipt, digest} = consumed_receipt()

      assert_refused(%{receipt | request_id: "irq_other"}, digest)
      assert_refused(%{receipt | expires_at_ms: receipt.expires_at_ms + 1}, digest)
      assert_refused(Map.put(receipt, :note, "extra"), digest)
    end

    test "security regression: a receipt Security has not consumed is refused" do
      {receipt, digest} = issued_receipt()
      assert_refused(receipt, digest)
    end

    test "security regression: a receipt for other arguments is refused" do
      {receipt, digest} = consumed_receipt()
      other = digest(%{command: "rm"})

      assert_refused(receipt, other)
      assert_refused(%{receipt | argument_digest: other}, other)
      assert_refused(receipt, nil)
      assert :ok = check(receipt, digest)
    end

    test "security regression: a receipt for another URI, principal or action is refused" do
      {other_uri, digest} = consumed_receipt(uri: "arbor://shell/exec/cat")
      assert_refused(other_uri, digest)

      {other_principal, digest} = consumed_receipt(principal: "agent_other")
      assert_refused(other_principal, digest)

      {other_action, digest} = consumed_receipt(action: :read)
      assert_refused(other_action, digest)
    end

    test "security regression: a value that is not a receipt is refused" do
      digest = digest(%{command: "ls"})

      # `:security_verified` is Security's own marker for a receipt it consumed.
      for value <- [:security_verified, true, %{}, "irq_approved", nil],
          do: assert_refused(value, digest)
    end
  end

  defp assert_refused(receipt, digest) do
    for policy <- [AutoPolicy, GatedPolicy] do
      Application.put_env(:arbor_trust, :policy_module, policy)
      refute check(receipt, digest) == :ok, "accepted under #{inspect(policy)}"
    end
  end

  defp check(receipt, digest) do
    ApprovalGuard.check(make_capability(@locked_uri), @principal, @locked_uri,
      approved_invocation: receipt,
      argument_digest: digest
    )
  end

  defp consumed_receipt(opts \\ []) do
    {receipt, digest} = issued_receipt(opts)

    :ok =
      TestApprovalReceipts.consume(
        receipt,
        receipt.principal_id,
        receipt.resource_uri,
        receipt.action,
        digest
      )

    {receipt, digest}
  end

  defp issued_receipt(opts \\ []) do
    digest = digest(%{command: "ls"})

    {:ok, receipt} =
      TestApprovalReceipts.issue(
        Keyword.get(opts, :principal, @principal),
        Keyword.get(opts, :uri, @locked_uri),
        Keyword.get(opts, :action, :execute),
        digest,
        "irq_#{System.unique_integer([:positive])}"
      )

    {receipt, digest}
  end

  defp digest(arguments) do
    {:ok, digest} = ApprovalReceipts.argument_digest(arguments)
    digest
  end
end
