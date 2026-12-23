defmodule Arbor.Security.DelegationScopeSecurityRegressionTest do
  @moduledoc """
  Security regression tests: `Capability.delegate/3` refuses a child with a
  wider scope than its parent.

  A capability can be limited to a start time, to a session, a task or a human,
  and to the agents it may be handed to. `delegate/3` took the caller's value
  for each of these over the parent's. It built children that were valid before
  their parent, belonged to another session, or could be handed on to agents
  the parent does not allow. The system authority refuses such a child at
  admission, but the contract every other caller sees did not.

  One rule was missing on the other side. `delegate/3` refuses a delegatee that
  is not on the parent's list, but the authority admitted a hand-built child for
  one, so whoever signed the delegation record could hand the capability to
  anybody.

  Both sides now apply `Capability.delegation_scope_attenuated?/2`. Every case
  here runs through both, so that they cannot drift apart unnoticed.

  Inbox item: `kernel-capability-delegate-attenuation-advisory-and-caller-metadata-provenance`
  (2026-10-27), sections 1 and 2.
  """

  use ExUnit.Case, async: false
  @moduletag :fast

  alias Arbor.Contracts.Security.{Capability, Identity}
  alias Arbor.Security
  alias Arbor.Security.Capability.Signer
  alias Arbor.Security.Identity.Registry
  alias Arbor.Security.SystemAuthority
  alias Arbor.Security.TestCapabilityMutation

  @worker "agent_delegation_scope_worker"
  @outsider "agent_delegation_scope_outsider"

  # {what the child asks for, field, parent's value, child's value}. A start
  # time is given in seconds from now.
  @wider [
    {"an earlier start", :not_before, -3600, -3601},
    {"another session", :session_id, "session_a", "session_b"},
    {"another task", :task_id, "task_a", "task_b"},
    {"another human", :principal_scope, "human_a", "human_b"},
    {"one more delegatee", :allowed_delegatees, [@worker], [@worker, @outsider]},
    {"other delegatees", :allowed_delegatees, [@worker], [@outsider]}
  ]

  @not_wider [
    {:not_before, -3600, -3600},
    {:not_before, -3600, -60},
    {:not_before, -3600, 3600},
    {:not_before, nil, -3600},
    {:session_id, "session_a", "session_a"},
    {:session_id, nil, "session_a"},
    {:task_id, "task_a", "task_a"},
    {:task_id, nil, "task_a"},
    {:principal_scope, "human_a", "human_a"},
    {:principal_scope, nil, "human_a"},
    {:allowed_delegatees, [@worker, @outsider], [@outsider, @worker]},
    {:allowed_delegatees, [@worker, @outsider], [@outsider]},
    {:allowed_delegatees, [@worker], []},
    {:allowed_delegatees, nil, [@worker]}
  ]

  setup do
    {:ok, holder} = Identity.generate(name: "delegation-scope-holder")
    :ok = Registry.register_fixture(holder)

    on_exit(fn ->
      TestCapabilityMutation.revoke_all(holder.agent_id)
      TestCapabilityMutation.revoke_all(@worker)
      Security.deregister_identity_fixture(holder.agent_id)
    end)

    {:ok, proof} =
      Security.build_signing_authority_acquisition_proof(holder.agent_id, holder.private_key,
        purpose: :delegation_scope_security_regression
      )

    {:ok, authority} = Security.open_ephemeral_signing_authority(proof, holder.private_key)

    %{holder: holder, authority: authority, now: DateTime.utc_now()}
  end

  for {label, field, parent_value, child_value} <- @wider do
    @tag field: field, parent_value: parent_value, child_value: child_value
    test "security regression: a delegated capability cannot ask for #{label}", ctx do
      parent = grant!(ctx, ctx.field, ctx.parent_value)
      asked = value(ctx, ctx.field, ctx.child_value)

      assert {:error, :widens_scope} =
               Capability.delegate(parent, @worker, [{ctx.field, asked}])

      # The facade reports the refusal, and nothing is stored.
      assert {:error, :widens_scope} =
               Security.delegate(parent.id, @worker, [
                 {ctx.field, asked},
                 {:actor_authority, ctx.authority}
               ])

      assert {:ok, []} = Security.list_capabilities(@worker)

      # The authority refuses the same child when it was built by hand.
      assert {:error, :capability_mutation_unauthorized} =
               admit_hand_built(ctx, parent, %{ctx.field => asked})
    end
  end

  test "security regression: the parent's list decides who can receive a delegated capability",
       ctx do
    for allowed <- [[@worker], []] do
      parent = grant!(ctx, :allowed_delegatees, allowed)

      assert {:error, {:delegatee_not_allowed, @outsider}} =
               Security.delegate(parent.id, @outsider, actor_authority: ctx.authority)

      # The child keeps the parent's list; only its own holder is not on it.
      assert {:error, :capability_mutation_unauthorized} =
               admit_hand_built(ctx, parent, %{principal_id: @outsider})
    end
  end

  test "a delegated capability can keep or narrow each limit of its parent", ctx do
    for {field, parent_value, child_value} <- @not_wider do
      parent = grant!(ctx, field, parent_value)
      asked = value(ctx, field, child_value)

      assert {:ok, child} = Capability.delegate(parent, @worker, [{field, asked}])
      assert Map.fetch!(child, field) == asked
      assert {:ok, _child, _receipt} = admit_hand_built(ctx, parent, %{field => asked})
    end
  end

  test "a limit that the caller leaves out or passes as nil is inherited", ctx do
    limits = for {_label, field, value, _wider} <- @wider, uniq: true, do: {field, value}

    for {field, parent_value} <- limits do
      parent = grant!(ctx, field, parent_value)
      inherited = Map.fetch!(parent, field)

      for opts <- [[], [{field, nil}]] do
        assert {:ok, child} = Capability.delegate(parent, @worker, opts)
        assert Map.fetch!(child, field) == inherited
      end

      # A child built by hand has no such default: leaving the limit out
      # removes it, so the authority refuses the child.
      assert {:error, :capability_mutation_unauthorized} =
               admit_hand_built(ctx, parent, %{field => nil})
    end
  end

  defp grant!(ctx, field, value) do
    {:ok, parent} =
      Security.grant_fixture([
        {:principal, ctx.holder.agent_id},
        {:resource, "arbor://fs/read/delegation-scope/#{System.unique_integer([:positive])}"},
        {:delegation_depth, 2},
        {field, value(ctx, field, value)}
      ])

    parent
  end

  # A delegated child assembled without Capability.delegate/3, with a
  # delegation record really signed by the holder. Every limit but the one
  # under test is the parent's.
  defp admit_hand_built(ctx, parent, fields) do
    {:ok, child} =
      Capability.new(
        resource_uri: parent.resource_uri,
        principal_id: @worker,
        parent_capability_id: parent.id,
        delegation_depth: parent.delegation_depth - 1,
        not_before: parent.not_before,
        session_id: parent.session_id,
        task_id: parent.task_id,
        principal_scope: parent.principal_scope,
        allowed_delegatees: parent.allowed_delegatees,
        metadata: %{"granter_id" => ctx.holder.agent_id}
      )

    child = struct!(child, fields)
    link = Signer.sign_delegation(parent, child, ctx.holder.private_key)
    child = %{child | delegation_chain: parent.delegation_chain ++ [link]}

    SystemAuthority.authorize_capability_mutation(ctx.authority, :delegate, child)
  end

  defp value(ctx, :not_before, seconds) when is_integer(seconds),
    do: DateTime.add(ctx.now, seconds)

  defp value(_ctx, _field, value), do: value
end
