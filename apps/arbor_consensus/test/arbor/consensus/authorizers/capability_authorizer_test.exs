defmodule Arbor.Consensus.Authorizers.CapabilityAuthorizerTest do
  use ExUnit.Case, async: false
  @moduletag :fast

  alias Arbor.Consensus.Authorizers.CapabilityAuthorizer
  alias Arbor.Contracts.Consensus.{CouncilDecision, Proposal}

  defp build_proposal(attrs) do
    defaults = %{
      proposer: "agent_oq5_default",
      topic: :code_modification,
      description: "test proposal",
      context: %{}
    }

    {:ok, p} = Proposal.new(Map.merge(defaults, Map.new(attrs)))
    p
  end

  describe "authorize_proposal/1 (OQ-5)" do
    test "denies proposers without arbor://consensus/propose capability" do
      proposal =
        build_proposal(
          id: "prop_oq5_1",
          proposer: "agent_oq5_unprivileged_#{System.unique_integer([:positive])}",
          topic: :code_modification,
          description: "denied proposal"
        )

      assert {:error, {:unauthorized, _reason}} =
               CapabilityAuthorizer.authorize_proposal(proposal)
    end

    test "defaults topic-derived URI when proposal carries an atom topic" do
      proposal =
        build_proposal(
          id: "prop_oq5_3",
          proposer: "agent_oq5_no_topic_#{System.unique_integer([:positive])}",
          topic: :general,
          description: "no topic"
        )

      # Doesn't assert :ok (no caps granted), but the call must reach the
      # security layer with a well-formed URI — i.e. it returns an
      # :unauthorized error, NOT an :invalid_principal error.
      assert {:error, {:unauthorized, reason}} =
               CapabilityAuthorizer.authorize_proposal(proposal)

      refute reason == :invalid_principal
    end
  end

  describe "authorize_execution/2 (OQ-5)" do
    test "denies execution without arbor://consensus/execute capability" do
      proposal =
        build_proposal(
          id: "prop_oq5_4",
          proposer: "agent_oq5_exec_#{System.unique_integer([:positive])}",
          topic: :general,
          description: "denied execution"
        )

      decision = %CouncilDecision{
        id: "dec_oq5_4",
        proposal_id: proposal.id,
        decision: :approved,
        required_quorum: 1,
        quorum_met: true,
        created_at: DateTime.utc_now(),
        decided_at: DateTime.utc_now()
      }

      assert {:error, {:unauthorized, _reason}} =
               CapabilityAuthorizer.authorize_execution(proposal, decision)
    end

    # Until 2026-12-23 the registry did not know the execute URI, so with the
    # registry enforced, as in dev and prod, no grant could ever satisfy it.
    test "a proposer with the capabilities passes both checks while the registry is enforced" do
      previous = Application.fetch_env(:arbor_capabilities, :uri_registry_enforcement)
      Application.put_env(:arbor_capabilities, :uri_registry_enforcement, true)

      on_exit(fn ->
        case previous do
          {:ok, value} ->
            Application.put_env(:arbor_capabilities, :uri_registry_enforcement, value)

          :error ->
            Application.delete_env(:arbor_capabilities, :uri_registry_enforcement)
        end
      end)

      :ok = Arbor.Security.TestBootstrap.start!()
      {:ok, identity} = Arbor.Contracts.Security.Identity.generate(name: "proposer")
      :ok = Arbor.Security.register_identity_fixture(identity)
      on_exit(fn -> _ = Arbor.Security.deregister_identity_fixture(identity.agent_id) end)

      for operation <- ["propose", "execute"] do
        {:ok, capability} =
          Arbor.Security.grant_fixture(
            principal: identity.agent_id,
            resource: "arbor://consensus/#{operation}/general"
          )

        on_exit(fn -> _ = Arbor.Security.revoke_fixture(capability.id) end)
      end

      proposal = build_proposal(proposer: identity.agent_id, topic: :general)

      decision = %CouncilDecision{
        id: "dec_oq5_5",
        proposal_id: proposal.id,
        decision: :approved,
        required_quorum: 1,
        quorum_met: true,
        created_at: DateTime.utc_now(),
        decided_at: DateTime.utc_now()
      }

      assert :ok = CapabilityAuthorizer.authorize_proposal(proposal)
      assert :ok = CapabilityAuthorizer.authorize_execution(proposal, decision)
    end
  end
end
