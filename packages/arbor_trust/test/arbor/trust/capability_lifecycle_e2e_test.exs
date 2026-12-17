defmodule Arbor.Trust.CapabilityLifecycleE2ETest do
  @moduledoc """
  End-to-end tests for the full capability lifecycle.

  Covers: grant -> use -> revoke -> verify revoked, plus delegation,
  expiry, max_uses, not_before, wildcard matching, and session scoping.

  Exercises the real authorization pipeline through Security.authorize/3,
  CapabilityStore, and the Capability struct validation.
  """
  use ExUnit.Case, async: false
  @moduletag :fast

  alias Arbor.Contracts.Security.Capability
  alias Arbor.Security
  alias Arbor.Security.CapabilityStore
  import Arbor.Trust.TestHelpers, only: [actor_authority!: 0]

  setup do
    ensure_security_started()

    # Save previous config values
    prev_reflex = Application.get_env(:arbor_capabilities, :reflex_checking_enabled)
    prev_signing = Application.get_env(:arbor_capabilities, :capability_signing_required)
    prev_identity = Application.get_env(:arbor_capabilities, :strict_identity_mode)
    prev_approval = Application.get_env(:arbor_capabilities, :approval_guard_enabled)
    prev_receipts = Application.get_env(:arbor_capabilities, :invocation_receipts_enabled)

    prev_delegation =
      Application.get_env(:arbor_capabilities, :delegation_chain_verification_enabled)

    # Disable security features that interfere with capability-focused tests
    Application.put_env(:arbor_capabilities, :reflex_checking_enabled, false)
    Application.put_env(:arbor_capabilities, :capability_signing_required, false)
    Application.put_env(:arbor_capabilities, :strict_identity_mode, false)
    Application.put_env(:arbor_capabilities, :approval_guard_enabled, false)
    Application.put_env(:arbor_capabilities, :invocation_receipts_enabled, false)
    Application.put_env(:arbor_capabilities, :delegation_chain_verification_enabled, false)

    {actor_identity, actor_authority} = actor_authority!()
    agent_id = actor_identity.agent_id

    on_exit(fn ->
      restore_config(:reflex_checking_enabled, prev_reflex)
      restore_config(:capability_signing_required, prev_signing)
      restore_config(:strict_identity_mode, prev_identity)
      restore_config(:approval_guard_enabled, prev_approval)
      restore_config(:invocation_receipts_enabled, prev_receipts)
      restore_config(:delegation_chain_verification_enabled, prev_delegation)
    end)

    {:ok, agent_id: agent_id, actor_identity: actor_identity, actor_authority: actor_authority}
  end

  # ===========================================================================
  # 1. Grant and Use
  # ===========================================================================

  describe "grant and use" do
    test "agent with granted capability is authorized", %{agent_id: agent_id} do
      grant_capability(agent_id, "arbor://test/execute")

      assert {:ok, :authorized} =
               Security.authorize(agent_id, "arbor://test/execute", :execute)
    end

    test "agent without capability is unauthorized", %{agent_id: agent_id} do
      # No capability granted
      assert {:error, :unauthorized} =
               Security.authorize(agent_id, "arbor://test/execute", :execute)
    end

    test "capability for one resource does not authorize another", %{agent_id: agent_id} do
      grant_capability(agent_id, "arbor://test/allowed")

      assert {:ok, :authorized} =
               Security.authorize(agent_id, "arbor://test/allowed", :execute)

      assert {:error, :unauthorized} =
               Security.authorize(agent_id, "arbor://fs/read/secret", :read)
    end
  end

  # ===========================================================================
  # 2. Revoke
  # ===========================================================================

  describe "revoke" do
    test "revoking a capability blocks subsequent authorization", %{
      agent_id: agent_id,
      actor_authority: actor_authority
    } do
      cap = grant_capability(agent_id, "arbor://shell/exec/echo")

      # Should work before revocation
      assert {:ok, :authorized} =
               Security.authorize(agent_id, "arbor://shell/exec/echo", :execute)

      # Revoke
      assert :ok = Security.revoke(cap.id, actor_authority: actor_authority)

      # Should fail after revocation
      assert {:error, :unauthorized} =
               Security.authorize(agent_id, "arbor://shell/exec/echo", :execute)
    end

    test "revoking a non-existent capability returns error", %{
      actor_authority: actor_authority
    } do
      assert {:error, :not_found} =
               Security.revoke("cap_nonexistent_id", actor_authority: actor_authority)
    end
  end

  # ===========================================================================
  # 3. Expiry
  # ===========================================================================

  describe "expiry" do
    test "expired capability is not authorized", %{agent_id: agent_id} do
      # Grant with expires_at in the past (granted_at must be before expires_at
      # for validation to pass, so set granted_at further in the past)
      past_granted = DateTime.add(DateTime.utc_now(), -7200, :second)
      past_expires = DateTime.add(DateTime.utc_now(), -3600, :second)

      cap = %Capability{
        id: canonical_cap_id(),
        resource_uri: "arbor://test/expired",
        principal_id: agent_id,
        granted_at: past_granted,
        expires_at: past_expires,
        constraints: %{},
        delegation_depth: 0,
        delegation_chain: [],
        metadata: %{test: true}
      }

      {:ok, :stored} = Arbor.Security.TestCapabilityMutation.put_capability(cap)

      # Should fail because capability has expired
      assert {:error, :unauthorized} =
               Security.authorize(agent_id, "arbor://test/expired", :execute)
    end

    test "capability with future expiry is authorized", %{agent_id: agent_id} do
      future_expires = DateTime.add(DateTime.utc_now(), 3600, :second)

      cap = %Capability{
        id: canonical_cap_id(),
        resource_uri: "arbor://test/future",
        principal_id: agent_id,
        granted_at: DateTime.utc_now(),
        expires_at: future_expires,
        constraints: %{},
        delegation_depth: 0,
        delegation_chain: [],
        metadata: %{test: true}
      }

      {:ok, :stored} = Arbor.Security.TestCapabilityMutation.put_capability(cap)

      assert {:ok, :authorized} =
               Security.authorize(agent_id, "arbor://test/future", :execute)
    end
  end

  # ===========================================================================
  # 4. max_uses
  # ===========================================================================

  describe "max_uses" do
    test "capability with max_uses is auto-revoked after limit", %{agent_id: agent_id} do
      cap = %Capability{
        id: canonical_cap_id(),
        resource_uri: "arbor://test/limited",
        principal_id: agent_id,
        granted_at: DateTime.utc_now(),
        expires_at: nil,
        constraints: %{},
        delegation_depth: 0,
        delegation_chain: [],
        max_uses: 2,
        metadata: %{test: true}
      }

      {:ok, :stored} = Arbor.Security.TestCapabilityMutation.put_capability(cap)

      # First use — should succeed
      assert {:ok, :authorized} =
               Security.authorize(agent_id, "arbor://test/limited", :execute)

      # Second use — should succeed (and trigger auto-revoke since count reaches max)
      assert {:ok, :authorized} =
               Security.authorize(agent_id, "arbor://test/limited", :execute)

      # Third use — should fail because capability was auto-revoked
      assert {:error, :unauthorized} =
               Security.authorize(agent_id, "arbor://test/limited", :execute)
    end

    test "capability without max_uses allows unlimited authorizations", %{agent_id: agent_id} do
      grant_capability(agent_id, "arbor://test/unlimited")

      # Authorize many times — all should succeed
      for _ <- 1..10 do
        assert {:ok, :authorized} =
                 Security.authorize(
                   agent_id,
                   "arbor://test/unlimited",
                   :execute
                 )
      end
    end
  end

  # ===========================================================================
  # 5. not_before
  # ===========================================================================

  describe "not_before" do
    test "capability with future not_before is not yet valid", %{agent_id: agent_id} do
      future_not_before = DateTime.add(DateTime.utc_now(), 3600, :second)

      cap = %Capability{
        id: canonical_cap_id(),
        resource_uri: "arbor://test/future_start",
        principal_id: agent_id,
        granted_at: DateTime.utc_now(),
        expires_at: nil,
        not_before: future_not_before,
        constraints: %{},
        delegation_depth: 0,
        delegation_chain: [],
        metadata: %{test: true}
      }

      {:ok, :stored} = Arbor.Security.TestCapabilityMutation.put_capability(cap)

      # Should fail because not_before is in the future
      # Capability.valid?/1 checks not_before_passed?, which causes
      # find_authorizing to skip this capability
      assert {:error, :unauthorized} =
               Security.authorize(agent_id, "arbor://test/future_start", :execute)
    end

    test "capability with past not_before is valid", %{agent_id: agent_id} do
      past_not_before = DateTime.add(DateTime.utc_now(), -3600, :second)

      cap = %Capability{
        id: canonical_cap_id(),
        resource_uri: "arbor://test/past_start",
        principal_id: agent_id,
        granted_at: DateTime.add(DateTime.utc_now(), -7200, :second),
        expires_at: nil,
        not_before: past_not_before,
        constraints: %{},
        delegation_depth: 0,
        delegation_chain: [],
        metadata: %{test: true}
      }

      {:ok, :stored} = Arbor.Security.TestCapabilityMutation.put_capability(cap)

      assert {:ok, :authorized} =
               Security.authorize(agent_id, "arbor://test/past_start", :execute)
    end
  end

  # ===========================================================================
  # 6. Wildcard Matching
  # ===========================================================================

  describe "wildcard matching" do
    test "concrete grant does not cover its subtree (C8 hardening)", %{agent_id: agent_id} do
      # C8/H8 review hardening (2026-06-09): a CONCRETE capability URI (no
      # trailing /* or /**) grants ONLY its exact resource. It is NOT a silent
      # /** — sub-resources are denied by the shared capability URI matcher.
      grant_capability(agent_id, "arbor://test/tool")

      # Exact resource authorizes...
      assert {:ok, :authorized} =
               Security.authorize(agent_id, "arbor://test/tool", :execute)

      # ...but the subtree does NOT (would have been a silent /** pre-fix).
      assert {:error, :unauthorized} =
               Security.authorize(agent_id, "arbor://test/tool/sub", :execute)
    end

    test "single-level wildcard /* matches one segment of sub-resources", %{agent_id: agent_id} do
      # Subtree access is opt-in via an explicit wildcard.
      grant_capability(agent_id, "arbor://test/group/*")

      assert {:ok, :authorized} =
               Security.authorize(agent_id, "arbor://test/group/a", :execute)

      assert {:ok, :authorized} =
               Security.authorize(agent_id, "arbor://test/group/b", :execute)
    end

    test "glob wildcard /** matches deeply nested resources", %{agent_id: agent_id} do
      grant_capability(agent_id, "arbor://fs/read/**")

      assert {:ok, :authorized} =
               Security.authorize(agent_id, "arbor://fs/read/home/user/docs", :read)

      assert {:ok, :authorized} =
               Security.authorize(agent_id, "arbor://fs/read/etc/config", :read)
    end

    test "exact match does not match unrelated resources", %{agent_id: agent_id} do
      grant_capability(agent_id, "arbor://test/specific_tool")

      # Exact resource should work
      assert {:ok, :authorized} =
               Security.authorize(agent_id, "arbor://test/specific_tool", :execute)

      # Different resource should not match
      assert {:error, :unauthorized} =
               Security.authorize(agent_id, "arbor://test/other_tool", :execute)
    end

    test "wildcard prefix match is boundary-aware", %{agent_id: agent_id} do
      # A wildcard grant matches sub-paths only at a segment boundary, so a
      # sibling with a similar name does not inherit access.
      grant_capability(agent_id, "arbor://fs/read/home/**")

      # Sub-path matches (boundary at /)
      assert {:ok, :authorized} =
               Security.authorize(agent_id, "arbor://fs/read/home/docs", :read)

      # Similar name without a boundary should NOT match
      assert {:error, :unauthorized} =
               Security.authorize(agent_id, "arbor://fs/read/home_config", :read)
    end
  end

  # ===========================================================================
  # 7. Delegation
  # ===========================================================================

  describe "delegation" do
    test "delegated capability authorizes the delegatee", %{
      agent_id: agent_id,
      actor_identity: actor_identity,
      actor_authority: actor_authority
    } do
      delegatee_id = "agent_delegatee_#{:erlang.unique_integer([:positive])}"

      # Grant parent capability with delegation_depth: 1
      {:ok, parent_cap} =
        Security.grant(
          principal: agent_id,
          resource: "arbor://test/delegated",
          delegation_depth: 1,
          actor_authority: actor_authority
        )

      # Delegate to another agent
      {:ok, delegated_cap} =
        Security.delegate(parent_cap.id, delegatee_id,
          actor_authority: actor_authority,
          delegator_private_key: actor_identity.private_key
        )

      # Delegatee should be authorized
      assert {:ok, :authorized} =
               Security.authorize(
                 delegatee_id,
                 "arbor://test/delegated",
                 :execute
               )

      # Verify the delegated cap has reduced delegation depth
      assert delegated_cap.delegation_depth == 0
      assert delegated_cap.parent_capability_id == parent_cap.id
    end

    test "delegation_depth: 0 prevents further delegation", %{
      agent_id: agent_id,
      actor_identity: actor_identity,
      actor_authority: actor_authority
    } do
      delegatee_id = "agent_delegatee_#{:erlang.unique_integer([:positive])}"

      # Grant non-delegatable capability (depth: 0)
      {:ok, parent_cap} =
        Security.grant(
          principal: agent_id,
          resource: "arbor://test/nondelegatable",
          delegation_depth: 0,
          actor_authority: actor_authority
        )

      # Should fail to delegate
      assert {:error, :delegation_depth_exhausted} =
               Security.delegate(parent_cap.id, delegatee_id,
                 actor_authority: actor_authority,
                 delegator_private_key: actor_identity.private_key
               )
    end

    # Changed 2026-11-22 (Hysun's decision): this test used to pin the
    # opposite, that a delegated capability outlived a plain revoke of its
    # parent and only cascade_revoke/2 removed it.
    test "security regression: revoking the parent revokes the delegated capability",
         %{
           agent_id: agent_id,
           actor_identity: actor_identity,
           actor_authority: actor_authority
         } do
      delegatee_id = "agent_delegatee_#{:erlang.unique_integer([:positive])}"

      {:ok, parent_cap} =
        Security.grant(
          principal: agent_id,
          resource: "arbor://test/cascade",
          delegation_depth: 2,
          actor_authority: actor_authority
        )

      {:ok, _delegated_cap} =
        Security.delegate(parent_cap.id, delegatee_id,
          actor_authority: actor_authority,
          delegator_private_key: actor_identity.private_key
        )

      assert {:ok, :authorized} =
               Security.authorize(delegatee_id, "arbor://test/cascade", :execute)

      :ok = Security.revoke(parent_cap.id, actor_authority: actor_authority)

      assert {:error, _unauthorized} =
               Security.authorize(delegatee_id, "arbor://test/cascade", :execute)
    end

    test "cascade_revoke removes parent and delegated capabilities", %{
      agent_id: agent_id,
      actor_identity: actor_identity,
      actor_authority: actor_authority
    } do
      delegatee_id = "agent_delegatee_#{:erlang.unique_integer([:positive])}"

      {:ok, parent_cap} =
        Security.grant(
          principal: agent_id,
          resource: "arbor://test/cascade_full",
          delegation_depth: 2,
          actor_authority: actor_authority
        )

      {:ok, _delegated_cap} =
        Security.delegate(parent_cap.id, delegatee_id,
          actor_authority: actor_authority,
          delegator_private_key: actor_identity.private_key
        )

      # Cascade revoke the parent
      assert {:ok, count} =
               Security.cascade_revoke(parent_cap.id, actor_authority: actor_authority)

      assert count >= 2

      # Both parent and delegatee should be unauthorized
      assert {:error, :unauthorized} =
               Security.authorize(
                 agent_id,
                 "arbor://test/cascade_full",
                 :execute
               )

      assert {:error, :unauthorized} =
               Security.authorize(
                 delegatee_id,
                 "arbor://test/cascade_full",
                 :execute
               )
    end
  end

  # ===========================================================================
  # 8. Session-Scoped Capabilities
  # ===========================================================================

  describe "session-scoped capabilities" do
    test "session-scoped capability works in correct session", %{agent_id: agent_id} do
      session_id = "session_#{:erlang.unique_integer([:positive])}"

      cap = %Capability{
        id: canonical_cap_id(),
        resource_uri: "arbor://test/session",
        principal_id: agent_id,
        granted_at: DateTime.utc_now(),
        expires_at: nil,
        constraints: %{},
        delegation_depth: 0,
        delegation_chain: [],
        session_id: session_id,
        metadata: %{test: true}
      }

      {:ok, :stored} = Arbor.Security.TestCapabilityMutation.put_capability(cap)

      # Authorized with matching session_id
      assert {:ok, :authorized} =
               Security.authorize(
                 agent_id,
                 "arbor://test/session",
                 :execute,
                 session_id: session_id
               )
    end

    test "session-scoped capability fails in wrong session", %{agent_id: agent_id} do
      session_id = "session_#{:erlang.unique_integer([:positive])}"
      wrong_session = "session_wrong_#{:erlang.unique_integer([:positive])}"

      cap = %Capability{
        id: canonical_cap_id(),
        resource_uri: "arbor://test/session_locked",
        principal_id: agent_id,
        granted_at: DateTime.utc_now(),
        expires_at: nil,
        constraints: %{},
        delegation_depth: 0,
        delegation_chain: [],
        session_id: session_id,
        metadata: %{test: true}
      }

      {:ok, :stored} = Arbor.Security.TestCapabilityMutation.put_capability(cap)

      # Should fail with wrong session
      assert {:error, :scope_mismatch} =
               Security.authorize(
                 agent_id,
                 "arbor://test/session_locked",
                 :execute,
                 session_id: wrong_session
               )
    end

    test "session-scoped capability fails when no session provided", %{agent_id: agent_id} do
      session_id = "session_#{:erlang.unique_integer([:positive])}"

      cap = %Capability{
        id: canonical_cap_id(),
        resource_uri: "arbor://test/session_required",
        principal_id: agent_id,
        granted_at: DateTime.utc_now(),
        expires_at: nil,
        constraints: %{},
        delegation_depth: 0,
        delegation_chain: [],
        session_id: session_id,
        metadata: %{test: true}
      }

      {:ok, :stored} = Arbor.Security.TestCapabilityMutation.put_capability(cap)

      # No session_id in opts — should fail scope check
      assert {:error, :scope_mismatch} =
               Security.authorize(
                 agent_id,
                 "arbor://test/session_required",
                 :execute
               )
    end

    test "unscoped capability works regardless of session context", %{agent_id: agent_id} do
      grant_capability(agent_id, "arbor://test/unscoped")

      # Works without session
      assert {:ok, :authorized} =
               Security.authorize(
                 agent_id,
                 "arbor://test/unscoped",
                 :execute
               )

      # Works with any session
      assert {:ok, :authorized} =
               Security.authorize(
                 agent_id,
                 "arbor://test/unscoped",
                 :execute,
                 session_id: "session_any"
               )
    end
  end

  # ===========================================================================
  # 9. Full Lifecycle (integration)
  # ===========================================================================

  describe "full lifecycle" do
    test "grant -> authorize -> revoke -> verify revoked", %{
      agent_id: agent_id,
      actor_authority: actor_authority
    } do
      # Step 1: Grant
      {:ok, cap} =
        Security.grant(
          principal: agent_id,
          resource: "arbor://test/lifecycle",
          actor_authority: actor_authority
        )

      assert cap.principal_id == agent_id
      assert cap.resource_uri == "arbor://test/lifecycle"

      # Step 2: Authorize (should succeed)
      assert {:ok, :authorized} =
               Security.authorize(
                 agent_id,
                 "arbor://test/lifecycle",
                 :execute
               )

      # Step 3: List capabilities (should include our cap)
      {:ok, caps} = Security.list_capabilities(agent_id)
      assert Enum.any?(caps, &(&1.id == cap.id))

      # Step 4: Revoke
      assert :ok = Security.revoke(cap.id, actor_authority: actor_authority)

      # Step 5: Verify revoked
      assert {:error, :unauthorized} =
               Security.authorize(
                 agent_id,
                 "arbor://test/lifecycle",
                 :execute
               )

      # Step 6: List should no longer include the cap
      {:ok, caps_after} = Security.list_capabilities(agent_id)
      refute Enum.any?(caps_after, &(&1.id == cap.id))
    end
  end

  # ===========================================================================
  # Helpers
  # ===========================================================================

  # The capability audit journal (2026-09-24) admits only canonical
  # `cap_<32 hex>` ids, the form Capability.new/1 generates.
  defp canonical_cap_id, do: "cap_" <> Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)

  defp grant_capability(agent_id, resource_uri) do
    cap = %Capability{
      id: canonical_cap_id(),
      resource_uri: resource_uri,
      principal_id: agent_id,
      granted_at: DateTime.utc_now(),
      expires_at: nil,
      constraints: %{},
      delegation_depth: 0,
      delegation_chain: [],
      metadata: %{test: true}
    }

    {:ok, :stored} = Arbor.Security.TestCapabilityMutation.put_capability(cap)
    cap
  end

  defp ensure_security_started do
    security_children = [
      {Arbor.Security.Identity.Registry, []},
      {Arbor.Security.Identity.NonceCache, []},
      {Arbor.Security.SystemAuthority, []},
      {CapabilityStore, []},
      {Arbor.Security.Reflex.Registry, []}
    ]

    if Process.whereis(Arbor.Security.Supervisor) do
      for child <- security_children do
        try do
          case Supervisor.start_child(Arbor.Security.Supervisor, child) do
            {:ok, _pid} -> :ok
            {:error, {:already_started, _pid}} -> :ok
            {:error, :already_present} -> :ok
            _other -> :ok
          end
        catch
          :exit, _ -> :ok
        end
      end
    end
  end

  defp restore_config(key, nil), do: Application.delete_env(:arbor_capabilities, key)
  defp restore_config(key, value), do: Application.put_env(:arbor_capabilities, key, value)
end
