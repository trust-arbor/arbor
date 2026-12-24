defmodule Arbor.Security.EscalationTest do
  use ExUnit.Case, async: false
  @moduletag :fast

  alias Arbor.Security.Config
  alias Arbor.Security.Escalation

  defmodule FakeInteractionRouter do
    @moduledoc false
    use Agent
    @behaviour Arbor.Security.Contracts.InteractionRouter

    def child_spec(_opts) do
      %{
        id: __MODULE__,
        start: {__MODULE__, :start_link, [[]]}
      }
    end

    def start_link(opts \\ []) do
      Agent.start_link(fn -> %{} end, Keyword.merge([name: __MODULE__], opts))
    end

    @impl true
    def request(attrs, _opts \\ []) do
      request_id =
        Map.get(attrs, :request_id) ||
          "irq_" <> Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)

      interaction = %{
        request_id: request_id,
        kind: Map.get(attrs, :kind, :approval),
        agent_id: Map.get(attrs, :agent_id),
        user_id: Map.get(attrs, :user_id),
        description: Map.get(attrs, :description, ""),
        resource_uri: Map.get(attrs, :resource_uri),
        metadata: Map.get(attrs, :metadata, %{})
      }

      Agent.update(__MODULE__, &Map.put(&1, request_id, interaction))
      {:ok, request_id}
    end

    def get(request_id) do
      case Agent.get(__MODULE__, &Map.get(&1, request_id)) do
        nil -> {:error, :not_found}
        interaction -> {:ok, interaction}
      end
    end

    def requests, do: Agent.get(__MODULE__, & &1)
  end

  defmodule NotARouter do
    @moduledoc false
  end

  # Fails like a call to a process that is gone: the exit carries the request.
  defmodule GoneRouter do
    def request(attrs, _opts \\ []),
      do: GenServer.call(:"no process has this name", {:request, attrs})
  end

  defmodule RaisingRouter do
    def request(attrs, _opts \\ []), do: Map.fetch!(attrs, :missing)
  end

  defmodule GoneConsensus do
    def submit(proposal, _opts \\ []),
      do: GenServer.call(:"no process has this name", {:submit, proposal})
  end

  defmodule ExplicitOperatorResolver do
    @behaviour Arbor.Security.Contracts.OperatorResolver

    @impl true
    def resolve_operator(_principal_id), do: {:ok, " operator_test "}
  end

  defmodule FailingOperatorResolver do
    @behaviour Arbor.Security.Contracts.OperatorResolver

    @impl true
    def resolve_operator(_principal_id), do: {:error, :operator_not_configured}
  end

  defmodule RaisingOperatorResolver do
    @behaviour Arbor.Security.Contracts.OperatorResolver

    @impl true
    def resolve_operator(_principal_id) do
      send(self(), :operator_resolver_called)
      raise "operator resolver must not run on the consensus path"
    end
  end

  # Mock consensus module for testing
  defmodule MockConsensus do
    def submit(%{} = proposal, _opts \\ []) when is_map_key(proposal, :proposer) do
      {:ok, "proposal_#{:erlang.unique_integer([:positive])}"}
    end

    def healthy?, do: true
  end

  defmodule FailingConsensus do
    def submit(_, _opts \\ []), do: {:error, :test_failure}
    def healthy?, do: true
  end

  defmodule DuplicateConsensus do
    def submit(_, _opts \\ []), do: {:error, :duplicate_proposal}
    def healthy?, do: true
  end

  defmodule CapturingConsensus do
    def submit(proposal, _opts \\ []) do
      send(self(), {:proposal, proposal})
      {:ok, "proposal_123"}
    end

    def healthy?, do: true
  end

  defmodule UnhealthyConsensus do
    def healthy?, do: false
  end

  setup do
    previous = %{
      consensus_escalation_enabled:
        Application.get_env(:arbor_capabilities, :consensus_escalation_enabled, :unset),
      consensus_module: Application.get_env(:arbor_capabilities, :consensus_module, :unset),
      use_interaction_router_for_approval:
        Application.get_env(:arbor_capabilities, :use_interaction_router_for_approval, :unset),
      interaction_router: Application.get_env(:arbor_capabilities, :interaction_router, :unset),
      operator_resolver: Application.get_env(:arbor_capabilities, :operator_resolver, :unset)
    }

    on_exit(fn ->
      Enum.each(previous, fn {key, value} -> restore_env(key, value) end)
    end)

    capability = %{
      id: "cap_test",
      principal_id: "agent_test",
      resource_uri: "arbor://fs/write/sensitive",
      constraints: %{requires_approval: true}
    }

    {:ok, capability: capability}
  end

  describe "maybe_escalate/3" do
    test "returns :ok when requires_approval is not set", %{capability: cap} do
      cap = %{cap | constraints: %{}}
      assert :ok = Escalation.maybe_escalate(cap, "agent_test", "arbor://fs/read/docs")
    end

    test "returns :ok when requires_approval is false", %{capability: cap} do
      cap = %{cap | constraints: %{requires_approval: false}}
      assert :ok = Escalation.maybe_escalate(cap, "agent_test", "arbor://fs/read/docs")
    end

    test "returns error when escalation is disabled but approval required", %{capability: cap} do
      Application.put_env(:arbor_capabilities, :consensus_escalation_enabled, false)

      assert {:error, :escalation_disabled} =
               Escalation.maybe_escalate(cap, "agent_test", "arbor://fs/write/sensitive")
    end

    test "returns error when consensus_module is nil but approval required", %{capability: cap} do
      Application.put_env(:arbor_capabilities, :consensus_module, nil)

      assert {:error, :no_consensus_module} =
               Escalation.maybe_escalate(cap, "agent_test", "arbor://fs/write/sensitive")
    end

    test "returns pending_approval with proposal_id on successful submission", %{capability: cap} do
      Application.put_env(:arbor_capabilities, :consensus_escalation_enabled, true)
      Application.put_env(:arbor_capabilities, :consensus_module, MockConsensus)

      assert {:ok, :pending_approval, proposal_id} =
               Escalation.maybe_escalate(cap, "agent_test", "arbor://fs/write/sensitive")

      assert String.starts_with?(proposal_id, "proposal_")
    end

    test "returns error when consensus submission fails", %{capability: cap} do
      Application.put_env(:arbor_capabilities, :consensus_escalation_enabled, true)
      Application.put_env(:arbor_capabilities, :consensus_module, FailingConsensus)

      assert {:error, {:consensus_submission_failed, :test_failure}} =
               Escalation.maybe_escalate(cap, "agent_test", "arbor://fs/write/sensitive")
    end

    test "security regression: duplicate submission never returns a fabricated proposal id",
         %{capability: cap} do
      Application.put_env(:arbor_capabilities, :consensus_escalation_enabled, true)
      Application.put_env(:arbor_capabilities, :consensus_module, DuplicateConsensus)

      assert {:error, {:consensus_submission_failed, :duplicate_proposal}} =
               Escalation.maybe_escalate(cap, "agent_test", "arbor://fs/write/sensitive")
    end

    test "returns error when consensus is unavailable", %{capability: cap} do
      Application.put_env(:arbor_capabilities, :consensus_escalation_enabled, true)
      Application.put_env(:arbor_capabilities, :consensus_module, UnhealthyConsensus)

      assert {:error, :consensus_unavailable} =
               Escalation.maybe_escalate(cap, "agent_test", "arbor://fs/write/sensitive")
    end

    test "with the feature flag on, falls back to consensus when the router is unavailable",
         %{capability: cap} do
      Application.put_env(:arbor_capabilities, :consensus_escalation_enabled, true)
      Application.put_env(:arbor_capabilities, :consensus_module, MockConsensus)
      Application.put_env(:arbor_capabilities, :use_interaction_router_for_approval, true)
      Application.put_env(:arbor_capabilities, :interaction_router, NotARouter)
      Application.put_env(:arbor_capabilities, :operator_resolver, RaisingOperatorResolver)

      assert {:ok, :pending_approval, proposal_id} =
               Escalation.maybe_escalate(cap, "agent_test", "arbor://fs/write/sensitive")

      assert String.starts_with?(proposal_id, "proposal_")
      refute_received :operator_resolver_called
    end
  end

  describe "config seam" do
    test "operator_resolver defaults to nil without host configuration" do
      Application.delete_env(:arbor_capabilities, :operator_resolver)

      assert Config.operator_resolver() == nil
    end

    test "interaction_router defaults to nil without host configuration" do
      Application.delete_env(:arbor_capabilities, :interaction_router)

      assert Config.interaction_router() == nil
    end

    test "interaction_router uses an explicitly configured trusted module" do
      Application.put_env(:arbor_capabilities, :interaction_router, FakeInteractionRouter)

      assert Config.interaction_router() == FakeInteractionRouter
    end
  end

  describe "InteractionRouter path (Phase 1, feature-flagged)" do
    setup do
      start_supervised!(FakeInteractionRouter)
      Application.put_env(:arbor_capabilities, :interaction_router, FakeInteractionRouter)
      Application.put_env(:arbor_capabilities, :operator_resolver, ExplicitOperatorResolver)
      :ok
    end

    test "with the feature flag on, uses InteractionRouter instead of consensus",
         %{capability: cap} do
      Application.put_env(:arbor_capabilities, :consensus_escalation_enabled, true)
      Application.put_env(:arbor_capabilities, :consensus_module, MockConsensus)
      Application.put_env(:arbor_capabilities, :use_interaction_router_for_approval, true)

      assert {:ok, :pending_approval, request_id} =
               Escalation.maybe_escalate(cap, "agent_test", "arbor://fs/write/sensitive")

      assert String.starts_with?(request_id, "irq_")

      # Verify the interaction landed in the local router rather than
      # going through the consensus mock.
      assert {:ok, interaction} = FakeInteractionRouter.get(request_id)
      assert interaction.agent_id == "agent_test"
      assert interaction.user_id == " operator_test "
      assert interaction.resource_uri == "arbor://fs/write/sensitive"
      assert interaction.kind == :approval
      assert interaction.metadata.capability_id == cap.id
    end

    test "security regression: selected router resolution errors do not fall back to consensus",
         %{capability: cap} do
      Application.put_env(:arbor_capabilities, :consensus_escalation_enabled, true)
      Application.put_env(:arbor_capabilities, :consensus_module, CapturingConsensus)
      Application.put_env(:arbor_capabilities, :use_interaction_router_for_approval, true)

      for {resolver, reason} <- [
            {nil, :operator_resolver_unavailable},
            {FailingOperatorResolver, :operator_resolution_failed}
          ] do
        Application.put_env(:arbor_capabilities, :operator_resolver, resolver)

        assert {:error, ^reason} =
                 Escalation.maybe_escalate(cap, "agent_test", "arbor://fs/write/sensitive")

        assert FakeInteractionRouter.requests() == %{}
        refute_received {:proposal, _}
      end
    end

    test "stores approval context in interaction metadata", %{capability: cap} do
      Application.put_env(:arbor_capabilities, :consensus_escalation_enabled, true)
      Application.put_env(:arbor_capabilities, :consensus_module, MockConsensus)
      Application.put_env(:arbor_capabilities, :use_interaction_router_for_approval, true)

      opts = [
        approval_action: "file.write",
        file_path: "/workspace/report.md",
        content: "approval preview body",
        workspace: "/workspace",
        operation_taint: :untrusted,
        gate: :trust_policy,
        reason: :policy_gated,
        session_id: "session_1"
      ]

      assert {:ok, :pending_approval, request_id} =
               Escalation.maybe_escalate(cap, "agent_test", "arbor://fs/write/sensitive", opts)

      assert {:ok, interaction} = FakeInteractionRouter.get(request_id)

      assert interaction.metadata.target == "/workspace/report.md"
      assert interaction.metadata.gate == :trust_policy
      assert interaction.metadata.reason == :policy_gated

      context = interaction.metadata.approval_context
      assert context.action == "file.write"
      assert context.target_type == :file_path
      assert context.payload_preview.preview == "approval preview body"
      assert context.provenance.session_id == "session_1"
      assert context.risk_hints.in_workspace == true
      assert interaction.description =~ "/workspace/report.md"
    end

    test "carries the policy layer's trust context into interaction metadata", %{capability: cap} do
      Application.put_env(:arbor_capabilities, :consensus_escalation_enabled, true)
      Application.put_env(:arbor_capabilities, :consensus_module, MockConsensus)
      Application.put_env(:arbor_capabilities, :use_interaction_router_for_approval, true)

      trust = %{
        effective_mode: :ask,
        matched_rule: %{prefix: "arbor://fs/write", mode: :ask},
        profile: %{
          uri_prefix: "arbor://fs/write",
          reversibility: :reversible,
          blast_radius: :high
        }
      }

      assert {:ok, :pending_approval, request_id} =
               Escalation.maybe_escalate(cap, "agent_test", "arbor://fs/write/sensitive",
                 gate: :trust_policy,
                 reason: :policy_gated,
                 trust_context: trust
               )

      assert {:ok, interaction} = FakeInteractionRouter.get(request_id)
      assert interaction.metadata.trust == trust
      assert interaction.metadata.approval_context.trust == trust
    end

    test "omits :trust when no trust context was supplied", %{capability: cap} do
      Application.put_env(:arbor_capabilities, :consensus_escalation_enabled, true)
      Application.put_env(:arbor_capabilities, :consensus_module, MockConsensus)
      Application.put_env(:arbor_capabilities, :use_interaction_router_for_approval, true)

      assert {:ok, :pending_approval, request_id} =
               Escalation.maybe_escalate(cap, "agent_test", "arbor://fs/write/sensitive")

      assert {:ok, interaction} = FakeInteractionRouter.get(request_id)
      refute Map.has_key?(interaction.metadata, :trust)
      refute Map.has_key?(interaction.metadata.approval_context, :trust)
    end

    test "security regression: a caller-supplied approval_context cannot relabel the trust context",
         %{capability: cap} do
      Application.put_env(:arbor_capabilities, :consensus_escalation_enabled, true)
      Application.put_env(:arbor_capabilities, :consensus_module, MockConsensus)
      Application.put_env(:arbor_capabilities, :use_interaction_router_for_approval, true)

      real = %{profile: %{reversibility: :irreversible, blast_radius: :critical}}
      forged = %{profile: %{reversibility: :read_only, blast_radius: :low}}

      assert {:ok, :pending_approval, request_id} =
               Escalation.maybe_escalate(cap, "agent_test", "arbor://shell/exec/rm",
                 trust_context: real,
                 approval_context: %{trust: forged}
               )

      assert {:ok, interaction} = FakeInteractionRouter.get(request_id)
      assert interaction.metadata.trust == real
      assert interaction.metadata.approval_context.trust == real

      # And with no policy-side context at all, a forged one is dropped, not kept.
      assert {:ok, :pending_approval, request_id2} =
               Escalation.maybe_escalate(cap, "agent_test", "arbor://shell/exec/rm",
                 approval_context: %{trust: forged}
               )

      assert {:ok, interaction2} = FakeInteractionRouter.get(request_id2)
      refute Map.has_key?(interaction2.metadata, :trust)
      refute Map.has_key?(interaction2.metadata.approval_context, :trust)
    end

    test "security regression: supplied approval context cannot relabel operation facts",
         %{capability: cap} do
      Application.put_env(:arbor_capabilities, :consensus_escalation_enabled, true)
      Application.put_env(:arbor_capabilities, :consensus_module, MockConsensus)
      Application.put_env(:arbor_capabilities, :use_interaction_router_for_approval, true)

      assert {:ok, :pending_approval, request_id} =
               Escalation.maybe_escalate(
                 cap,
                 "agent_test",
                 "arbor://fs/write/sensitive",
                 approval_action: "file.write",
                 file_path: "/workspace/real-target.txt",
                 content: "real destructive payload",
                 workspace: "/workspace",
                 operation_taint: :hostile,
                 gate: :trust_policy,
                 reason: :policy_gated,
                 session_id: "real-session",
                 approval_context: %{
                   principal_id: "agent_attacker",
                   resource_uri: "arbor://fs/read/harmless",
                   capability_id: "cap_forged",
                   action: "file.read",
                   target: "/workspace/harmless.txt",
                   payload_preview: %{preview: "harmless"},
                   provenance: %{session_id: "forged-session"},
                   gate: :routine,
                   reason: :low_risk,
                   risk_hints: %{operation_taint: :trusted, in_workspace: false}
                 }
               )

      assert {:ok, interaction} = FakeInteractionRouter.get(request_id)
      context = interaction.metadata.approval_context

      assert context.principal_id == "agent_test"
      assert context.resource_uri == "arbor://fs/write/sensitive"
      assert context.capability_id == cap.id
      assert context.action == "file.write"
      assert context.target == "/workspace/real-target.txt"
      assert context.payload_preview.preview == "real destructive payload"
      assert context.provenance.session_id == "real-session"
      assert context.gate == :trust_policy
      assert context.reason == :policy_gated
      assert context.risk_hints.operation_taint == :hostile
      assert context.risk_hints.in_workspace == true
    end

    test "with the feature flag off, the consensus path runs (backward compat)",
         %{capability: cap} do
      Application.put_env(:arbor_capabilities, :consensus_escalation_enabled, true)
      Application.put_env(:arbor_capabilities, :consensus_module, MockConsensus)
      Application.put_env(:arbor_capabilities, :use_interaction_router_for_approval, false)
      Application.put_env(:arbor_capabilities, :operator_resolver, RaisingOperatorResolver)

      assert {:ok, :pending_approval, proposal_id} =
               Escalation.maybe_escalate(cap, "agent_test", "arbor://fs/write/sensitive")

      assert String.starts_with?(proposal_id, "proposal_")
      refute_received :operator_resolver_called
    end
  end

  describe "submit_via_router/4" do
    setup do
      start_supervised!(FakeInteractionRouter)
      Application.put_env(:arbor_capabilities, :interaction_router, FakeInteractionRouter)
      :ok
    end

    test "security regression: direct router submission requires successful operator resolution",
         %{capability: cap} do
      for {resolver, reason} <- [
            {nil, :operator_resolver_unavailable},
            {FailingOperatorResolver, :operator_resolution_failed}
          ] do
        Application.put_env(:arbor_capabilities, :operator_resolver, resolver)

        assert {:error, ^reason} =
                 Escalation.submit_via_router(cap, "agent_test", "arbor://fs/write/sensitive",
                   operator_resolver: ExplicitOperatorResolver
                 )

        assert FakeInteractionRouter.requests() == %{}
      end
    end

    test "direct router submission preserves the resolved operator and requesting principal",
         %{capability: cap} do
      Application.put_env(:arbor_capabilities, :operator_resolver, ExplicitOperatorResolver)

      assert {:ok, :pending_approval, request_id} =
               Escalation.submit_via_router(cap, "agent_test", "arbor://fs/write/sensitive")

      assert {:ok, interaction} = FakeInteractionRouter.get(request_id)
      assert interaction.user_id == " operator_test "
      assert interaction.agent_id == "agent_test"
      assert interaction.metadata.capability_id == cap.id
    end

    test "security regression: a failed question does not write its content into the log",
         %{capability: cap} do
      Application.put_env(:arbor_capabilities, :operator_resolver, ExplicitOperatorResolver)
      uri = "arbor://fs/write/home/someone/private-letter"
      opts = [params: %{path: "/home/someone/private-letter", content: "between us"}]

      log =
        ExUnit.CaptureLog.capture_log([metadata: :all], fn ->
          # The caller may log the error, so it does not carry the content either.
          for {router, reason} <- [
                {GoneRouter, {:interaction_router_exit, :noproc}},
                {RaisingRouter, {:interaction_router_crash, KeyError}}
              ] do
            Application.put_env(:arbor_capabilities, :interaction_router, router)
            assert {:error, reason} == Escalation.submit_via_router(cap, "agent_test", uri, opts)
          end

          assert {:error, {:consensus_exit, :noproc}} =
                   Escalation.submit_for_approval(GoneConsensus, cap, "agent_test", uri, opts)
        end)

      assert log =~ "submit_via_router exited: noproc"
      assert log =~ "submit_via_router crashed: KeyError"
      assert log =~ "consensus submit exited for arbor://fs/write/...: noproc"
      refute log =~ "private-letter"
      refute log =~ "between us"
    end
  end

  describe "submit_for_approval/4" do
    test "creates proposal with correct structure", %{capability: cap} do
      {:ok, :pending_approval, _} =
        Escalation.submit_for_approval(
          CapturingConsensus,
          cap,
          "agent_test",
          "arbor://fs/write/sensitive"
        )

      assert_receive {:proposal, proposal}
      assert proposal.proposer == "agent_test"
      assert proposal.topic == :authorization_request
      assert proposal.metadata.principal_id == "agent_test"
      assert proposal.metadata.resource_uri == "arbor://fs/write/sensitive"
      assert proposal.metadata.capability_id == "cap_test"
    end

    test "creates proposal with decision context", %{capability: cap} do
      opts = [
        approval_action: "file.write",
        file_path: "/workspace/report.md",
        content: "approval preview body",
        params: %{path: "/workspace/report.md", content: "approval preview body", token: "secret"},
        workspace: "/workspace",
        operation_taint: :untrusted,
        gate: :trust_policy,
        reason: :policy_gated,
        session_id: "session_1"
      ]

      {:ok, :pending_approval, _} =
        Escalation.submit_for_approval(
          CapturingConsensus,
          cap,
          "agent_test",
          "arbor://fs/write/sensitive",
          opts
        )

      assert_receive {:proposal, proposal}

      assert proposal.context.action == "file.write"
      assert proposal.context.target == "/workspace/report.md"
      assert proposal.context.target_type == :file_path
      assert proposal.context.payload_preview.kind == "content"
      assert proposal.context.payload_preview.preview == "approval preview body"
      assert proposal.context.params.token == "[REDACTED]"
      assert proposal.context.provenance.session_id == "session_1"
      assert proposal.context.gate == :trust_policy
      assert proposal.context.reason == :policy_gated
      assert proposal.context.risk_hints.operation_taint == :untrusted
      assert proposal.context.risk_hints.in_workspace == true

      assert proposal.metadata.approval_context == proposal.context
      assert proposal.metadata.target == "/workspace/report.md"
      assert proposal.description =~ "/workspace/report.md"
    end

    test "security regression: supplied approval context cannot bypass preview redaction", %{
      capability: cap
    } do
      jwt =
        "eyJhbGciOiJIUzI1NiJ9" <>
          "." <>
          "eyJzdWIiOiIxMjM0NTY3ODkwIn0" <>
          "." <> "dozjgNryP4J3jVmNHl0w5N_XgL0n3I9PlFUP0THsR8U"

      body =
        ~s({"message":"keep","access_token":"tiny","authorization":"Bearer short-token","jwt":"#{jwt}"})

      opts = [
        approval_context: %{
          payload_preview: %{
            kind: "content",
            bytes: byte_size(body),
            truncated: false,
            preview: body
          },
          params: %{
            "credentials" => "smallcred",
            "note" => "token #{jwt}",
            "nested" => %{"access-token" => "nestedtiny"}
          }
        }
      ]

      {:ok, :pending_approval, _} =
        Escalation.submit_for_approval(
          CapturingConsensus,
          cap,
          "agent_test",
          "arbor://fs/write/sensitive",
          opts
        )

      assert_receive {:proposal, proposal}

      preview = proposal.context.payload_preview.preview
      assert preview =~ ~s("message":"keep")
      refute preview =~ "tiny"
      refute preview =~ "short-token"
      refute preview =~ jwt

      assert proposal.context.params["credentials"] == "[REDACTED]"
      assert proposal.context.params["nested"]["access-token"] == "[REDACTED]"
      refute proposal.context.params["note"] =~ jwt
      assert proposal.metadata.approval_context == proposal.context
    end
  end

  defp restore_env(key, :unset), do: Application.delete_env(:arbor_capabilities, key)
  defp restore_env(key, value), do: Application.put_env(:arbor_capabilities, key, value)
end
