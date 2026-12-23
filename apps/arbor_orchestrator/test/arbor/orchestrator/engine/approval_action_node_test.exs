defmodule Arbor.Orchestrator.Engine.ApprovalActionNodeTest do
  @moduledoc """
  An action node whose grant needs approval, in a run without a person at the
  other end of a conversation (a heartbeat, a scheduled pipeline).

  The capability check before the node and the Actions facade in it both look at
  the grant. Only the facade can wait for an answer, so it is the one that asks.
  """

  use ExUnit.Case, async: false

  alias Arbor.Comms.InteractionRouter
  alias Arbor.Orchestrator.ActionsExecutor
  alias Arbor.Security
  alias Arbor.Security.TestCapabilityMutation
  alias Arbor.Trust

  @moduletag :integration

  defmodule Operator do
    @behaviour Arbor.Security.Contracts.OperatorResolver

    @impl true
    def resolve_operator(_principal_id), do: {:ok, "operator_approval_node"}
  end

  defmodule Consensus do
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

  setup do
    {:ok, _} = Application.ensure_all_started(:arbor_comms)
    :ok = Arbor.Security.TestBootstrap.start!()

    for {app, key, value} <- [
          {:arbor_trust, :approval_evidence_provider, ApprovalSource},
          {:arbor_trust, :approval_guard_enabled, true},
          {:arbor_trust, :policy_enforcer_enabled, false},
          {:arbor_capabilities, :consensus_module, Consensus},
          {:arbor_capabilities, :operator_resolver, Operator},
          {:arbor_capabilities, :consensus_escalation_enabled, true},
          {:arbor_capabilities, :use_interaction_router_for_approval, true},
          {:arbor_capabilities, :capability_signing_required, false},
          {:arbor_capabilities, :strict_identity_mode, false},
          {:arbor_capabilities, :identity_verification, false},
          {:arbor_orchestrator, :approval_timeout_ms, 5_000}
        ],
        do: put_env(app, key, value)

    agent_id = "agent_approval_node_#{System.unique_integer([:positive])}"
    on_exit(fn -> TestCapabilityMutation.revoke_all(agent_id) end)

    {:ok, tmp} = Arbor.Common.SafePath.resolve_real(System.tmp_dir!())
    dir = Path.join(tmp, "approval_node_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    File.write!(Path.join(dir, "note.txt"), "content of the note")
    on_exit(fn -> File.rm_rf!(dir) end)

    {:ok, _grant} =
      Security.grant_fixture(
        principal: agent_id,
        resource: "arbor://fs/read#{dir}/**",
        constraints: %{requires_approval: true}
      )

    %{agent_id: agent_id, dir: dir}
  end

  test "the node waits for the answer to one question and then runs", %{
    agent_id: agent_id,
    dir: dir
  } do
    run = Task.async(fn -> run(agent_id, dir) end)
    request = await_request(agent_id)

    assert [^request] = requests(agent_id)
    assert :ok = InteractionRouter.respond(request.request_id, :approved)

    assert {:ok, result} = Task.await(run, 10_000)
    assert %{status: :success} = result.final_outcome
    assert inspect(result.context) =~ "content of the note"
    assert requests(agent_id) == []
  end

  # The tool loop of a conversation goes through the same executor.
  test "a tool call waits for the answer to one question and then runs", ctx do
    link = ctx.dir <> "_link"
    File.ln_s!(ctx.dir, link)
    on_exit(fn -> File.rm(link) end)

    {:ok, _grant} =
      Security.grant_fixture(
        principal: ctx.agent_id,
        resource: "arbor://fs/write#{link}/**",
        constraints: %{requires_approval: true}
      )

    args = %{"path" => "new.txt", "content" => "written by the tool"}

    call =
      Task.async(fn ->
        ActionsExecutor.execute("file_write", args, link, agent_id: ctx.agent_id)
      end)

    request = await_request(ctx.agent_id)
    refute File.exists?(Path.join(ctx.dir, "new.txt"))
    assert :ok = InteractionRouter.respond(request.request_id, :approved)

    assert {:ok, _result} = Task.await(call, 10_000)
    assert File.read!(Path.join(ctx.dir, "new.txt")) == "written by the tool"
    assert requests(ctx.agent_id) == []
  end

  test "the node fails when the answer is no", %{agent_id: agent_id, dir: dir} do
    run = Task.async(fn -> run(agent_id, dir) end)
    request = await_request(agent_id)
    assert :ok = InteractionRouter.respond(request.request_id, :rejected)

    assert {:ok, result} = Task.await(run, 10_000)
    assert result.final_outcome.status == :fail
    assert result.final_outcome.failure_reason =~ "denied by the operator"
  end

  test "the node of a frozen agent waits, with a grant that needs no approval", %{dir: dir} do
    for {module, opts} <- [
          {Trust.EventStore, []},
          {Trust.Store, []},
          {Trust.Manager, [circuit_breaker: false, decay: false, event_store: true]}
        ],
        is_nil(Process.whereis(module)),
        do: start_supervised!({module, opts})

    agent_id = "agent_frozen_node_#{System.unique_integer([:positive])}"
    on_exit(fn -> TestCapabilityMutation.revoke_all(agent_id) end)
    {:ok, _profile} = Trust.create_trust_profile(agent_id)

    {:ok, _grant} =
      Security.grant_fixture(principal: agent_id, resource: "arbor://fs/read#{dir}/**")

    assert {:ok, %{final_outcome: %{status: :success}}} = run(agent_id, dir)

    :ok = Trust.freeze_trust(agent_id, :incident)
    run = Task.async(fn -> run(agent_id, dir) end)
    request = await_request(agent_id)
    assert request.metadata.reason == :trust_frozen
    assert :ok = InteractionRouter.respond(request.request_id, :approved)

    assert {:ok, %{final_outcome: %{status: :success}}} = Task.await(run, 10_000)
  end

  defp run(agent_id, dir) do
    dot = """
    digraph ApprovalActionNode {
      start [shape=Mdiamond]
      read [type=exec, target=action, action=file_read, arg.path="#{dir}/note.txt"]
      done [shape=Msquare]
      start -> read -> done
    }
    """

    Arbor.Orchestrator.run(dot,
      authorization: true,
      agent_id: agent_id,
      caller_id: agent_id,
      workdir: dir,
      authorizer: fn _principal, _type -> :ok end,
      resumable: false
    )
  end

  defp requests(agent_id),
    do: Enum.filter(InteractionRouter.pending(), &(&1.agent_id == agent_id))

  defp await_request(agent_id, attempts \\ 500)
  defp await_request(_agent_id, 0), do: flunk("nobody was asked")

  defp await_request(agent_id, attempts) do
    case requests(agent_id) do
      [] ->
        Process.sleep(10)
        await_request(agent_id, attempts - 1)

      [request | _] ->
        request
    end
  end

  defp put_env(app, key, value) do
    previous = Application.fetch_env(app, key)
    Application.put_env(app, key, value)

    on_exit(fn ->
      case previous do
        {:ok, old} -> Application.put_env(app, key, old)
        :error -> Application.delete_env(app, key)
      end
    end)
  end
end
