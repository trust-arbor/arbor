defmodule Arbor.Consensus.AuthorizationE2ETest do
  @moduledoc """
  End-to-end tests for consensus facade authorization (authorize_* functions).

  Tests the full flow: CapabilityStore grant -> Security.authorize -> Consensus facade.
  Validates both authorized and unauthorized paths, plus the fail-closed path
  taken when Security is unavailable.

  This suite starts ALL required security processes so that authorization is
  fully enforced (the facade fails closed when Security is unavailable — there
  is no dev/test permissive fallback).
  """
  use ExUnit.Case, async: false

  @moduletag :fast

  alias Arbor.Security
  alias Arbor.Security.CapabilityStore

  @caller_id "agent_e2e_consensus_test"

  setup_all do
    # Start all security processes needed for Security.healthy?() to return true.
    # Order matters: Identity.Registry must start before SystemAuthority.
    security_children = [
      {Arbor.Security.Identity.Registry, []},
      {Arbor.Security.Identity.NonceCache, []},
      {Arbor.Security.Constraint.RateLimiter, []},
      {Arbor.Security.SystemAuthority, []},
      {Arbor.Security.CapabilityStore, []},
      {Arbor.Security.Reflex.Registry, []}
    ]

    for {mod, opts} <- security_children do
      unless Process.whereis(mod) do
        case Supervisor.start_child(Arbor.Security.Supervisor, {mod, opts}) do
          {:ok, _pid} -> :ok
          {:error, {:already_started, _}} -> :ok
          {:error, reason} -> raise "Failed to start #{mod}: #{inspect(reason)}"
        end
      end
    end

    # Verify Security is fully operational
    Process.sleep(20)

    unless Security.healthy?() do
      raise "Security.healthy?() returned false after starting all processes"
    end

    :ok
  end

  setup do
    # Save original config values
    original_reflex = Application.get_env(:arbor_capabilities, :reflex_checking_enabled)
    original_signing = Application.get_env(:arbor_capabilities, :capability_signing_required)
    original_strict = Application.get_env(:arbor_capabilities, :strict_identity_mode)
    original_approval = Application.get_env(:arbor_capabilities, :approval_guard_enabled)
    original_receipts = Application.get_env(:arbor_capabilities, :invocation_receipts_enabled)

    # Disable security features that add complexity beyond what we're testing
    Application.put_env(:arbor_capabilities, :reflex_checking_enabled, false)
    Application.put_env(:arbor_capabilities, :capability_signing_required, false)
    Application.put_env(:arbor_capabilities, :strict_identity_mode, false)
    Application.put_env(:arbor_capabilities, :approval_guard_enabled, false)
    Application.put_env(:arbor_capabilities, :invocation_receipts_enabled, false)

    on_exit(fn ->
      # Restore original config
      restore_env(:arbor_capabilities, :reflex_checking_enabled, original_reflex)
      restore_env(:arbor_capabilities, :capability_signing_required, original_signing)
      restore_env(:arbor_capabilities, :strict_identity_mode, original_strict)
      restore_env(:arbor_capabilities, :approval_guard_enabled, original_approval)
      restore_env(:arbor_capabilities, :invocation_receipts_enabled, original_receipts)

      # Clean up capabilities granted during tests
      if Security.capability_authorization_available?(),
        do: Arbor.Security.TestCapabilityMutation.revoke_all(@caller_id)
    end)

    :ok
  end

  defp restore_env(app, key, nil), do: Application.delete_env(app, key)
  defp restore_env(app, key, value), do: Application.put_env(app, key, value)

  # ============================================================================
  # authorize_propose/3
  # ============================================================================

  describe "authorize_propose/3" do
    test "succeeds when caller has arbor://consensus/propose capability" do
      {:ok, _cap} =
        Security.grant_fixture(
          principal: @caller_id,
          resource: "arbor://consensus/propose"
        )

      attrs = %{
        proposer: @caller_id,
        topic: :code_modification,
        description: "E2E authorized proposal"
      }

      assert {:ok, proposal_id} = Arbor.Consensus.authorize_propose(@caller_id, attrs)
      assert is_binary(proposal_id)
    end

    test "security regression: authorized caller succeeds (no re-entry deny)" do
      # Regression for the OQ-5 propose/2 <-> authorize_propose/3 re-entry bug:
      # authorize_propose/3 ran the cap check (PASS) then called propose/2 with
      # :caller_id already stripped, which hit propose/2's "no caller_id" branch
      # and denied an ALREADY-AUTHORIZED caller with :caller_id_required. Since
      # propose/2 now ALWAYS denies a caller-less submit (fail-closed in every
      # environment), bouncing through it would deny authorized callers; the fix
      # submits directly via Coordinator after the cap check instead.
      # This test MUST fail on the pre-fix code and pass after.
      {:ok, _cap} =
        Security.grant_fixture(principal: @caller_id, resource: "arbor://consensus/propose")

      attrs = %{
        proposer: @caller_id,
        topic: :code_modification,
        description: "strict mode + authorized caller"
      }

      assert {:ok, proposal_id} = Arbor.Consensus.authorize_propose(@caller_id, attrs),
             "strict mode denied an authorized caller — OQ-5 re-entry regression"

      assert is_binary(proposal_id)
    end

    test "returns unauthorized when caller lacks capability" do
      attrs = %{
        proposer: @caller_id,
        topic: :code_modification,
        description: "Should be blocked"
      }

      assert {:error, {:unauthorized, _reason}} =
               Arbor.Consensus.authorize_propose(@caller_id, attrs)
    end
  end

  # ============================================================================
  # authorize_ask/3
  # ============================================================================

  describe "authorize_ask/3" do
    test "succeeds when caller has arbor://consensus/ask capability" do
      {:ok, _cap} =
        Security.grant_fixture(
          principal: @caller_id,
          resource: "arbor://consensus/ask"
        )

      assert {:ok, proposal_id} =
               Arbor.Consensus.authorize_ask(@caller_id, "E2E advisory question")

      assert is_binary(proposal_id)
    end

    test "returns unauthorized when caller lacks capability" do
      assert {:error, {:unauthorized, _reason}} =
               Arbor.Consensus.authorize_ask(@caller_id, "Should be blocked")
    end
  end

  # ============================================================================
  # authorize_decide/3
  # ============================================================================

  describe "authorize_decide/3" do
    test "returns unauthorized when caller lacks capability" do
      assert {:error, {:unauthorized, _reason}} =
               Arbor.Consensus.authorize_decide(@caller_id, "Should be blocked")
    end

    test "passes auth when caller has arbor://consensus/decide capability" do
      {:ok, _cap} =
        Security.grant_fixture(
          principal: @caller_id,
          resource: "arbor://consensus/decide"
        )

      # decide delegates to Consult.decide which needs LLM, so we just verify
      # authorization passes (it won't return {:error, {:unauthorized, _}})
      result = Arbor.Consensus.authorize_decide(@caller_id, "E2E decision question")
      refute match?({:error, {:unauthorized, _}}, result)
    end
  end

  # ============================================================================
  # authorize_cancel/3
  # ============================================================================

  describe "authorize_cancel/3" do
    test "succeeds when caller has arbor://consensus/cancel capability" do
      {:ok, _cap} =
        Security.grant_fixture(
          principal: @caller_id,
          resource: "arbor://consensus/cancel"
        )

      # Create a proposal to cancel. The proposal's OWN authorization is not
      # under test here (the cancel cap is), so create the fixture via the
      # un-gated submit path — propose/2 now fails closed without a :caller_id.
      {:ok, proposal_id} =
        Arbor.Consensus.submit(%{
          proposer: @caller_id,
          topic: :code_modification,
          description: "Proposal to be cancelled in E2E test"
        })

      result = Arbor.Consensus.authorize_cancel(@caller_id, proposal_id)
      # Should not be unauthorized — may fail for other reasons (already decided)
      refute match?({:error, {:unauthorized, _}}, result)
    end

    test "returns unauthorized when caller lacks capability" do
      # Create a real proposal so the error is from auth, not :not_found
      {:ok, proposal_id} =
        Arbor.Consensus.submit(%{
          proposer: "agent_other",
          topic: :code_modification,
          description: "Proposal for cancel auth test"
        })

      assert {:error, {:unauthorized, _reason}} =
               Arbor.Consensus.authorize_cancel(@caller_id, proposal_id)
    end
  end

  # ============================================================================
  # Force operations require explicit capabilities
  # ============================================================================

  describe "authorize_force_approve/4" do
    test "returns unauthorized when caller lacks arbor://consensus/force_approve" do
      {:ok, proposal_id} =
        Arbor.Consensus.submit(%{
          proposer: "agent_other",
          topic: :code_modification,
          description: "Proposal for force_approve auth test"
        })

      assert {:error, {:unauthorized, _reason}} =
               Arbor.Consensus.authorize_force_approve(@caller_id, proposal_id, @caller_id)
    end

    test "passes facade auth when caller has arbor://consensus/force_approve capability" do
      # Facade-level auth requires arbor://consensus/force_approve on caller_id
      {:ok, _cap} =
        Security.grant_fixture(
          principal: @caller_id,
          resource: "arbor://consensus/force_approve"
        )

      # Coordinator-level auth requires arbor://consensus/admin on approver_id
      {:ok, _admin_cap} =
        Security.grant_fixture(
          principal: @caller_id,
          resource: "arbor://consensus/admin"
        )

      {:ok, proposal_id} =
        Arbor.Consensus.submit(%{
          proposer: "agent_other",
          topic: :code_modification,
          description: "Proposal to force approve in E2E test"
        })

      # Wait briefly for evaluation
      Process.sleep(50)

      result =
        Arbor.Consensus.authorize_force_approve(@caller_id, proposal_id, @caller_id)

      # May be authorized, or gated by approval guard (trust-tier dependent)
      assert result in [
               :ok,
               {:error, {:unauthorized, :pending_approval}},
               {:error, {:unauthorized, :escalation_disabled}}
             ] or
               not match?({:error, {:unauthorized, :no_capability}}, result)
    end

    test "propose capability does NOT authorize force_approve" do
      {:ok, _cap} =
        Security.grant_fixture(
          principal: @caller_id,
          resource: "arbor://consensus/propose"
        )

      {:ok, proposal_id} =
        Arbor.Consensus.authorize_propose(@caller_id, %{
          proposer: @caller_id,
          topic: :code_modification,
          description: "Proposal to test capability isolation"
        })

      assert {:error, {:unauthorized, _reason}} =
               Arbor.Consensus.authorize_force_approve(@caller_id, proposal_id, @caller_id)
    end
  end

  describe "authorize_force_reject/4" do
    test "returns unauthorized when caller lacks arbor://consensus/force_reject" do
      {:ok, proposal_id} =
        Arbor.Consensus.submit(%{
          proposer: "agent_other",
          topic: :code_modification,
          description: "Proposal for force_reject auth test"
        })

      assert {:error, {:unauthorized, _reason}} =
               Arbor.Consensus.authorize_force_reject(@caller_id, proposal_id, @caller_id)
    end

    test "passes facade auth when caller has arbor://consensus/force_reject capability" do
      # Facade-level auth requires arbor://consensus/force_reject on caller_id
      {:ok, _cap} =
        Security.grant_fixture(
          principal: @caller_id,
          resource: "arbor://consensus/force_reject"
        )

      # Coordinator-level auth requires arbor://consensus/admin on rejector_id
      {:ok, _admin_cap} =
        Security.grant_fixture(
          principal: @caller_id,
          resource: "arbor://consensus/admin"
        )

      {:ok, proposal_id} =
        Arbor.Consensus.submit(%{
          proposer: "agent_other",
          topic: :code_modification,
          description: "Proposal to force reject in E2E test"
        })

      Process.sleep(50)

      result =
        Arbor.Consensus.authorize_force_reject(@caller_id, proposal_id, @caller_id)

      # May be authorized, or gated by approval guard (trust-tier dependent)
      assert result in [
               :ok,
               {:error, {:unauthorized, :pending_approval}},
               {:error, {:unauthorized, :escalation_disabled}}
             ] or
               not match?({:error, {:unauthorized, :no_capability}}, result)
    end

    test "force_approve capability does NOT authorize force_reject" do
      {:ok, _cap} =
        Security.grant_fixture(
          principal: @caller_id,
          resource: "arbor://consensus/force_approve"
        )

      {:ok, proposal_id} =
        Arbor.Consensus.submit(%{
          proposer: "agent_other",
          topic: :code_modification,
          description: "Proposal to test force capability isolation"
        })

      assert {:error, {:unauthorized, _reason}} =
               Arbor.Consensus.authorize_force_reject(@caller_id, proposal_id, @caller_id)
    end
  end

  # ============================================================================
  # Fail-closed — when Security is not fully available
  # ============================================================================

  describe "fail closed when Security unavailable" do
    test "security regression (H6): operations are DENIED when Security.healthy?() returns false" do
      # The Consensus module's private authorize/2 function checks
      # security_available?() which calls Security.healthy?(). When it returns
      # false the facade now fails CLOSED in every environment — the old
      # dev/test permissive escape hatch (strict_facade_mode?) was removed so a
      # partial security outage can never silently become open authorization.
      #
      # We verify this by temporarily making Security unhealthy.
      # Use terminate_child (not GenServer.stop) to prevent supervisor auto-restart.
      :ok = Supervisor.terminate_child(Arbor.Security.Supervisor, CapabilityStore)
      Process.sleep(10)

      refute Security.healthy?(),
             "Security should be unhealthy after terminating CapabilityStore"

      # All operations must be denied with :security_unavailable, even though
      # no capabilities were granted/checked — fail closed.
      attrs = %{
        proposer: @caller_id,
        topic: :code_modification,
        description: "Fail-closed proposal"
      }

      assert {:error, {:unauthorized, :security_unavailable}} =
               Arbor.Consensus.authorize_propose(@caller_id, attrs)

      assert {:error, {:unauthorized, :security_unavailable}} =
               Arbor.Consensus.authorize_ask(@caller_id, "Fail-closed question")

      # Restart CapabilityStore so subsequent tests work
      Supervisor.restart_child(Arbor.Security.Supervisor, CapabilityStore)
      Process.sleep(20)
    end
  end
end
