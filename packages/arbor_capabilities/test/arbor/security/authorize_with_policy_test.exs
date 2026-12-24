defmodule Arbor.Security.AuthorizeWithPolicyTest do
  use ExUnit.Case, async: false

  alias Arbor.Security
  alias Arbor.Security.InvocationProvenance
  alias Arbor.Security.TestSupport.RecordingEventLogAdapter

  @moduletag :fast

  @resource "arbor://comms/send"

  defmodule Sink do
    @moduledoc false
    def persist_security_invocation(event) do
      send(self(), {:audit, event["stage"], event["decision"]})
      {:ok, event["id"]}
    end
  end

  setup do
    for {key, value} <- [
          event_log_adapter: RecordingEventLogAdapter,
          reflex_checking_enabled: false,
          capability_signing_required: false,
          strict_identity_mode: false,
          uri_registry_enforcement: false,
          invocation_receipts_enabled: true
        ] do
      previous = Application.fetch_env(:arbor_capabilities, key)
      Application.put_env(:arbor_capabilities, key, value)

      on_exit(fn ->
        case previous do
          {:ok, old} -> Application.put_env(:arbor_capabilities, key, old)
          :error -> Application.delete_env(:arbor_capabilities, key)
        end
      end)
    end

    agent_id = "agent_with_policy_#{System.unique_integer([:positive])}"
    {:ok, _capability} = Security.grant_fixture(principal: agent_id, resource: @resource)
    on_exit(fn -> Security.TestCapabilityMutation.revoke_all(agent_id) end)
    RecordingEventLogAdapter.setup()
    {:ok, agent_id: agent_id}
  end

  test "a yes of the policy is the yes of the kernel", ctx do
    assert {:ok, :authorized} = authorize(ctx, :ok)
    assert [{:authorization_granted, %{resource_uri: @resource}}] = decisions(ctx)
  end

  test "a question of the policy is recorded with its ID, and nothing as granted", ctx do
    question = {:ok, :pending_approval, "irq_policy"}
    assert {:policy, ^question} = authorize(ctx, question)
    assert [{:authorization_pending, %{proposal_id: "irq_policy"}}] = decisions(ctx)
  end

  test "a refusal of the policy is recorded with its reason, and nothing as granted", ctx do
    assert {:policy, {:error, :policy_denied}} = authorize(ctx, {:error, :policy_denied})
    assert [{:authorization_denied, %{reason: ":policy_denied"}}] = decisions(ctx)
  end

  test "an answer that means nothing is a refusal", ctx do
    for answer <- [true, nil, {:ok, :authorized}, {:ok, :pending_approval, nil}] do
      assert {:error, :invalid_authorized_effect} = authorize(ctx, answer)
    end

    assert Enum.all?(decisions(ctx), &match?({:authorization_denied, _data}, &1))
  end

  test "the policy is not consulted about a use that the kernel refuses", ctx do
    policy = fn -> flunk("consulted") end

    assert {:error, _reason} =
             Security.authorize_with_policy(
               ctx.agent_id,
               "arbor://memory/write",
               nil,
               [verify_identity: false],
               policy
             )

    assert [{:authorization_denied, _data}] = decisions(ctx)
  end

  test "the record of the invocation has the final decision as well", ctx do
    for {key, value} <- [invocation_audit_mode: :required, invocation_audit_sink: Sink] do
      previous = Application.fetch_env(:arbor_capabilities, key)
      Application.put_env(:arbor_capabilities, key, value)

      on_exit(fn ->
        case previous do
          {:ok, old} -> Application.put_env(:arbor_capabilities, key, old)
          :error -> Application.delete_env(:arbor_capabilities, key)
        end
      end)
    end

    for {answer, decision} <- [
          {:ok, "allowed"},
          {{:ok, :pending_approval, "irq_policy"}, "approval_required"},
          {{:error, :policy_denied}, "refused"}
        ] do
      InvocationProvenance.run(%{principal_id: ctx.agent_id, surface: :action}, fn ->
        authorize(ctx, answer)
      end)

      assert_received {:audit, "authorization", ^decision}
    end
  end

  defp authorize(ctx, answer) do
    Security.authorize_with_policy(
      ctx.agent_id,
      @resource,
      :execute,
      [verify_identity: false],
      fn -> answer end
    )
  end

  # The decisions about this agent, without the receipts and other events.
  defp decisions(ctx) do
    for {:persist_security_event, type, %{principal_id: principal_id} = data} <-
          RecordingEventLogAdapter.invocations(),
        principal_id == ctx.agent_id,
        type in [:authorization_granted, :authorization_pending, :authorization_denied],
        do: {type, data}
  end
end
