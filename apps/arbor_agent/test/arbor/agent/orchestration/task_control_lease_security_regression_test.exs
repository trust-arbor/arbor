defmodule Arbor.Agent.Orchestration.TaskControlLeaseSecurityRegressionTest do
  @moduledoc """
  Causal public security regression for automatic exact-task authority after
  Orchestration.dispatch/3.

  This file must compile and run unchanged against the immediate parent and the
  candidate. It must not reference TaskControlLease or any candidate-only API.

  Decisive parent failure: after a dispatch authorized only with
  `arbor://agent/dispatch/<agent>`, `Orchestration.task_status/2` for the
  returned task_id fails with `{:unauthorized, :task_read_required}` on the
  parent (dispatch never minted task-read authority). On the candidate the same
  public call succeeds because dispatch atomically grants the exact-task lease.
  """
  use ExUnit.Case, async: false

  @moduletag :fast
  @moduletag :security_regression

  alias Arbor.Agent.Orchestration
  alias Arbor.Agent.Orchestration.TaskStore
  alias Arbor.Security

  defmodule HangRunner do
    @moduledoc false
    def run(_agent_id, _task, _opts) do
      Process.sleep(60_000)
      {:ok, %{result_type: :test, payload: %{}, raw: "hang"}}
    end
  end

  defmodule FakeInteractionRouter do
    @moduledoc false
    def pending_interactions, do: Process.get({__MODULE__, :pending}, [])

    def respond_to_interaction(id, decision, metadata) do
      send(self(), {:interaction_respond, id, decision, metadata})
      :ok
    end
  end

  defmodule FakeConsensus do
    @moduledoc false
    def list_pending_proposals, do: []
  end

  # The lease owner asks in a process of its own.
  defmodule RefusalLog do
    @moduledoc false
    @behaviour Arbor.Security.Contracts.EventLogAdapter

    @impl true
    def persist_security_event(:authorization_denied, data) do
      send(:persistent_term.get(__MODULE__), {:refused, data.principal_id, data.resource_uri})
      :ok
    end

    def persist_security_event(_type, _data), do: :ok

    @impl true
    def read_security_events(_opts), do: {:ok, []}
  end

  setup_all do
    {:ok, _} = Application.ensure_all_started(:arbor_capabilities)
    {:ok, _} = Application.ensure_all_started(:arbor_agent)

    backend =
      Application.get_env(:arbor_capabilities, :storage_backend, Arbor.Security.Store.JSONFile)

    for {name, collection} <- [
          {:arbor_security_capabilities, "capabilities"},
          {:arbor_security_identities, "identities"},
          {:arbor_security_signing_keys, "signing_keys"}
        ] do
      child =
        Supervisor.child_spec(
          {Arbor.Persistence.BufferedStore,
           name: name, backend: backend, write_mode: :sync, collection: collection},
          id: name
        )

      case Supervisor.start_child(Arbor.Security.Supervisor, child) do
        {:ok, _pid} -> :ok
        {:error, {:already_started, _pid}} -> :ok
        {:error, :already_present} -> :ok
      end
    end

    for child <- [
          {Arbor.Security.Identity.Registry, []},
          {Arbor.Security.Identity.NonceCache, []},
          {Arbor.Security.SystemAuthority, []},
          {Arbor.Security.Constraint.RateLimiter, []},
          {Arbor.Security.CapabilityStore, []},
          {Arbor.Security.Reflex.Registry, []}
        ] do
      case Supervisor.start_child(Arbor.Security.Supervisor, child) do
        {:ok, _pid} -> :ok
        {:error, {:already_started, _pid}} -> :ok
        {:error, :already_present} -> :ok
      end
    end

    assert Process.whereis(Arbor.Security.CapabilityStore) != nil
    :ok
  end

  setup do
    original_identity = Application.get_env(:arbor_capabilities, :identity_verification, true)
    original_reflex = Application.get_env(:arbor_capabilities, :reflex_checking_enabled, true)
    original_strict = Application.get_env(:arbor_capabilities, :strict_identity_mode, false)

    original_signing =
      Application.get_env(:arbor_capabilities, :capability_signing_required, true)

    authorization_posture = [
      {:arbor_capabilities, :policy_enforcer_enabled},
      {:arbor_capabilities, :approval_guard_enabled},
      {:arbor_capabilities, :consensus_escalation_enabled},
      {:arbor_capabilities, :uri_registry_enforcement},
      {:arbor_capabilities, :invocation_receipts_enabled},
      {:arbor_trust, :policy_enforcer_enabled},
      {:arbor_trust, :approval_guard_enabled}
    ]

    previous_posture =
      Enum.map(authorization_posture, fn {app, key} ->
        previous = Application.fetch_env(app, key)
        Application.put_env(app, key, false)
        {app, key, previous}
      end)

    Application.put_env(:arbor_capabilities, :identity_verification, false)
    Application.put_env(:arbor_capabilities, :reflex_checking_enabled, false)
    Application.put_env(:arbor_capabilities, :strict_identity_mode, false)
    Application.put_env(:arbor_capabilities, :capability_signing_required, false)

    supervisor_name = unique_name(:lease_sec_supervisor)
    store_name = unique_name(:lease_sec_store)

    supervisor =
      start_supervised!({Task.Supervisor, name: supervisor_name}, id: supervisor_name)

    Arbor.Agent.Orchestration.TaskControlRecoveryMemory.ensure!()
    Arbor.Agent.Orchestration.TaskControlRecoveryMemory.reset!()

    store =
      start_supervised!(
        {TaskStore,
         name: store_name,
         task_supervisor: supervisor,
         recovery_force_ready: true,
         task_control_recovery_facade: Arbor.Agent.Orchestration.TaskControlRecoveryMemory},
        id: store_name
      )

    Process.delete({FakeInteractionRouter, :pending})

    on_exit(fn ->
      Application.put_env(:arbor_capabilities, :identity_verification, original_identity)
      Application.put_env(:arbor_capabilities, :reflex_checking_enabled, original_reflex)
      Application.put_env(:arbor_capabilities, :strict_identity_mode, original_strict)
      Application.put_env(:arbor_capabilities, :capability_signing_required, original_signing)

      Enum.each(previous_posture, fn
        {app, key, {:ok, value}} -> Application.put_env(app, key, value)
        {app, key, :error} -> Application.delete_env(app, key)
      end)
    end)

    %{store: store}
  end

  test "security regression: lease owner refuses arbitrary capability grant", %{store: _store} do
    principal = "agent_unadmitted_#{System.unique_integer([:positive])}"
    resource = "arbor://agent/task/read/task_unadmitted"

    assert {:error, :lease_grant_unauthorized} =
             GenServer.call(
               Arbor.Agent.Orchestration.LeaseGrantOwner,
               {:grant, [principal: principal, resource: resource]}
             )

    assert {:ok, capabilities} = Security.list_capabilities(principal)
    refute Enum.any?(capabilities, &(&1.resource_uri == resource))
  end

  test "security regression: acknowledged reservation alone cannot mint a lease", %{store: store} do
    principal = "agent_no_dispatch_#{System.unique_integer([:positive])}"
    target = "agent_reserved_#{System.unique_integer([:positive])}"

    assert {:ok, %{task_id: task_id, reservation_token: token}} =
             TaskStore.reserve(target, name: store)

    assert :ok =
             TaskStore.commit_recovery_marker(task_id, token,
               name: store,
               control_principal_id: principal
             )

    assert {:ok, spec} =
             Arbor.Agent.Orchestration.TaskControlLease.grant_spec(
               :task_read,
               principal,
               task_id,
               DateTime.utc_now()
             )

    assert {:error, :lease_dispatch_unauthorized} =
             Arbor.Agent.Orchestration.LeaseGrantOwner.grant(
               :task_read,
               spec,
               token,
               name: store
             )

    assert {:ok, []} = Security.list_capabilities(principal)
  end

  test "security regression: dispatch omits required caller authority on parent; candidate mints exact-task authority",
       %{store: store} do
    caller = "agent_lease_caller_#{System.unique_integer([:positive])}"
    agent = "agent_lease_target_#{System.unique_integer([:positive])}"

    # Only dispatch authority — no permanent task/read, approval/read, etc.
    assert {:ok, _} =
             Security.grant_fixture(
               principal: caller,
               resource: "arbor://agent/dispatch/#{agent}",
               max_uses: 1,
               constraints: %{},
               delegation_depth: 0
             )

    # A rejected caller-selected task ID must not spend the one-use dispatch
    # grant before the valid dispatch below.
    assert {:error, :caller_selected_task_id_rejected} =
             Orchestration.dispatch(agent, "work a",
               caller_id: caller,
               task_id: "task_should_reject",
               task_store: TaskStore,
               runner: HangRunner,
               name: store
             )

    assert {:ok, task_a} =
             Orchestration.dispatch(agent, "work a",
               caller_id: caller,
               task_store: TaskStore,
               runner: HangRunner,
               name: store
             )

    assert is_binary(task_a)

    # DECISIVE PUBLIC ASSERTION (parent fails here; candidate passes):
    # task_status is a pre-existing public Orchestration operation. On the
    # parent, dispatch never granted task-read, so this fails closed. On the
    # candidate, the atomic lease includes exact task-read.
    assert {:ok, status} =
             Orchestration.task_status(task_a, caller_id: caller, name: store)

    assert status.task_id == task_a
    refute Map.has_key?(status, :task_control_lease)
    refute Map.has_key?(status, :approval_answer_cap_id)

    # Causal public path: task A result is authorized by the automatic lease
    # (not_ready while running, or ok when finished) without lease/cap leakage.
    case Orchestration.task_result(task_a, caller_id: caller, name: store) do
      {:error, :not_ready} ->
        :ok

      {:ok, result} when is_map(result) ->
        refute Map.has_key?(result, :task_control_lease)
        refute Map.has_key?(result, :approval_answer_cap_id)

      other ->
        flunk("unexpected task_result for leased task A: #{inspect(other)}")
    end

    # Sibling task B without caller lease for B.
    task_b = "task_lease_b_#{System.unique_integer([:positive])}"

    assert {:ok, ^task_b} =
             TaskStore.dispatch(agent, "work b",
               name: store,
               task_id: task_b,
               runner: HangRunner
             )

    # Prefix-like sibling shares a string prefix with task A but must not inherit
    # task-A authority (exact-task scope only).
    prefix_like = task_a <> "x"

    assert {:ok, ^prefix_like} =
             TaskStore.dispatch(agent, "work prefix",
               name: store,
               task_id: prefix_like,
               runner: HangRunner
             )

    assert {:error, {:unauthorized, :task_read_required}} =
             Orchestration.task_status(task_b, caller_id: caller, name: store)

    assert {:error, {:unauthorized, :task_read_required}} =
             Orchestration.task_result(task_b, caller_id: caller, name: store)

    assert {:error, {:unauthorized, :task_steer_required}} =
             Orchestration.steer_task(task_b, "nope", caller_id: caller, name: store)

    assert {:error, {:unauthorized, :task_cancel_required}} =
             Orchestration.cancel_task(task_b, caller_id: caller, name: store)

    assert {:error, {:unauthorized, :task_adoption_required}} =
             Orchestration.adopt_task_change(task_b, "main", caller_id: caller, name: store)

    assert {:error, {:unauthorized, :task_read_required}} =
             Orchestration.task_status(prefix_like, caller_id: caller, name: store)

    assert {:error, {:unauthorized, :task_read_required}} =
             Orchestration.task_result(prefix_like, caller_id: caller, name: store)

    assert {:error, {:unauthorized, :task_steer_required}} =
             Orchestration.steer_task(prefix_like, "nope", caller_id: caller, name: store)

    assert {:error, {:unauthorized, :task_cancel_required}} =
             Orchestration.cancel_task(prefix_like, caller_id: caller, name: store)

    assert {:error, {:unauthorized, :task_adoption_required}} =
             Orchestration.adopt_task_change(prefix_like, "main", caller_id: caller, name: store)

    assert {:error, :invalid_task_id} =
             Orchestration.task_status(task_a <> "/evil", caller_id: caller, name: store)

    assert {:error, :invalid_task_id} =
             Orchestration.task_status(task_a <> "*", caller_id: caller, name: store)

    # Behavioral list filter: task-A, task-B, and prefix-like pending approvals.
    irq_a = "irq_a_#{System.unique_integer([:positive])}"
    irq_b = "irq_b_#{System.unique_integer([:positive])}"
    irq_prefix = "irq_prefix_#{System.unique_integer([:positive])}"
    irq_bad = "irq_bad_#{System.unique_integer([:positive])}"

    Process.put(
      {FakeInteractionRouter, :pending},
      [
        interaction_request(irq_a, agent, caller, "arbor://shell/exec",
          metadata: %{principal_id: agent, task_id: task_a}
        ),
        interaction_request(irq_b, agent, caller, "arbor://shell/exec",
          metadata: %{principal_id: agent, task_id: task_b}
        ),
        interaction_request(irq_prefix, agent, caller, "arbor://shell/exec",
          metadata: %{principal_id: agent, task_id: prefix_like}
        ),
        interaction_request(irq_bad, agent, caller, "arbor://shell/exec",
          metadata: %{principal_id: agent, task_id: task_a <> "/**"}
        )
      ]
    )

    assert {:ok, listed} =
             Orchestration.list_pending_approvals(
               caller_id: caller,
               task_id: task_a,
               interaction_router: FakeInteractionRouter,
               consensus_module: FakeConsensus
             )

    listed_ids = Enum.map(listed, & &1.id)
    assert irq_a in listed_ids
    refute irq_b in listed_ids
    refute irq_prefix in listed_ids
    refute irq_bad in listed_ids

    # Prefix-like task filter must not inherit task-A approval-read authority.
    assert {:error, {:unauthorized, _}} =
             Orchestration.list_pending_approvals(
               caller_id: caller,
               task_id: prefix_like,
               interaction_router: FakeInteractionRouter,
               consensus_module: FakeConsensus
             )

    # Unfiltered list still requires global approval-read (not held).
    assert {:error, {:unauthorized, _}} =
             Orchestration.list_pending_approvals(
               caller_id: caller,
               interaction_router: FakeInteractionRouter,
               consensus_module: FakeConsensus
             )

    # Public answer_approval with real pending records.
    assert :ok =
             Orchestration.answer_approval(irq_a, :approve,
               caller_id: caller,
               interaction_router: FakeInteractionRouter,
               consensus_module: FakeConsensus
             )

    assert {:error, {:unauthorized, :approval_answer_required}} =
             Orchestration.answer_approval(irq_b, :approve,
               caller_id: caller,
               interaction_router: FakeInteractionRouter,
               consensus_module: FakeConsensus
             )

    assert {:error, {:unauthorized, :approval_answer_required}} =
             Orchestration.answer_approval(irq_prefix, :approve,
               caller_id: caller,
               interaction_router: FakeInteractionRouter,
               consensus_module: FakeConsensus
             )

    assert {:error, {:unauthorized, :approval_answer_required}} =
             Orchestration.answer_approval(irq_bad, :approve,
               caller_id: caller,
               interaction_router: FakeInteractionRouter,
               consensus_module: FakeConsensus
             )

    # Restart the signing owner after minting. TaskStore's pending retirement
    # membership must still authorize exact revocation after its in-memory
    # mint set disappears.
    assert :ok =
             Supervisor.terminate_child(
               Arbor.Agent.AppSupervisor,
               Arbor.Agent.Orchestration.LeaseGrantOwner
             )

    assert {:ok, _} =
             Supervisor.restart_child(
               Arbor.Agent.AppSupervisor,
               Arbor.Agent.Orchestration.LeaseGrantOwner
             )

    # Exact-task cancel and retirement work after owner restart.
    assert {:ok, %{state: :cancelled}} =
             Orchestration.cancel_task(task_a, caller_id: caller, name: store)

    {:ok, cancel_uri} =
      Arbor.Agent.Orchestration.TaskControlLease.uri(:task_cancel, task_a)

    assert_denied_eventually(caller, cancel_uri, 100)
  end

  test "security regression: what a general grant permits does not look refused", ctx do
    record_refusals()
    unique = System.unique_integer([:positive])
    {caller, agent} = {"agent_general_#{unique}", "agent_worker_#{unique}"}
    opts = [caller_id: caller, task_store: TaskStore, runner: HangRunner, name: ctx.store]
    dispatch = fn -> Orchestration.dispatch(agent, "work", opts) end

    assert {:error, {:unauthorized, :agent_dispatch_required}} = dispatch.()
    assert refused(caller) == ["arbor://agent/dispatch/#{agent}"]

    grant!(caller, "arbor://agent/dispatch")
    assert {:ok, task_id} = dispatch.()
    assert refused(caller) == []

    # The caller got a grant for each address of the task. This one did not.
    other = "agent_other_#{unique}"
    opts = [caller_id: other, name: ctx.store]
    approvals = [interaction_router: FakeInteractionRouter, consensus_module: FakeConsensus]

    question =
      interaction_request("irq_#{unique}", agent, caller, "arbor://shell/exec",
        metadata: %{principal_id: agent, task_id: task_id}
      )

    Process.put({FakeInteractionRouter, :pending}, [question])

    for {general, exact, call} <- [
          {"arbor://agent/task/read", "/#{task_id}",
           fn -> Orchestration.task_status(task_id, opts) end},
          {"arbor://approval/read", "/task/#{task_id}",
           fn ->
             Orchestration.list_pending_approvals(approvals ++ [task_id: task_id] ++ opts)
           end},
          {"arbor://approval/answer", "/task/#{task_id}",
           fn -> Orchestration.answer_approval("irq_#{unique}", :approve, approvals ++ opts) end},
          {"arbor://agent/task/cancel", "/#{task_id}",
           fn -> Orchestration.cancel_task(task_id, opts) end}
        ] do
      assert {:error, {:unauthorized, _reason}} = call.()
      assert refused(other) == [general <> exact]

      grant!(other, general)
      result = call.()
      assert result == :ok or match?({:ok, _}, result), "#{general}: #{inspect(result)}"
      assert refused(other) == []
    end
  end

  defp grant!(principal, resource) do
    assert {:ok, _grant} = Security.grant_fixture(principal: principal, resource: resource)
    on_exit(fn -> Security.TestCapabilityMutation.revoke_all(principal) end)
  end

  defp record_refusals do
    previous = Application.fetch_env(:arbor_capabilities, :event_log_adapter)
    :persistent_term.put(RefusalLog, self())
    Application.put_env(:arbor_capabilities, :event_log_adapter, RefusalLog)

    on_exit(fn ->
      case previous do
        {:ok, adapter} -> Application.put_env(:arbor_capabilities, :event_log_adapter, adapter)
        :error -> Application.delete_env(:arbor_capabilities, :event_log_adapter)
      end
    end)
  end

  defp refused(principal) do
    receive do
      {:refused, ^principal, resource} -> [resource | refused(principal)]
    after
      0 -> []
    end
  end

  defp assert_denied_eventually(_principal, _resource, 0),
    do: flunk("cancel lease remained authorized after retirement")

  defp assert_denied_eventually(principal, resource, attempts) do
    case Security.authorize(principal, resource, :execute, verify_identity: false) do
      {:ok, :authorized} ->
        Process.sleep(50)
        assert_denied_eventually(principal, resource, attempts - 1)

      {:error, _} ->
        :ok
    end
  end

  defp interaction_request(id, agent_id, user_id, resource_uri, opts) do
    metadata = Keyword.get(opts, :metadata, %{principal_id: agent_id})

    %{
      request_id: id,
      kind: :approval,
      agent_id: agent_id,
      user_id: user_id,
      description: "Authorization request for #{resource_uri}",
      resource_uri: resource_uri,
      metadata: metadata,
      submitted_at: DateTime.utc_now()
    }
  end

  defp unique_name(prefix) do
    :"#{prefix}_#{System.unique_integer([:positive])}"
  end
end
