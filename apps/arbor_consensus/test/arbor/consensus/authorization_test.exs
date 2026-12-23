defmodule Arbor.Consensus.AuthorizationTest do
  use ExUnit.Case, async: false

  @moduletag :fast
  @moduletag :integration

  alias Arbor.Consensus.TestHelpers
  alias Arbor.Security

  @caller_id "agent_test_caller"

  # Keep approval delivery deterministic; capability checks use real Security.
  defmodule ApprovalRequests do
    def submit(_proposal, _opts) do
      send(self(), :approval_requested)
      {:ok, "prop_waiting"}
    end
  end

  setup_all do
    # The consensus facade fails CLOSED when Security is unavailable, so these
    # "delegates ... when security permits" tests must run with a genuinely
    # healthy Security subsystem and a real capability grant — there is no more
    # dev/test permissive fallback to lean on. Start all the processes
    # Security.healthy?() requires (same set + order as authorization_e2e_test).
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

    # Don't require capability signatures for these facade delegation tests.
    original_signing = Application.get_env(:arbor_capabilities, :capability_signing_required)
    Application.put_env(:arbor_capabilities, :capability_signing_required, false)

    Process.sleep(20)

    unless Security.healthy?() do
      raise "Security.healthy?() returned false after starting all processes"
    end

    on_exit(fn ->
      if is_nil(original_signing) do
        Application.delete_env(:arbor_capabilities, :capability_signing_required)
      else
        Application.put_env(:arbor_capabilities, :capability_signing_required, original_signing)
      end
    end)

    :ok
  end

  setup do
    # Security is healthy (started in setup_all); grant the consensus
    # capabilities so authorize/2 genuinely PERMITS via a real capability check.
    grant_consensus_capabilities(@caller_id)
    :ok
  end

  setup context do
    if context[:requires_approval] do
      for {key, value} <- [
            consensus_escalation_enabled: true,
            consensus_module: ApprovalRequests,
            use_interaction_router_for_approval: false
          ] do
        original = Application.fetch_env(:arbor_capabilities, key)
        Application.put_env(:arbor_capabilities, key, value)

        on_exit(fn ->
          case original do
            {:ok, value} -> Application.put_env(:arbor_capabilities, key, value)
            :error -> Application.delete_env(:arbor_capabilities, key)
          end
        end)
      end

      caller_id = "agent_approval_#{System.unique_integer([:positive])}"

      {:ok, cap} =
        Arbor.Contracts.Security.Capability.new(
          resource_uri: "arbor://consensus/#{context.requires_approval}",
          principal_id: caller_id,
          actions: [:all],
          constraints: %{requires_approval: true}
        )

      Arbor.Security.TestCapabilityMutation.put_capability(cap)
      {:ok, approval_caller: caller_id}
    else
      :ok
    end
  end

  describe "authorize_propose/3" do
    @tag requires_approval: :propose
    test "security regression: pending approval does not submit a proposal", ctx do
      before = MapSet.new(Arbor.Consensus.list_proposals(), & &1.id)

      assert {:error, {:unauthorized, {:pending_approval, "prop_waiting"}}} =
               Arbor.Consensus.authorize_propose(ctx.approval_caller, %{
                 proposer: ctx.approval_caller,
                 topic: :code_modification,
                 description: "Approval required"
               })

      assert_received :approval_requested
      assert MapSet.new(Arbor.Consensus.list_proposals(), & &1.id) == before
    end

    test "delegates to propose when security permits" do
      attrs = %{
        proposer: @caller_id,
        topic: :code_modification,
        description: "Test proposal via authorize_propose",
        context: %{}
      }

      assert {:ok, proposal_id} = Arbor.Consensus.authorize_propose(@caller_id, attrs)
      assert is_binary(proposal_id)
    end
  end

  describe "authorize_ask/3" do
    @tag requires_approval: :ask
    test "security regression: pending approval does not submit a question", ctx do
      before = MapSet.new(Arbor.Consensus.list_proposals(), & &1.id)

      assert {:error, {:unauthorized, {:pending_approval, "prop_waiting"}}} =
               Arbor.Consensus.authorize_ask(ctx.approval_caller, "Approval required")

      assert_received :approval_requested
      assert MapSet.new(Arbor.Consensus.list_proposals(), & &1.id) == before
    end

    test "delegates to ask when security permits" do
      assert {:ok, proposal_id} =
               Arbor.Consensus.authorize_ask(@caller_id, "Test advisory question")

      assert is_binary(proposal_id)
    end
  end

  describe "authorize_cancel/3" do
    @tag requires_approval: :cancel
    test "security regression: pending approval does not cancel a proposal", ctx do
      {:ok, proposal_id} =
        Arbor.Consensus.authorize_propose(
          @caller_id,
          %{proposer: @caller_id, topic: :code_modification, description: "Keep pending"},
          human_approval: true
        )

      assert {:ok, :pending} = Arbor.Consensus.get_status(proposal_id)

      assert {:error, {:unauthorized, {:pending_approval, "prop_waiting"}}} =
               Arbor.Consensus.authorize_cancel(ctx.approval_caller, proposal_id)

      assert_received :approval_requested
      assert {:ok, :pending} = Arbor.Consensus.get_status(proposal_id)
    end

    test "delegates to cancel when security permits" do
      # propose/2 fails closed without an authenticated :caller_id. @caller_id was
      # granted arbor://consensus/propose in setup, so authenticate for real.
      {:ok, proposal_id} =
        Arbor.Consensus.propose(
          %{
            proposer: @caller_id,
            topic: :code_modification,
            description: "Proposal to cancel"
          },
          human_approval: true,
          caller_id: @caller_id
        )

      assert :ok = Arbor.Consensus.authorize_cancel(@caller_id, proposal_id)
      assert {:ok, :vetoed} = Arbor.Consensus.get_status(proposal_id)
    end
  end

  describe "authorize_force_approve/4" do
    test "delegates to force_approve when security permits" do
      # @caller_id was granted arbor://consensus/propose in setup; authenticate
      # the create so propose/2 doesn't fail closed on a missing :caller_id.
      {:ok, proposal_id} =
        Arbor.Consensus.propose(
          %{
            proposer: @caller_id,
            topic: :code_modification,
            description: "Proposal to force approve"
          },
          caller_id: @caller_id
        )

      # Wait briefly for evaluation to complete
      Process.sleep(50)

      admin =
        TestHelpers.override_admin!([
          "arbor://consensus/force_approve",
          "arbor://consensus/admin"
        ])

      proof = TestHelpers.override_proof(admin, :approve, proposal_id)

      assert :ok =
               Arbor.Consensus.authorize_force_approve(
                 admin.agent_id,
                 proposal_id,
                 admin.agent_id,
                 proof
               )

      assert {:ok, :approved} = Arbor.Consensus.get_status(proposal_id)
    end
  end

  describe "authorize_force_reject/4" do
    test "delegates to force_reject when security permits" do
      # @caller_id was granted arbor://consensus/propose in setup; authenticate
      # the create so propose/2 doesn't fail closed on a missing :caller_id.
      {:ok, proposal_id} =
        Arbor.Consensus.propose(
          %{
            proposer: @caller_id,
            topic: :code_modification,
            description: "Proposal to force reject"
          },
          caller_id: @caller_id
        )

      Process.sleep(50)

      admin =
        TestHelpers.override_admin!(["arbor://consensus/force_reject", "arbor://consensus/admin"])

      proof = TestHelpers.override_proof(admin, :reject, proposal_id)

      assert :ok =
               Arbor.Consensus.authorize_force_reject(
                 admin.agent_id,
                 proposal_id,
                 admin.agent_id,
                 proof
               )

      assert {:ok, :rejected} = Arbor.Consensus.get_status(proposal_id)
    end
  end

  describe "authorize_decide/3" do
    @tag requires_approval: :decide
    test "security regression: pending approval does not run the decision engine", ctx do
      caller = self()

      runner = fn _graph, _opts ->
        send(caller, :decision_engine_ran)
        {:error, :unexpected_execution}
      end

      assert {:error, {:unauthorized, {:pending_approval, "prop_waiting"}}} =
               Arbor.Consensus.authorize_decide(ctx.approval_caller, "Approval required",
                 engine_runner: runner
               )

      assert_received :approval_requested
      refute_received :decision_engine_ran
    end

    @tag :llm
    test "delegates to decide when security permits" do
      # decide requires LLM — tag as :llm
      result = Arbor.Consensus.authorize_decide(@caller_id, "Should we test?")
      refute match?({:error, {:unauthorized, _}}, result)
    end
  end

  describe "function signatures" do
    test "all authorize_* functions are exported" do
      exports = Arbor.Consensus.__info__(:functions)

      assert {:authorize_propose, 2} in exports or {:authorize_propose, 3} in exports
      assert {:authorize_ask, 2} in exports or {:authorize_ask, 3} in exports
      assert {:authorize_decide, 2} in exports or {:authorize_decide, 3} in exports
      assert {:authorize_cancel, 2} in exports or {:authorize_cancel, 3} in exports
      assert {:authorize_force_approve, 3} in exports or {:authorize_force_approve, 4} in exports
      assert {:authorize_force_reject, 3} in exports or {:authorize_force_reject, 4} in exports
    end
  end

  # Grant wildcard consensus capabilities. Security is started in setup_all and
  # the facade fails closed when it is unavailable, so this grant is what makes
  # the "...when security permits" delegation paths genuinely PERMIT.
  defp grant_consensus_capabilities(caller_id) do
    if Code.ensure_loaded?(Arbor.Security.CapabilityStore) and
         Process.whereis(Arbor.Security.CapabilityStore) != nil do
      consensus_uris = [
        "arbor://consensus/propose",
        "arbor://consensus/ask",
        "arbor://consensus/cancel",
        "arbor://consensus/force_approve",
        "arbor://consensus/force_reject",
        "arbor://consensus/decide"
      ]

      for uri <- consensus_uris do
        {:ok, cap} =
          Arbor.Contracts.Security.Capability.new(
            resource_uri: uri,
            principal_id: caller_id,
            actions: [:all]
          )

        Arbor.Security.TestCapabilityMutation.put_capability(cap)
      end
    end
  end
end
