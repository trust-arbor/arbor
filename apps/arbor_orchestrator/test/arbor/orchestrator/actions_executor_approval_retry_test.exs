defmodule Arbor.Orchestrator.ActionsExecutorApprovalRetryTest do
  use ExUnit.Case, async: false

  @moduletag :integration

  alias Arbor.Orchestrator.ActionsExecutor
  alias Arbor.Actions.TestFixtures.SessionClassifyReplacementAction
  alias Arbor.Comms.InteractionRouter
  alias Arbor.Common.ActionRegistry
  alias Arbor.Contracts.Comms.ApprovalAnswer
  alias Arbor.Contracts.Security.{Identity, SignedRequest}
  alias Arbor.Security

  defmodule GatedPolicy do
    @moduledoc false
    def confirmation_mode(_principal_id, _resource_uri, _opts), do: :gated
  end

  defmodule ExplicitOperatorResolver do
    @moduledoc false
    @behaviour Arbor.Security.Contracts.OperatorResolver

    @impl true
    def resolve_operator(_principal_id), do: {:ok, "operator_approval_retry"}
  end

  defmodule ConsensusStub do
    @moduledoc false
  end

  defmodule ApprovalSource do
    @behaviour Arbor.Trust.Contracts.ApprovalEvidenceProvider

    def answered_approval(:interaction, id) do
      case Arbor.Comms.get_answered_approval(id) do
        {:ok, record} -> {:ok, record}
        _ -> {:error, :approval_evidence_unavailable}
      end
    end
  end

  defmodule FailingSink do
    @behaviour Arbor.Signals.Contracts.RestrictedSink

    def persist_restricted_event(_category, _type, _data, _opts), do: {:error, :persist_failed}
  end

  setup_all do
    {:ok, _} = Application.ensure_all_started(:arbor_comms)
    ensure_action_registry_started!()
    ensure_session_classify_registered!()

    :ok = Arbor.Security.TestBootstrap.start!()

    :ok
  end

  setup do
    previous = %{
      approval_evidence_provider: Application.get_env(:arbor_trust, :approval_evidence_provider),
      graduation_thresholds: Application.get_env(:arbor_trust, :graduation_thresholds),
      approval_guard_enabled: Application.get_env(:arbor_trust, :approval_guard_enabled),
      policy_module: Application.get_env(:arbor_trust, :policy_module),
      consensus_module: Application.get_env(:arbor_capabilities, :consensus_module),
      operator_resolver: Application.fetch_env(:arbor_capabilities, :operator_resolver),
      escalation_enabled: Application.get_env(:arbor_capabilities, :consensus_escalation_enabled),
      interaction_router:
        Application.get_env(:arbor_capabilities, :use_interaction_router_for_approval),
      signing_required: Application.get_env(:arbor_capabilities, :capability_signing_required),
      strict_identity: Application.get_env(:arbor_capabilities, :strict_identity_mode),
      identity_verification: Application.get_env(:arbor_capabilities, :identity_verification),
      approval_timeout: Application.get_env(:arbor_orchestrator, :approval_timeout_ms)
    }

    Application.put_env(:arbor_trust, :approval_guard_enabled, true)
    Application.put_env(:arbor_trust, :approval_evidence_provider, ApprovalSource)

    Application.put_env(:arbor_trust, :graduation_thresholds, %{
      Arbor.Actions.canonical_uri_for(Arbor.Actions.Session.Classify, %{}) => 3
    })

    Application.put_env(:arbor_trust, :policy_module, GatedPolicy)
    Application.put_env(:arbor_capabilities, :consensus_module, ConsensusStub)
    Application.put_env(:arbor_capabilities, :operator_resolver, ExplicitOperatorResolver)
    Application.put_env(:arbor_capabilities, :consensus_escalation_enabled, true)
    Application.put_env(:arbor_capabilities, :use_interaction_router_for_approval, true)
    Application.put_env(:arbor_capabilities, :capability_signing_required, false)
    Application.put_env(:arbor_capabilities, :strict_identity_mode, false)
    Application.put_env(:arbor_capabilities, :identity_verification, false)
    Application.put_env(:arbor_orchestrator, :approval_timeout_ms, 2_000)

    on_exit(fn ->
      case previous.operator_resolver do
        {:ok, value} -> Application.put_env(:arbor_capabilities, :operator_resolver, value)
        :error -> Application.delete_env(:arbor_capabilities, :operator_resolver)
      end

      restore_env(:arbor_trust, :approval_evidence_provider, previous.approval_evidence_provider)
      restore_env(:arbor_trust, :graduation_thresholds, previous.graduation_thresholds)
      restore_env(:arbor_trust, :approval_guard_enabled, previous.approval_guard_enabled)
      restore_env(:arbor_trust, :policy_module, previous.policy_module)
      restore_env(:arbor_capabilities, :consensus_module, previous.consensus_module)

      restore_env(
        :arbor_capabilities,
        :consensus_escalation_enabled,
        previous.escalation_enabled
      )

      restore_env(
        :arbor_capabilities,
        :use_interaction_router_for_approval,
        previous.interaction_router
      )

      restore_env(
        :arbor_capabilities,
        :capability_signing_required,
        previous.signing_required
      )

      restore_env(:arbor_capabilities, :strict_identity_mode, previous.strict_identity)

      restore_env(
        :arbor_capabilities,
        :identity_verification,
        previous.identity_verification
      )

      restore_env(:arbor_orchestrator, :approval_timeout_ms, previous.approval_timeout)
    end)

    :ok
  end

  test "security regression: approval retries only the exact invocation without durable authority" do
    agent_id = "agent_approval_retry_#{System.unique_integer([:positive])}"
    action_module = Arbor.Actions.Session.Classify
    resource_uri = Arbor.Actions.canonical_uri_for(action_module, %{})

    assert {:ok, gated_capability} =
             Arbor.Security.grant_fixture(
               principal: agent_id,
               resource: resource_uri,
               constraints: %{}
             )

    on_exit(fn -> Arbor.Security.revoke_fixture(gated_capability.id) end)

    first =
      Task.async(fn ->
        ActionsExecutor.execute(
          "session_classify",
          %{"input" => "hello"},
          File.cwd!(),
          agent_id: agent_id
        )
      end)

    first_request = await_pending_request(agent_id)
    assert :ok = Arbor.Comms.InteractionRouter.respond(first_request.request_id, :approved)

    assert {:ok, result} = Task.await(first, 3_000)
    assert Jason.decode!(result)["input_type"] == "query"

    first_evidence = Arbor.Trust.confirmation_status(agent_id, resource_uri)
    assert first_evidence.approvals == 1
    assert first_evidence.unknown_approvals == 1
    assert first_evidence.human_streak == 0

    assert {:ok, :duplicate} =
             Arbor.Trust.record_approval_answer(:interaction, first_request.request_id, %{
               agent_id: agent_id,
               principal_id: agent_id,
               resource_uri: resource_uri,
               decision: :approve
             })

    assert Arbor.Trust.confirmation_status(agent_id, resource_uri) == first_evidence

    assert {:ok, capabilities} = Arbor.Security.list_capabilities(agent_id)

    exact_caps = Enum.filter(capabilities, &(&1.resource_uri == resource_uri))
    assert Enum.map(exact_caps, & &1.id) == [gated_capability.id]

    second =
      Task.async(fn ->
        ActionsExecutor.execute(
          "session_classify",
          %{"input" => "hello again"},
          File.cwd!(),
          agent_id: agent_id
        )
      end)

    second_request = await_pending_request(agent_id)
    refute second_request.request_id == first_request.request_id
    assert :ok = Arbor.Comms.InteractionRouter.respond(second_request.request_id, :rejected)

    assert {:error, message} = Task.await(second, 3_000)
    assert message =~ "denied by the operator"
    assert message =~ second_request.request_id
    final_evidence = Arbor.Trust.confirmation_status(agent_id, resource_uri)
    assert final_evidence.approvals == 1
    assert final_evidence.rejections == 1
    assert final_evidence.unknown_rejections == 1
    assert final_evidence.streak == 0
  end

  test "security regression: three unverified legacy answers cannot satisfy human graduation" do
    agent_id = "agent_unknown_streak_#{System.unique_integer([:positive])}"
    resource_uri = Arbor.Actions.canonical_uri_for(Arbor.Actions.Session.Classify, %{})
    assert {:ok, cap} = Arbor.Security.grant_fixture(principal: agent_id, resource: resource_uri)
    on_exit(fn -> Arbor.Security.revoke_fixture(cap.id) end)

    for _ <- 1..3 do
      execution =
        Task.async(fn ->
          ActionsExecutor.execute("session_classify", %{"input" => "hello"}, File.cwd!(),
            agent_id: agent_id
          )
        end)

      request = await_pending_request(agent_id)

      assert :ok =
               Arbor.Comms.respond_to_interaction(request.request_id, :approved, %{
                 actor: "human_forged",
                 verified_human: true
               })

      assert {:ok, _result} = Task.await(execution, 3_000)
    end

    # Existing public API, so this exposes the old wake-path graduation even
    # when the new status/evidence API is absent on the parent revision.
    refute Arbor.Trust.graduated?(agent_id, resource_uri)
  end

  test "security regression: immediate answer without sleep is observed (no subscribe race)" do
    agent_id = "agent_approval_race_#{System.unique_integer([:positive])}"
    action_module = Arbor.Actions.Session.Classify
    resource_uri = Arbor.Actions.canonical_uri_for(action_module, %{})

    assert {:ok, gated_capability} =
             Arbor.Security.grant_fixture(
               principal: agent_id,
               resource: resource_uri,
               constraints: %{}
             )

    on_exit(fn -> Arbor.Security.revoke_fixture(gated_capability.id) end)

    execution =
      Task.async(fn ->
        ActionsExecutor.execute(
          "session_classify",
          %{"input" => "race"},
          File.cwd!(),
          agent_id: agent_id
        )
      end)

    request = await_pending_request(agent_id)

    # Answer immediately with no sleep — durable get_response must still win.
    assert :ok =
             Arbor.Comms.InteractionRouter.respond(request.request_id, :approved, %{
               decision: :approve
             })

    assert {:ok, result} = Task.await(execution, 3_000)
    assert Jason.decode!(result)["input_type"] == "query"
  end

  test "security regression: authority approval retry mints a fresh exact-resource proof" do
    Application.put_env(:arbor_capabilities, :identity_verification, true)
    {:ok, identity} = Identity.generate(name: "approval-authority-retry")
    :ok = Security.register_identity_fixture(Identity.public_only(identity))
    :ok = Arbor.Security.TestSigningKeys.store(identity.agent_id, identity.private_key)

    action_module = Arbor.Actions.Session.Classify
    resource_uri = Arbor.Actions.canonical_uri_for(action_module, %{})

    assert {:ok, capability} =
             Security.grant_fixture(principal: identity.agent_id, resource: resource_uri)

    on_exit(fn ->
      _ = Security.revoke_fixture(capability.id)
      _ = Arbor.Security.TestSigningKeys.delete(identity.agent_id)
      _ = Security.deregister_identity_fixture(identity.agent_id)
    end)

    :erlang.trace_pattern({Arbor.Actions, :authorize_and_execute, 4}, true, [])

    on_exit(fn ->
      :erlang.trace_pattern({Arbor.Actions, :authorize_and_execute, 4}, false, [])
    end)

    tracer = self()

    execution =
      Task.async(fn ->
        :erlang.trace(self(), true, [:call, {:tracer, tracer}])

        {:ok, proof} =
          Security.build_signing_authority_acquisition_proof(
            identity.agent_id,
            identity.private_key,
            purpose: :approval_retry_test,
            owner: self()
          )

        {:ok, authority} = Security.open_signing_authority(proof)

        try do
          ActionsExecutor.execute(
            "session_classify",
            %{"input" => "fresh proof after approval"},
            File.cwd!(),
            agent_id: identity.agent_id,
            signing_authority: authority
          )
        after
          _ = Security.close_signing_authority(authority)
        end
      end)

    assert_receive {:trace, _pid, :call,
                    {Arbor.Actions, :authorize_and_execute,
                     [_agent_id, ^action_module, _params, first_context]}}

    request = await_pending_request(identity.agent_id)
    assert :ok = Arbor.Comms.InteractionRouter.respond(request.request_id, :approved)
    assert {:ok, result} = Task.await(execution, 3_000)
    assert Jason.decode!(result)["input_type"] == "query"

    assert_receive {:trace, _pid, :call,
                    {Arbor.Actions, :authorize_and_execute,
                     [_agent_id, ^action_module, _params, retry_context]}}

    assert %SignedRequest{payload: ^resource_uri} = first_context.signed_request
    assert %SignedRequest{payload: ^resource_uri} = retry_context.signed_request
    refute first_context.signed_request.nonce == retry_context.signed_request.nonce
  end

  test "approved interaction retries once with the exact approval marker" do
    agent_id = "agent_approval_once_#{System.unique_integer([:positive])}"
    action_module = Arbor.Actions.Session.Classify
    resource_uri = Arbor.Actions.canonical_uri_for(action_module, %{})

    assert {:ok, gated_capability} =
             Arbor.Security.grant_fixture(
               principal: agent_id,
               resource: resource_uri,
               constraints: %{}
             )

    on_exit(fn -> Arbor.Security.revoke_fixture(gated_capability.id) end)

    execution =
      Task.async(fn ->
        ActionsExecutor.execute(
          "session_classify",
          %{"input" => "hello"},
          File.cwd!(),
          agent_id: agent_id
        )
      end)

    request = await_pending_request(agent_id)

    assert :ok =
             Arbor.Comms.InteractionRouter.respond(request.request_id, :approved, %{
               decision: :approve
             })

    assert {:ok, result} = Task.await(execution, 3_000)
    assert Jason.decode!(result)["input_type"] == "query"
  end

  test "security regression: an approval without a stored record is not used" do
    previous = Application.get_env(:arbor_signals, :restricted_sink_module)
    Application.put_env(:arbor_signals, :restricted_sink_module, FailingSink)
    on_exit(fn -> restore_env(:arbor_signals, :restricted_sink_module, previous) end)

    agent_id = "agent_approval_unrecorded_#{System.unique_integer([:positive])}"
    resource_uri = Arbor.Actions.canonical_uri_for(Arbor.Actions.Session.Classify, %{})

    assert {:ok, gated_capability} =
             Arbor.Security.grant_fixture(
               principal: agent_id,
               resource: resource_uri,
               constraints: %{}
             )

    on_exit(fn -> Arbor.Security.revoke_fixture(gated_capability.id) end)

    execution =
      Task.async(fn ->
        ActionsExecutor.execute(
          "session_classify",
          %{"input" => "hello"},
          File.cwd!(),
          agent_id: agent_id
        )
      end)

    request = await_pending_request(agent_id)
    answer = %{decision: :approve}
    assert :ok = InteractionRouter.respond(request.request_id, :approved, answer)

    assert {:error, message} = Task.await(execution, 3_000)
    assert message =~ "was approved but not run"
    assert message =~ "could not be stored in the security log"
  end

  test "rework does not execute and preserves request id and bounded note" do
    agent_id = "agent_approval_rework_#{System.unique_integer([:positive])}"
    action_module = Arbor.Actions.Session.Classify
    resource_uri = Arbor.Actions.canonical_uri_for(action_module, %{})

    assert {:ok, gated_capability} =
             Arbor.Security.grant_fixture(
               principal: agent_id,
               resource: resource_uri,
               constraints: %{}
             )

    on_exit(fn -> Arbor.Security.revoke_fixture(gated_capability.id) end)

    execution =
      Task.async(fn ->
        ActionsExecutor.execute(
          "session_classify",
          %{"input" => "must not execute on rework"},
          File.cwd!(),
          agent_id: agent_id
        )
      end)

    request = await_pending_request(agent_id)
    long_note = String.duplicate("fix-the-api-surface ", 200)

    assert :ok =
             Arbor.Comms.InteractionRouter.respond(request.request_id, :rejected, %{
               decision: :rework,
               rework: true,
               note: long_note
             })

    assert {:error, message} = Task.await(execution, 3_000)
    assert message =~ "sent for rework"
    assert message =~ request.request_id
    assert message =~ "fix-the-api-surface"
    assert byte_size(message) < 10_000
  end

  test "deny does not execute and normalizes note" do
    agent_id = "agent_approval_deny_#{System.unique_integer([:positive])}"
    action_module = Arbor.Actions.Session.Classify
    resource_uri = Arbor.Actions.canonical_uri_for(action_module, %{})

    assert {:ok, gated_capability} =
             Arbor.Security.grant_fixture(
               principal: agent_id,
               resource: resource_uri,
               constraints: %{}
             )

    on_exit(fn -> Arbor.Security.revoke_fixture(gated_capability.id) end)

    execution =
      Task.async(fn ->
        ActionsExecutor.execute(
          "session_classify",
          %{"input" => "must not execute on deny"},
          File.cwd!(),
          agent_id: agent_id
        )
      end)

    request = await_pending_request(agent_id)

    assert :ok =
             Arbor.Comms.InteractionRouter.respond(request.request_id, :rejected, %{
               decision: :deny,
               note: "nope"
             })

    assert {:error, message} = Task.await(execution, 3_000)
    assert message =~ "denied by the operator"
    assert message =~ request.request_id
    assert message =~ "nope"
  end

  test "inconsistent response/decision metadata fails closed without retry" do
    agent_id = "agent_approval_inconsistent_#{System.unique_integer([:positive])}"
    action_module = Arbor.Actions.Session.Classify
    resource_uri = Arbor.Actions.canonical_uri_for(action_module, %{})

    assert {:ok, gated_capability} =
             Arbor.Security.grant_fixture(
               principal: agent_id,
               resource: resource_uri,
               constraints: %{}
             )

    on_exit(fn -> Arbor.Security.revoke_fixture(gated_capability.id) end)

    execution =
      Task.async(fn ->
        ActionsExecutor.execute(
          "session_classify",
          %{"input" => "must not execute on inconsistent metadata"},
          File.cwd!(),
          agent_id: agent_id
        )
      end)

    request = await_pending_request(agent_id)

    # approved response with deny decision must never retry as approved
    assert :ok =
             Arbor.Comms.InteractionRouter.respond(request.request_id, :approved, %{
               decision: :deny
             })

    assert {:error, message} = Task.await(execution, 3_000)
    assert message =~ "approval response rejected"
    assert message =~ request.request_id
  end

  test "invalid note bytes are dropped while request id is preserved on rework error" do
    agent_id = "agent_approval_bad_note_#{System.unique_integer([:positive])}"
    action_module = Arbor.Actions.Session.Classify
    resource_uri = Arbor.Actions.canonical_uri_for(action_module, %{})

    assert {:ok, gated_capability} =
             Arbor.Security.grant_fixture(
               principal: agent_id,
               resource: resource_uri,
               constraints: %{}
             )

    on_exit(fn -> Arbor.Security.revoke_fixture(gated_capability.id) end)

    execution =
      Task.async(fn ->
        ActionsExecutor.execute(
          "session_classify",
          %{"input" => "invalid note path"},
          File.cwd!(),
          agent_id: agent_id
        )
      end)

    request = await_pending_request(agent_id)

    assert :ok =
             Arbor.Comms.InteractionRouter.respond(request.request_id, :rejected, %{
               decision: :rework,
               rework: true,
               note: <<0xFF, 0xFE, "not-utf8">>
             })

    assert {:error, message} = Task.await(execution, 3_000)
    assert message =~ "sent for rework"
    assert message =~ request.request_id
  end

  test "security regression: caller task/session capability revocation denies an approved retry" do
    {:ok, identity} = Identity.generate(name: "approval-caller-revocation")
    :ok = Security.register_identity_fixture(Identity.public_only(identity))
    agent_id = identity.agent_id
    caller_id = "agent_caller_approval_revocation_#{System.unique_integer([:positive])}"
    task_id = "task_approval_revocation"
    session_id = "session_approval_revocation"
    action_module = Arbor.Actions.Session.Classify
    resource_uri = Arbor.Actions.canonical_uri_for(action_module, %{})
    {:ok, binding} = Arbor.Actions.runtime_descriptor(action_module)

    assert {:ok, agent_capability} =
             Arbor.Security.grant_fixture(principal: agent_id, resource: resource_uri)

    assert {:ok, caller_capability} =
             Arbor.Security.grant_fixture(
               principal: caller_id,
               resource: resource_uri,
               task_id: task_id,
               session_id: session_id
             )

    on_exit(fn ->
      Arbor.Security.revoke_fixture(agent_capability.id)
      Arbor.Security.revoke_fixture(caller_capability.id)
      :ok = Security.deregister_identity_fixture(agent_id)
    end)

    execution =
      Task.async(fn ->
        ActionsExecutor.execute(
          "session_classify",
          %{"input" => "must not execute after revocation"},
          File.cwd!(),
          [
            agent_id: agent_id,
            caller_id: caller_id,
            task_id: task_id,
            session_id: session_id,
            signer: fn payload -> SignedRequest.sign(payload, agent_id, identity.private_key) end
          ] ++ binding_opts(binding)
        )
      end)

    request = await_pending_request(agent_id)
    assert :ok = Arbor.Security.revoke_fixture(caller_capability.id)
    assert :ok = Arbor.Comms.InteractionRouter.respond(request.request_id, :approved)

    assert {:error, message} = Task.await(execution, 3_000)
    assert message =~ "caller_authority_missing"
    assert message =~ resource_uri
  end

  test "security regression: action registry replacement while awaiting approval is denied on retry" do
    agent_id = "agent_approval_registry_drift_#{System.unique_integer([:positive])}"
    action_module = Arbor.Actions.Session.Classify
    resource_uri = Arbor.Actions.canonical_uri_for(action_module, %{})
    {:ok, binding} = Arbor.Actions.runtime_descriptor(action_module)
    registry_snapshot = ActionRegistry.snapshot()
    previous_pid = Application.get_env(:arbor_orchestrator, :phase5_action_binding_test_pid)
    Application.put_env(:arbor_orchestrator, :phase5_action_binding_test_pid, self())

    assert {:ok, capability} =
             Arbor.Security.grant_fixture(principal: agent_id, resource: resource_uri)

    on_exit(fn ->
      Arbor.Security.revoke_fixture(capability.id)
      :ok = ActionRegistry.restore(registry_snapshot)
      restore_env(:arbor_orchestrator, :phase5_action_binding_test_pid, previous_pid)
    end)

    execution =
      Task.async(fn ->
        ActionsExecutor.execute(
          "session_classify",
          %{"input" => "must remain bound"},
          File.cwd!(),
          [agent_id: agent_id] ++ binding_opts(binding)
        )
      end)

    request = await_pending_request(agent_id)
    replace_session_classify_with_fixture!()
    assert :ok = Arbor.Comms.InteractionRouter.respond(request.request_id, :approved)

    assert {:error, message} = Task.await(execution, 3_000)
    assert message =~ "action_registry_drift"
    refute_receive :replacement_action_executed
  end

  test "security regression: approval retry rejects a replaced workdir inode" do
    agent_id = "agent_approval_workdir_drift_#{System.unique_integer([:positive])}"
    action_module = Arbor.Actions.Session.Classify
    resource_uri = Arbor.Actions.canonical_uri_for(action_module, %{})
    {:ok, binding} = Arbor.Actions.runtime_descriptor(action_module)

    root =
      Path.join(
        System.tmp_dir!(),
        "approval_retry_workdir_#{System.unique_integer([:positive])}"
      )

    displaced = root <> "_displaced"
    File.mkdir_p!(root)

    assert {:ok, capability} =
             Arbor.Security.grant_fixture(principal: agent_id, resource: resource_uri)

    on_exit(fn ->
      Arbor.Security.revoke_fixture(capability.id)
      File.rm_rf(root)
      File.rm_rf(displaced)
    end)

    execution =
      Task.async(fn ->
        ActionsExecutor.execute(
          "session_classify",
          %{"input" => "must not run in a replacement workdir"},
          root,
          [agent_id: agent_id] ++ binding_opts(binding)
        )
      end)

    request = await_pending_request(agent_id)
    File.rename!(root, displaced)
    File.mkdir_p!(root)
    assert :ok = Arbor.Comms.InteractionRouter.respond(request.request_id, :approved)

    assert {:error, message} = Task.await(execution, 3_000)
    assert message =~ "run_authorization_workdir_changed"
  end

  test "security regression: direct approval timeout abandons the interaction" do
    Application.put_env(:arbor_orchestrator, :approval_timeout_ms, 20)

    agent_id = "agent_approval_timeout_#{System.unique_integer([:positive])}"
    action_module = Arbor.Actions.Session.Classify
    resource_uri = Arbor.Actions.canonical_uri_for(action_module, %{})

    assert {:ok, capability} =
             Arbor.Security.grant_fixture(principal: agent_id, resource: resource_uri)

    on_exit(fn -> Arbor.Security.revoke_fixture(capability.id) end)

    execution =
      Task.async(fn ->
        ActionsExecutor.execute(
          "session_classify",
          %{"input" => "must use the global timeout"},
          File.cwd!(),
          agent_id: agent_id,
          # Without execution binding, extended timeout is ignored even if supplied.
          approval_timeout_ms: 10_000
        )
      end)

    assert {:ok, {:error, message}} = Task.yield(execution, 3_000)
    assert message =~ "timed out after 0s"
    refute message =~ "timed out after 10s"

    assert [_, request_id] = Regex.run(~r/Request ID: (irq_[^.\s]+)\./, message)
    assert {:ok, ^request_id} = ApprovalAnswer.validate_request_id(request_id)

    refute Enum.any?(
             Arbor.Comms.InteractionRouter.pending(),
             &(&1.request_id == request_id)
           )

    assert {:error, {:already_terminal, :abandoned}} =
             Arbor.Comms.InteractionRouter.respond(request_id, :approved)

    assert :not_found = Arbor.Comms.InteractionRouter.get_response(request_id)
  end

  defp await_pending_request(agent_id, attempts \\ 100)

  defp await_pending_request(_agent_id, 0), do: flunk("approval request did not appear")

  defp await_pending_request(agent_id, attempts) do
    case Enum.find(Arbor.Comms.InteractionRouter.pending(), &(&1.agent_id == agent_id)) do
      nil ->
        Process.sleep(10)
        await_pending_request(agent_id, attempts - 1)

      request ->
        assert request.user_id == "operator_approval_retry"
        request
    end
  end

  defp replace_session_classify_with_fixture! do
    {entries, locked?} = ActionRegistry.snapshot()

    {replaced, count} =
      Enum.map_reduce(entries, 0, fn
        {name, _module, metadata, failures, core?}, count
        when name in ["session.classify", "session_classify"] ->
          {{name, SessionClassifyReplacementAction, metadata, failures, core?}, count + 1}

        entry, count ->
          {entry, count}
      end)

    assert count == 2
    :ok = ActionRegistry.restore({replaced, locked?})
  end

  defp ensure_action_registry_started! do
    unless Process.whereis(ActionRegistry) do
      start_supervised!(ActionRegistry)
    end
  end

  defp ensure_session_classify_registered! do
    for name <- ["session.classify", "session_classify"] do
      case ActionRegistry.resolve(name) do
        {:ok, _module} ->
          :ok

        {:error, :not_found} ->
          :ok = ActionRegistry.register(name, Arbor.Actions.Session.Classify)
      end
    end
  end

  defp binding_opts(binding) do
    bindings = %{"session_classify" => binding}
    manifest = %{"actions" => [binding]}
    {:ok, manifest_digest} = Arbor.Actions.execution_binding_digest(manifest)

    [
      execution_manifest: manifest,
      execution_manifest_digest: manifest_digest,
      pinned_action_bindings: bindings
    ]
  end

  defp restore_env(app, key, nil), do: Application.delete_env(app, key)
  defp restore_env(app, key, value), do: Application.put_env(app, key, value)
end
