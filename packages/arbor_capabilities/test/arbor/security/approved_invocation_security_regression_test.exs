defmodule Arbor.Security.ApprovedInvocationSecurityRegressionTest do
  # A capability marked `requires_approval` was refused by `Arbor.Security.authorize/4`
  # and by nothing else: FileGuard never looked at the mark, so every component that
  # asks FileGuard directly used the grant without a question. An approved action, on
  # the other hand, had no way to pass its own file checks. These tests pin both ends:
  # the mark holds everywhere, and an approval counts for one running invocation only.
  use ExUnit.Case, async: false

  @moduletag :fast

  alias Arbor.Contracts.Security.Capability
  alias Arbor.Security
  alias Arbor.Security.ApprovalReceipts
  alias Arbor.Security.FileGuard
  alias Arbor.Security.TestApprovalReceipts

  setup do
    previous = Application.get_env(:arbor_capabilities, :consensus_escalation_enabled)
    Application.put_env(:arbor_capabilities, :consensus_escalation_enabled, false)

    on_exit(fn ->
      if is_nil(previous),
        do: Application.delete_env(:arbor_capabilities, :consensus_escalation_enabled),
        else: Application.put_env(:arbor_capabilities, :consensus_escalation_enabled, previous)
    end)

    {:ok, tmp} = Arbor.Common.SafePath.resolve_real(System.tmp_dir!())
    dir = Path.join(tmp, "approved_invocation_#{System.unique_integer([:positive])}")

    File.mkdir_p!(Path.join(dir, "open/sub"))
    File.write!(Path.join(dir, "open/note.txt"), "note")
    File.write!(Path.join(dir, "open/sub/deep.txt"), "deep")
    File.write!(Path.join(dir, "secret.txt"), "secret")
    on_exit(fn -> File.rm_rf!(dir) end)

    {:ok, agent_id: "agent_approved_#{System.unique_integer([:positive])}", dir: dir}
  end

  describe "a marked grant without an approval" do
    test "security regression: FileGuard refuses it", %{agent_id: agent_id, dir: dir} do
      {:ok, cap} = grant_marked(agent_id, "arbor://fs/read#{dir}/**")
      note = Path.join(dir, "open/note.txt")

      assert {:error, :approval_required} = FileGuard.authorize(agent_id, note, :read)

      assert {:error, :approval_required} =
               FileGuard.authorize_with_capability(agent_id, note, :read)

      refute FileGuard.can?(agent_id, note, :read)
      refute FileGuard.allows?(cap, note, :read)
    end

    test "security regression: FileGuard refuses it whatever the mark is written as", %{
      dir: dir
    } do
      note = Path.join(dir, "open/note.txt")

      for constraints <- [
            %{requires_approval: true},
            %{"requires_approval" => true},
            %{requires_approval: "yes"}
          ] do
        refute FileGuard.allows?(held(constraints, "arbor://fs/read#{dir}/**"), note, :read)
      end

      for constraints <- [%{}, %{requires_approval: false}, %{"requires_approval" => nil}] do
        assert FileGuard.allows?(held(constraints, "arbor://fs/read#{dir}/**"), note, :read)
      end
    end

    test "a caller cannot say that the invocation was approved", %{agent_id: agent_id, dir: dir} do
      resource = "arbor://fs/read#{dir}/open/note.txt"
      {:ok, _cap} = grant_marked(agent_id, resource)

      for claim <- [
            [running_invocation_approved: true],
            [approved_invocation: :security_verified],
            [approved_invocation: :security_verified, argument_digest: String.duplicate("a", 64)]
          ] do
        assert {:error, _refused} = Security.authorize(agent_id, resource, :execute, claim)
      end
    end
  end

  describe "run_approved/6" do
    test "the checks of the running invocation pass, for its address and below", %{
      agent_id: agent_id,
      dir: dir
    } do
      {:ok, cap} = grant_marked(agent_id, "arbor://fs/read#{dir}/**")
      open = Path.join(dir, "open")
      approved = "arbor://fs/read#{open}"
      {receipt, digest} = consumed_receipt(agent_id, approved)

      result =
        ApprovalReceipts.run_approved(receipt, agent_id, approved, :execute, digest, fn ->
          assert {:ok, ^open} = FileGuard.authorize(agent_id, open, :read)
          assert FileGuard.allows?(cap, Path.join(open, "note.txt"), :read)
          assert FileGuard.allows?(cap, Path.join(open, "sub/deep.txt"), :read)

          assert {:ok, :authorized} =
                   Security.authorize(agent_id, "arbor://fs/read", :execute, file_path: open)

          assert {:ok, "deep", _opened} =
                   Security.read_authorized_file(agent_id, Path.join(open, "sub/deep.txt"))

          :ran
        end)

      assert result == :ran
      # The approval ended with the invocation.
      assert {:error, :approval_required} = FileGuard.authorize(agent_id, open, :read)
      assert {:error, :escalation_disabled} = Security.authorize(agent_id, approved, :execute)
    end

    test "security regression: it opens nothing beside the approved address", %{
      agent_id: agent_id,
      dir: dir
    } do
      {:ok, cap} = grant_marked(agent_id, "arbor://fs/read#{dir}/**")
      {:ok, _write} = grant_marked(agent_id, "arbor://fs/write#{dir}/**")
      File.mkdir_p!(Path.join(dir, "opener"))
      File.write!(Path.join(dir, "opener/note.txt"), "neighbour")
      File.ln_s!(Path.join(dir, "secret.txt"), Path.join(dir, "open/link.txt"))

      open = Path.join(dir, "open")
      approved = "arbor://fs/read#{open}"
      {receipt, digest} = consumed_receipt(agent_id, approved)

      ApprovalReceipts.run_approved(receipt, agent_id, approved, :execute, digest, fn ->
        for outside <- [
              Path.join(dir, "secret.txt"),
              Path.join(dir, "opener/note.txt"),
              Path.join(dir, "open/../secret.txt"),
              # The grant covers the target of this link; the approval does not.
              Path.join(dir, "open/link.txt")
            ] do
          assert {:error, :approval_required} = FileGuard.authorize(agent_id, outside, :read)
          refute FileGuard.allows?(cap, outside, :read)
        end

        assert {:error, :approval_required} =
                 FileGuard.authorize(agent_id, Path.join(open, "note.txt"), :write)

        assert {:error, :escalation_disabled} =
                 Security.authorize(agent_id, "arbor://fs/read#{dir}/secret.txt", :execute)

        assert {:error, :escalation_disabled} =
                 Security.authorize(agent_id, "arbor://fs/write#{open}/note.txt", :execute)
      end)
    end

    test "security regression: it is one agent's approval, in one process, once", %{
      agent_id: agent_id,
      dir: dir
    } do
      other_id = agent_id <> "_other"
      note = Path.join(dir, "open/note.txt")
      resource = "arbor://fs/read#{note}"
      {:ok, _cap} = grant_marked(agent_id, resource)
      {:ok, _cap} = grant_marked(other_id, resource)
      {receipt, digest} = consumed_receipt(agent_id, resource)

      ApprovalReceipts.run_approved(receipt, agent_id, resource, :execute, digest, fn ->
        assert {:ok, ^note} = FileGuard.authorize(agent_id, note, :read)
        assert {:error, :approval_required} = FileGuard.authorize(other_id, note, :read)

        assert {:error, :approval_required} =
                 Task.await(Task.async(fn -> FileGuard.authorize(agent_id, note, :read) end))

        # An action started by the approved one brings its own approval or none.
        ApprovalReceipts.run_unapproved(fn ->
          assert {:error, :approval_required} = FileGuard.authorize(agent_id, note, :read)
        end)

        assert {:ok, ^note} = FileGuard.authorize(agent_id, note, :read)
      end)

      assert {:error, :invalid_approval_receipt} =
               ApprovalReceipts.run_approved(receipt, agent_id, resource, :execute, digest, fn ->
                 flunk("a receipt started a second invocation")
               end)
    end

    test "the approval ends when the invocation raises", %{agent_id: agent_id, dir: dir} do
      note = Path.join(dir, "open/note.txt")
      resource = "arbor://fs/read#{note}"
      {:ok, _cap} = grant_marked(agent_id, resource)
      {receipt, digest} = consumed_receipt(agent_id, resource)

      assert_raise RuntimeError, "stopped", fn ->
        ApprovalReceipts.run_approved(receipt, agent_id, resource, :execute, digest, fn ->
          raise "stopped"
        end)
      end

      assert {:error, :approval_required} = FileGuard.authorize(agent_id, note, :read)
    end

    test "only a receipt that Security has consumed starts an invocation", %{
      agent_id: agent_id,
      dir: dir
    } do
      resource = "arbor://fs/read#{dir}/open/note.txt"
      other = "arbor://fs/read#{dir}/secret.txt"
      {:ok, digest} = ApprovalReceipts.argument_digest(%{"path" => resource})
      {:ok, other_digest} = ApprovalReceipts.argument_digest(%{"path" => other})

      {:ok, unused} =
        TestApprovalReceipts.issue(agent_id, resource, :execute, digest, "irq_not_consumed")

      {consumed, digest} = consumed_receipt(agent_id, resource)

      for {receipt, principal, uri, action, arguments} <- [
            {unused, agent_id, resource, :execute, digest},
            {%{consumed | signature: unused.signature}, agent_id, resource, :execute, digest},
            {consumed, agent_id <> "x", resource, :execute, digest},
            {consumed, agent_id, other, :execute, digest},
            {consumed, agent_id, resource, :read, digest},
            {consumed, agent_id, resource, :execute, other_digest},
            {:security_verified, agent_id, resource, :execute, digest},
            {nil, agent_id, resource, :execute, digest}
          ] do
        assert {:error, :invalid_approval_receipt} =
                 ApprovalReceipts.run_approved(receipt, principal, uri, action, arguments, fn ->
                   flunk("ran without a matching receipt")
                 end)
      end

      # None of the refusals spent it.
      assert :ran =
               ApprovalReceipts.run_approved(
                 consumed,
                 agent_id,
                 resource,
                 :execute,
                 digest,
                 fn -> :ran end
               )
    end

    test "a receipt that Trust has confirmed still starts its invocation", %{agent_id: agent_id} do
      resource = "arbor://code/read/confirmed"
      {receipt, digest} = consumed_receipt(agent_id, resource)

      assert :ok =
               ApprovalReceipts.confirm_consumed(receipt, agent_id, resource, :execute, digest)

      assert {:error, :invalid_approval_receipt} =
               ApprovalReceipts.confirm_consumed(receipt, agent_id, resource, :execute, digest)

      assert :ran =
               ApprovalReceipts.run_approved(receipt, agent_id, resource, :execute, digest, fn ->
                 :ran
               end)
    end

    test "an approved address that ends in a star covers only itself", %{agent_id: agent_id} do
      {:ok, _cap} = grant_marked(agent_id, "arbor://code/read/approved_star/**")
      approved = "arbor://code/read/approved_star/*"
      {receipt, digest} = consumed_receipt(agent_id, approved)

      ApprovalReceipts.run_approved(receipt, agent_id, approved, :execute, digest, fn ->
        assert {:error, :escalation_disabled} =
                 Security.authorize(agent_id, "arbor://code/read/approved_star/other", :execute)
      end)
    end
  end

  test "an approved call passes the path check that Security makes itself", %{
    agent_id: agent_id,
    dir: dir
  } do
    note = Path.join(dir, "open/note.txt")
    {:ok, _cap} = grant_marked(agent_id, "arbor://fs/read#{dir}/**")
    resource = "arbor://fs/read#{note}"
    {:ok, digest} = ApprovalReceipts.argument_digest(%{"path" => note})

    {:ok, receipt} =
      TestApprovalReceipts.issue(agent_id, resource, :execute, digest, "irq_path_check")

    assert {:ok, :authorized} =
             Security.authorize(agent_id, "arbor://fs/read", :execute,
               file_path: note,
               approved_invocation: receipt,
               argument_digest: digest
             )

    # Authorizing is not running: outside `run_approved/6` the mark still holds.
    assert {:error, :approval_required} = FileGuard.authorize(agent_id, note, :read)
  end

  defp grant_marked(agent_id, resource) do
    Security.grant_fixture(
      principal: agent_id,
      resource: resource,
      constraints: %{requires_approval: true}
    )
  end

  defp held(constraints, resource) do
    {:ok, cap} =
      Capability.new(
        principal_id: "agent_held",
        resource_uri: resource,
        constraints: constraints,
        delegation_depth: 1
      )

    %{cap | constraints: constraints}
  end

  defp consumed_receipt(agent_id, resource) do
    {:ok, digest} = ApprovalReceipts.argument_digest(%{"path" => resource})
    request_id = "irq_#{System.unique_integer([:positive])}"
    {:ok, receipt} = TestApprovalReceipts.issue(agent_id, resource, :execute, digest, request_id)
    :ok = TestApprovalReceipts.consume(receipt, agent_id, resource, :execute, digest)
    {receipt, digest}
  end
end
