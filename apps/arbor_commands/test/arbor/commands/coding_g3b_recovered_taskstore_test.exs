defmodule Arbor.Commands.CodingG3BRecoveredTaskStoreTest do
  @moduledoc """
  Authentic CodingTaskExecutor + TaskStore restart/finalize recovery.

  Lives in arbor_commands because that library may depend on both arbor_agent
  and arbor_orchestrator. The runner is the production Engine-facing
  `run_file_as/4` seam; TaskStore still owns outer lifecycle and finalization.
  """
  use ExUnit.Case, async: false

  @moduletag :fast
  @moduletag :security_regression

  alias Arbor.Agent.Orchestration.{TaskControlLease, TaskControlRecoveryMemory, TaskStore}
  alias Arbor.Orchestrator.CodingPlan.{ArtifactStore, CodingRunRecoveryCore}
  alias Arbor.Orchestrator.CodingTaskExecutor

  defmodule CapturingRunner do
    @moduledoc false

    @tree String.duplicate("a", 40)
    @head String.duplicate("b", 40)
    @digest String.duplicate("c", 64)
    @other String.duplicate("d", 64)
    @observed "2026-07-22T12:00:00.000Z"

    def run_file_as(_path, _principal, %Arbor.Contracts.Security.SigningAuthority{}, opts) do
      maybe_wait_for_hold()
      iv = Keyword.get(opts, :initial_values, %{})

      {:ok,
       %{
         run_id: Keyword.get(opts, :run_id),
         context: %{
           "status" => "change_committed",
           "canonical_status" => "change_committed",
           "branch" => "arbor/coding-agent/test",
           "commit_hash" => "abc123def",
           "workspace_id" => "ws_1",
           "worker_session_id" => "worker_1",
           "worker_provider_session_id" => "provider_session_1",
           "coding_plan_validation_program" => Map.get(iv, "coding_plan_validation_program"),
           "validation_candidate_tree_oid" => @tree,
           "validation_observed_at" => @observed,
           "validation" => %{
             "path" => "/owner/worktree",
             "exit_code" => 0,
             "passed" => true,
             "reason" => nil,
             "stdout" => "compile output",
             "stderr" => "",
             "feedback" => %{
               "exit_code" => 0,
               "passed" => true,
               "stdout_excerpt" => "ignored output",
               "stderr_excerpt" => "",
               "stdout_truncated" => false,
               "stderr_truncated" => false,
               "stdout_sha256" => @digest,
               "stderr_sha256" => @other
             },
             "feedback_json" => "ignored raw feedback",
             "validated_tree_oid" => @tree,
             "validated_head" => @head,
             "termination" => nil
           },
           "worker" => %{
             "worker_session_id" => "worker_1",
             "provider" => Map.get(iv, "acp_agent", "codex"),
             "model" => Map.get(iv, "model", "default")
           },
           "worker_status" => %{
             "worker_session_id" => "worker_1",
             "provider" => Map.get(iv, "acp_agent", "codex"),
             "model" => Map.get(iv, "model", "default"),
             "session_id" => "provider_session_1"
           },
           "worker_msg" => %{
             "delivery_status" => "delivered",
             "stop_reason" => "end_turn",
             "session_id" => "provider_session_1"
           }
         },
         completed_nodes: [],
         final_outcome: %{status: :success},
         taint: %{},
         node_durations: %{}
       }}
    end

    defp maybe_wait_for_hold do
      case Application.get_env(:arbor_orchestrator, :g3b_runner_hold) do
        pid when is_pid(pid) ->
          send(pid, {:g3b_runner_waiting, self()})

          receive do
            :g3b_runner_release -> :ok
          after
            15_000 -> :ok
          end

        _other ->
          :ok
      end
    end
  end

  defmodule AuthenticExecutor do
    @moduledoc false

    defdelegate run(agent_id, task, context), to: CodingTaskExecutor
    defdelegate recover_task(agent_id, context), to: CodingTaskExecutor
    defdelegate probe_recovery(agent_id, context), to: CodingTaskExecutor
    defdelegate finalize_task(agent_id, result, controls, context), to: CodingTaskExecutor

    defdelegate finalize_terminal_task(agent_id, envelope, controls, context),
      to: CodingTaskExecutor

    defdelegate adopt_task(agent_id, result, request, context), to: CodingTaskExecutor
    defdelegate cancel_task(agent_id, context), to: CodingTaskExecutor
    defdelegate task_status(agent_id, context), to: CodingTaskExecutor

    def steer_task(_agent_id, _control, _context), do: {:ok, :same_session_follow_up}
  end

  defmodule FakeCompiler do
    @moduledoc false

    def compile(plan, opts) do
      opts =
        if Keyword.has_key?(opts, :template_path) or Keyword.has_key?(opts, :template_source) do
          opts
        else
          Keyword.put(opts, :template_path, Arbor.Orchestrator.Config.coding_pipeline_path())
        end

      Arbor.Orchestrator.CodingPlan.Compiler.compile(plan, opts)
    end
  end

  defmodule FakeSecurity do
    @moduledoc false

    alias Arbor.Contracts.Security.{SigningAuthority, SigningAuthorityBootstrap}

    # CodingTaskExecutor.security_facade/0 admits a module only when it exports
    # the claim/bootstrap pair. CodingAuthority.acquire/3 then asks the injected
    # provider for a bootstrap and claims it back through this same module.
    def issue_signing_authority_bootstrap(agent_id, purpose) do
      SigningAuthorityBootstrap.new(
        token: :crypto.hash(:sha256, "g3b-bootstrap-" <> agent_id),
        principal_id: agent_id,
        purpose: purpose
      )
    end

    def claim_signing_authority(%SigningAuthorityBootstrap{
          principal_id: agent_id,
          purpose: purpose
        }) do
      SigningAuthority.new(
        token: :crypto.hash(:sha256, "g3b-authority-" <> agent_id),
        principal_id: agent_id,
        purpose: purpose
      )
    end

    def claim_signing_authority(_bootstrap), do: {:error, :invalid_signing_authority_bootstrap}

    def close_signing_authority_bootstrap(%SigningAuthorityBootstrap{}), do: :ok

    def close_signing_authority_bootstrap(_),
      do: {:error, :invalid_signing_authority_bootstrap}

    def load_signing_key(agent_id),
      do: {:ok, :crypto.hash(:sha256, "g3b-key-" <> agent_id)}

    def signing_key_status(_agent_id), do: {:ok, :available}

    def build_signing_authority_acquisition_proof(agent_id, _key, opts) do
      {:ok, {:g3b_proof, agent_id, Keyword.fetch!(opts, :owner)}}
    end

    def open_signing_authority({:g3b_proof, agent_id, _owner}) do
      Arbor.Contracts.Security.SigningAuthority.new(%{
        token: :crypto.hash(:sha256, agent_id),
        principal_id: agent_id,
        purpose: :coding_task_executor
      })
    end

    def sign_with_authority(%Arbor.Contracts.Security.SigningAuthority{}, _resource),
      do: {:ok, :signed}

    def close_signing_authority(%Arbor.Contracts.Security.SigningAuthority{}), do: :ok
    def close_signing_authority(_), do: {:error, :invalid_signing_authority}
    def authorize(_agent_id, _resource, _action, _opts \\ []), do: {:ok, :authorized}

    def list_capabilities(principal_id, opts \\ []) do
      {:ok,
       [
         %{
           id: "g3b-cap-#{principal_id}",
           principal_id: principal_id,
           resource_uri: "arbor://**",
           expires_at: nil,
           task_id: Keyword.get(opts, :task_id),
           session_id: Keyword.get(opts, :session_id),
           cover_all: true
         }
       ]}
    end

    def capability_authorizes?(capability, resource, opts \\ [])
    def capability_authorizes?(%{cover_all: true}, _resource, _opts), do: true
    def capability_authorizes?(_capability, _resource, _opts), do: false

    def normalize_authorization_resource_uri(resource, _opts), do: {:ok, resource}
  end

  defmodule ReadinessObservers do
    @moduledoc false

    alias Arbor.Contracts.LLM.ProviderObservation

    def security_available?, do: true
    def signing_key_status(_agent_id), do: {:ok, :available}

    def acp_provider_readiness(provider, model) do
      now = DateTime.utc_now()
      observed_at = DateTime.to_iso8601(now, :extended)
      expires_at = DateTime.to_iso8601(DateTime.add(now, 20, :second), :extended)

      {:ok, observation} =
        ProviderObservation.normalize(%{
          provider: provider,
          source: "acp_provider_readiness",
          runtime: "acp",
          observed_at: observed_at,
          expires_at: expires_at,
          availability: "degraded",
          auth_health: "unknown",
          model_catalog_membership: "unknown",
          quota_state: "unknown",
          subscription_capacity_state: "unknown",
          requested_model_id: model,
          launch_bound_model_id: model
        })

      {:ok, digest} = ProviderObservation.digest(observation)
      %{"observation" => observation, "digest" => digest}
    end

    def coding_toolchain_identity, do: toolchain_identity()
    def validation_capacity_observer, do: :available

    def coding_dependency_baseline_admission(_repo_path, _base_ref),
      do: {:ok, %{"matched" => true}}

    def coding_validation_runtime_admission do
      {:ok,
       %{
         "driver" => "podman",
         "state" => "pinned",
         "probe" => "passed",
         "host_os" => "linux"
       }}
    end

    defp toolchain_identity do
      base = %{
        "schema_version" => 1,
        "platform" => "unix:test",
        "architecture" => "test",
        "otp_release" => "28",
        "elixir_version" => "1.19.5",
        "mix_wrapper_path" => "/reviewed/bin/mix",
        "runtime_roots" => %{
          "erlang_root" => "/runtime/erlang",
          "elixir_root" => "/runtime/elixir"
        }
      }

      {:ok, Map.put(base, "identity_digest", sha256(canonical_json(base)))}
    end

    defp canonical_json(value) when is_map(value) do
      value
      |> Enum.sort_by(fn {key, _value} -> key end)
      |> Enum.map(fn {key, nested} -> [Jason.encode!(key), ":", canonical_json(nested)] end)
      |> then(&["{", Enum.intersperse(&1, ","), "}"])
    end

    defp canonical_json(value) when is_list(value),
      do: ["[", Enum.intersperse(Enum.map(value, &canonical_json/1), ","), "]"]

    defp canonical_json(value), do: Jason.encode!(value)
    defp sha256(value), do: :crypto.hash(:sha256, value) |> Base.encode16(case: :lower)
  end

  defmodule PipelineStatusETS do
    @moduledoc false
    @table :g3b_cmd_pipeline_status

    def ensure! do
      case :ets.whereis(@table) do
        :undefined -> _ = :ets.new(@table, [:named_table, :public, :set])
        _ -> :ok
      end
    end

    def put_record(id, record) do
      ensure!()
      :ets.insert(@table, {id, record})
      :ok
    end

    def get_record(id) do
      ensure!()

      case :ets.lookup(@table, id) do
        [{^id, record}] -> record
        _ -> nil
      end
    end

    def get(id), do: get_record(id)
    def mark_abandoned(_id), do: :ok
  end

  defmodule TrackingSecurity do
    @moduledoc false
    @table :g3b_cmd_task_control_security

    def ensure_table! do
      case :ets.whereis(@table) do
        :undefined -> _ = :ets.new(@table, [:named_table, :public, :set])
        _ -> :ok
      end

      :ok
    end

    def reset! do
      ensure_table!()
      :ets.insert(@table, {:revokes_by_task, []})
      :ets.insert(@table, {:caps, %{}})
      :ok
    end

    def ensure!, do: reset!()

    def grant(opts) do
      ensure_table!()
      task_id = opts[:task_id]
      kind = get_in(opts, [:metadata, :kind]) || "k"
      id = "cap_#{kind}_#{System.unique_integer([:positive])}"
      caps = lookup_caps()
      record = %{id: id, resource_uri: opts[:resource], task_id: task_id}
      :ets.insert(@table, {:caps, Map.put(caps, task_id, [record | Map.get(caps, task_id, [])])})
      {:ok, record}
    end

    def revoke(capability_id) do
      ensure_table!()

      caps =
        Map.new(lookup_caps(), fn {task_id, records} ->
          {task_id, Enum.reject(records, &(&1.id == capability_id))}
        end)

      :ets.insert(@table, {:caps, caps})
      :ok
    end

    def revoke_by_task(task_id) do
      ensure_table!()
      revokes = lookup(:revokes_by_task, [])
      :ets.insert(@table, {:revokes_by_task, [task_id | revokes]})
      caps = lookup_caps()
      :ets.insert(@table, {:caps, Map.put(caps, task_id, [])})
      {:ok, 0}
    end

    def list_capabilities(_principal, opts \\ []) do
      ensure_table!()
      {:ok, Map.get(lookup_caps(), Keyword.get(opts, :task_id), [])}
    end

    def caps_for(task_id), do: Map.get(lookup_caps(), task_id, [])
    def revokes_by_task, do: lookup(:revokes_by_task, [])

    defp lookup_caps do
      case :ets.lookup(@table, :caps) do
        [{:caps, map}] -> map
        _ -> %{}
      end
    end

    defp lookup(key, default) do
      case :ets.lookup(@table, key) do
        [{^key, value}] -> value
        _ -> default
      end
    end
  end

  setup do
    unless Process.whereis(Arbor.Security.UriRegistry) do
      start_supervised!({Arbor.Security.UriRegistry, []})
    end

    originals = %{
      runner: Application.get_env(:arbor_orchestrator, :coding_pipeline_runner),
      compiler: Application.get_env(:arbor_orchestrator, :coding_plan_compiler),
      logs: Application.get_env(:arbor_orchestrator, :coding_pipeline_logs_root),
      repos: Application.get_env(:arbor_orchestrator, :coding_repo_roots),
      worktrees: Application.get_env(:arbor_orchestrator, :coding_worktree_roots),
      security: Application.get_env(:arbor_orchestrator, :security_module),
      authority_provider: Application.get_env(:arbor_orchestrator, :coding_authority_provider),
      available: Application.get_env(:arbor_orchestrator, :security_available_override),
      status: Application.get_env(:arbor_orchestrator, :pipeline_status_module),
      path: Application.get_env(:arbor_orchestrator, :coding_pipeline_path),
      readiness_observer:
        Application.get_env(:arbor_orchestrator, :coding_readiness_observer_module),
      readiness_security:
        Application.get_env(:arbor_orchestrator, :coding_readiness_security_module),
      executors: Application.get_env(:arbor_agent, :task_executors)
    }

    tmp =
      Path.join(System.tmp_dir!(), "g3b-taskstore-#{System.unique_integer([:positive])}")

    File.mkdir_p!(tmp)
    repo_scope = Path.join(tmp, "repo-scope")
    repo = Path.join(repo_scope, "repo")
    worktrees = Path.join(tmp, "worktrees")
    File.mkdir_p!(repo_scope)
    File.mkdir_p!(worktrees)
    File.mkdir_p!(repo)
    {_out, 0} = System.cmd("git", ["init", "--quiet", repo], stderr_to_stdout: true)
    {:ok, tmp} = Arbor.Common.SafePath.resolve_real(tmp)
    {:ok, repo_scope} = Arbor.Common.SafePath.resolve_real(repo_scope)
    {:ok, worktrees} = Arbor.Common.SafePath.resolve_real(worktrees)
    {:ok, repo} = Arbor.Common.SafePath.resolve_real(repo)

    Application.put_env(:arbor_orchestrator, :coding_pipeline_runner, CapturingRunner)
    Application.put_env(:arbor_orchestrator, :coding_plan_compiler, FakeCompiler)

    Application.put_env(
      :arbor_orchestrator,
      :coding_pipeline_logs_root,
      Path.join(tmp, "artifacts")
    )

    Application.put_env(:arbor_orchestrator, :coding_repo_roots, [repo_scope])
    Application.put_env(:arbor_orchestrator, :coding_worktree_roots, [worktrees])
    Application.put_env(:arbor_orchestrator, :security_module, FakeSecurity)
    Application.put_env(:arbor_orchestrator, :coding_authority_provider, FakeSecurity)
    Application.put_env(:arbor_orchestrator, :security_available_override, true)
    Application.put_env(:arbor_orchestrator, :pipeline_status_module, PipelineStatusETS)

    Application.put_env(
      :arbor_orchestrator,
      :coding_readiness_observer_module,
      ReadinessObservers
    )

    Application.put_env(:arbor_orchestrator, :coding_readiness_security_module, FakeSecurity)

    graph_path = Arbor.Orchestrator.Config.coding_pipeline_path()

    if is_binary(graph_path) and not File.exists?(graph_path) do
      fallback = Path.join(:code.priv_dir(:arbor_orchestrator), "pipelines/coding-change-v1.dot")
      Application.put_env(:arbor_orchestrator, :coding_pipeline_path, fallback)
    end

    Application.put_env(
      :arbor_agent,
      :task_executors,
      %{"coding_change" => CodingTaskExecutor}
    )

    PipelineStatusETS.ensure!()
    TrackingSecurity.ensure!()
    TaskControlRecoveryMemory.reset!()

    on_exit(fn ->
      restore(:arbor_orchestrator, :coding_pipeline_runner, originals.runner)
      restore(:arbor_orchestrator, :coding_plan_compiler, originals.compiler)
      restore(:arbor_orchestrator, :coding_pipeline_logs_root, originals.logs)
      restore(:arbor_orchestrator, :coding_repo_roots, originals.repos)
      restore(:arbor_orchestrator, :coding_worktree_roots, originals.worktrees)
      restore(:arbor_orchestrator, :security_module, originals.security)
      restore(:arbor_orchestrator, :coding_authority_provider, originals.authority_provider)
      restore(:arbor_orchestrator, :security_available_override, originals.available)
      restore(:arbor_orchestrator, :pipeline_status_module, originals.status)
      restore(:arbor_orchestrator, :coding_pipeline_path, originals.path)

      restore(
        :arbor_orchestrator,
        :coding_readiness_observer_module,
        originals.readiness_observer
      )

      restore(
        :arbor_orchestrator,
        :coding_readiness_security_module,
        originals.readiness_security
      )

      restore(:arbor_agent, :task_executors, originals.executors)
      File.rm_rf(tmp)
    end)

    suffix = System.unique_integer([:positive, :monotonic])

    {:ok,
     repo: repo,
     tmp: tmp,
     agent: "agent_g3b_taskstore_#{suffix}",
     caller: "caller_g3b_taskstore_#{suffix}",
     task_id: "task_g3b_taskstore_#{suffix}"}
  end

  test "TaskStore restart recovers a real CodingTaskExecutor terminal and finalizes", %{
    repo: repo,
    agent: agent,
    caller: caller,
    task_id: task_id
  } do
    context = %{"task_id" => task_id, "caller_id" => caller}

    task = %{
      "kind" => "coding_change",
      "task" => "add a feature",
      "repo_path" => repo,
      "acp_agent" => "codex"
    }

    assert {:ok, original} = CodingTaskExecutor.run(agent, task, context)
    assert original["status"] == "change_committed"
    root = task_root(task_id)
    {:ok, binding} = ArtifactStore.read_run_binding(root)

    PipelineStatusETS.put_record(task_id, %{
      run_id: task_id,
      execution_principal: agent,
      graph_hash: binding["graph_hash"],
      status: :interrupted
    })

    {:ok, marker} =
      TaskControlLease.marker_new(task_id, DateTime.utc_now(), %{
        agent_id: agent,
        executor_kind: "coding_change",
        control_principal_id: caller,
        cleanup: %{"caller_id" => caller, "principal_id" => agent}
      })

    assert {:ok, _} =
             TaskControlRecoveryMemory.buffered_store_acknowledged_put(
               :arbor_agent_task_control_recovery,
               task_id,
               marker
             )

    for kind <- TaskControlLease.grant_order() do
      {:ok, spec} = TaskControlLease.grant_spec(kind, caller, task_id, DateTime.utc_now())
      assert {:ok, _} = TrackingSecurity.grant(spec)
    end

    supervisor = start_supervised!({Task.Supervisor, name: unique(:sup)})

    store =
      start_supervised!(
        {TaskStore,
         name: unique(:store),
         task_supervisor: supervisor,
         cleanup_supervisor: supervisor,
         executor_finalization_timeout_ms: 10_000,
         recovery_force_ready: false,
         task_control_recovery_facade: TaskControlRecoveryMemory,
         task_control_security_module: TrackingSecurity,
         runner: CodingTaskExecutor},
        id: unique(:store_id)
      )

    assert wait_until(fn -> TaskStore.recovery_ready?(name: store) end)

    unless wait_until(
             fn ->
               match?({:ok, %{state: :done}}, TaskStore.status(task_id, name: store))
             end,
             1_000
           ) do
      store_state = :sys.get_state(store)
      recovery_pid = get_in(store_state, [:tasks, task_id, :pid])
      finalization_error = get_in(store_state, [:tasks, task_id, :error])
      stack = if is_pid(recovery_pid), do: Process.info(recovery_pid, :current_stacktrace)

      flunk(
        "timeout waiting for recovered terminal; " <>
          "status=#{inspect(TaskStore.status(task_id, name: store))}; " <>
          "result=#{inspect(TaskStore.result(task_id, name: store))}; " <>
          "finalization_error=#{inspect(finalization_error)}; " <>
          "recovery_stack=#{inspect(stack)}"
      )
    end

    assert {:ok, completed} = TaskStore.result(task_id, name: store)
    assert completed.result_type == :coding_change
    recovered = completed.raw
    assert recovered["status"] == "change_committed"
    assert is_map(recovered["verification_report"])
    assert recovered["artifacts"]["graph_hash"] == original["artifacts"]["graph_hash"]
    assert is_map(recovered["artifacts"]["task_evidence"])

    {:ok, task_read_uri} = TaskControlLease.uri(:task_read, task_id)
    {:ok, task_adopt_uri} = TaskControlLease.uri(:task_adopt, task_id)

    assert wait_until(fn ->
             task_id
             |> TrackingSecurity.caps_for()
             |> Enum.map(& &1.resource_uri)
             |> MapSet.new() == MapSet.new([task_read_uri, task_adopt_uri])
           end)

    refute task_id in TrackingSecurity.revokes_by_task()

    assert {:ok, _marker} =
             TaskControlRecoveryMemory.buffered_store_authoritative_get(
               :arbor_agent_task_control_recovery,
               task_id
             )
  end

  test "TaskStore A-to-B restart keeps settled change_committed artifacts byte-identical", %{
    repo: repo,
    agent: agent,
    caller: caller
  } do
    previous_executors = Application.get_env(:arbor_agent, :task_executors)

    Application.put_env(:arbor_agent, :task_executors, %{
      "coding_change" => AuthenticExecutor
    })

    Application.put_env(:arbor_orchestrator, :g3b_runner_hold, self())

    on_exit(fn ->
      restore(:arbor_agent, :task_executors, previous_executors)
      Application.delete_env(:arbor_orchestrator, :g3b_runner_hold)
    end)

    supervisor = start_supervised!({Task.Supervisor, name: unique(:sup_ab)})
    store_a = start_recovery_store(supervisor, :store_a, true)

    {task_id, control} =
      complete_settled_coding_task(store_a, agent, caller, repo)

    root = task_root(task_id)
    terminal_path = Path.join(root, "coding-task-terminal.json")
    evidence_path = Path.join(root, "coding-terminal-evidence.json")
    terminal_bytes = File.read!(terminal_path)
    evidence_bytes = File.read!(evidence_path)
    terminal_sha = sha256(terminal_bytes)
    evidence_sha = sha256(evidence_bytes)

    archived = Jason.decode!(terminal_bytes)
    assert archived["terminal_envelope"]["outcome"]["code"] == "change_committed"
    assert archived["controls"] != []
    assert hd(archived["controls"])["control_id"] == control["control_id"]
    assert hd(archived["controls"])["status"] == "delivered"

    {:ok, task_read_uri} = TaskControlLease.uri(:task_read, task_id)
    {:ok, task_adopt_uri} = TaskControlLease.uri(:task_adopt, task_id)

    assert wait_until(fn ->
             task_id
             |> TrackingSecurity.caps_for()
             |> Enum.map(& &1.resource_uri)
             |> MapSet.new() == MapSet.new([task_read_uri, task_adopt_uri])
           end)

    true = Process.exit(store_a, :kill)
    Process.sleep(30)

    store_b = start_recovery_store(supervisor, :store_b, false)

    unless wait_until(fn -> TaskStore.recovery_ready?(name: store_b) end, 1_000) do
      flunk("store B never became recovery-ready")
    end

    assert wait_for_done(store_b, task_id)

    assert {:ok, %{state: :done}} = TaskStore.status(task_id, name: store_b)
    assert {:ok, completed} = TaskStore.result(task_id, name: store_b)
    assert completed.result_type == :coding_change
    assert completed.raw["status"] == "change_committed"
    refute get_in(completed.raw, ["outcome", "code"]) == "task_finalization_failed"

    assert File.read!(terminal_path) == terminal_bytes
    assert File.read!(evidence_path) == evidence_bytes
    assert sha256(File.read!(terminal_path)) == terminal_sha
    assert sha256(File.read!(evidence_path)) == evidence_sha

    assert wait_until(fn ->
             task_id
             |> TrackingSecurity.caps_for()
             |> Enum.map(& &1.resource_uri)
             |> MapSet.new() == MapSet.new([task_read_uri, task_adopt_uri])
           end)

    refute task_id in TrackingSecurity.revokes_by_task()

    assert {:ok, _marker} =
             TaskControlRecoveryMemory.buffered_store_authoritative_get(
               :arbor_agent_task_control_recovery,
               task_id
             )
  end

  test "security regression: sparse historical terminal rehydrates after coding graph upgrade",
       %{
         repo: repo,
         agent: agent,
         caller: caller,
         tmp: tmp
       } do
    previous_executors = Application.get_env(:arbor_agent, :task_executors)

    Application.put_env(:arbor_agent, :task_executors, %{
      "coding_change" => AuthenticExecutor
    })

    Application.put_env(:arbor_orchestrator, :g3b_runner_hold, self())

    on_exit(fn ->
      restore(:arbor_agent, :task_executors, previous_executors)
      Application.delete_env(:arbor_orchestrator, :g3b_runner_hold)
    end)

    supervisor = start_supervised!({Task.Supervisor, name: unique(:sup_graph_ab)})
    store_a = start_recovery_store(supervisor, :store_graph_a, true)

    {task_id, control} =
      complete_settled_coding_task(store_a, agent, caller, repo)

    root = task_root(task_id)
    terminal_path = Path.join(root, "coding-task-terminal.json")
    evidence_path = Path.join(root, "coding-terminal-evidence.json")
    evidence_bytes = File.read!(evidence_path)
    evidence_sha = sha256(evidence_bytes)

    archived = terminal_path |> File.read!() |> Jason.decode!()
    assert archived["terminal_envelope"]["outcome"]["code"] == "change_committed"
    assert archived["controls"] != []
    assert hd(archived["controls"])["control_id"] == control["control_id"]
    assert hd(archived["controls"])["status"] == "delivered"

    archived_result = get_in(archived, ["terminal_envelope", "evidence", "result"])
    assert archived_result["status"] == "change_committed"
    assert archived_result["canonical_status"] == "change_committed"
    assert archived_result["outcome"] == archived["terminal_envelope"]["outcome"]

    historical_result =
      Map.drop(archived_result, ["status", "outcome", "validation", "verification_report"])

    historical_archive =
      put_in(archived, ["terminal_envelope", "evidence", "result"], historical_result)

    {:ok, canonical_archive} = CodingRunRecoveryCore.canonical_json(historical_archive)
    terminal_bytes = Jason.encode!(canonical_archive, pretty: true)
    File.rm!(terminal_path)
    File.write!(terminal_path, terminal_bytes)
    File.chmod!(terminal_path, 0o600)
    terminal_sha = sha256(terminal_bytes)

    {:ok, original} = TaskStore.result(task_id, name: store_a)
    assert original.result_type == :coding_change
    assert original.raw["status"] == "change_committed"
    refute get_in(original.raw, ["outcome", "code"]) == "task_finalization_failed"

    historical_raw =
      Map.drop(original.raw, ["status", "outcome", "validation", "verification_report"])

    refute Map.has_key?(historical_raw, "status")
    refute Map.has_key?(historical_raw, "outcome")
    refute Map.has_key?(historical_raw, "validation")
    refute Map.has_key?(historical_raw, "verification_report")
    assert historical_raw["canonical_status"] == "change_committed"

    {:ok, task_read_uri} = TaskControlLease.uri(:task_read, task_id)
    {:ok, task_adopt_uri} = TaskControlLease.uri(:task_adopt, task_id)

    assert wait_until(fn ->
             task_id
             |> TrackingSecurity.caps_for()
             |> Enum.map(& &1.resource_uri)
             |> MapSet.new() == MapSet.new([task_read_uri, task_adopt_uri])
           end)

    assert {:ok, _marker} =
             TaskControlRecoveryMemory.buffered_store_authoritative_get(
               :arbor_agent_task_control_recovery,
               task_id
             )

    install_diverging_coding_graph!(tmp, root)

    true = Process.exit(store_a, :kill)
    Process.sleep(30)

    store_b = start_recovery_store(supervisor, :store_graph_b, false)

    unless wait_until(fn -> TaskStore.recovery_ready?(name: store_b) end, 1_000) do
      flunk("graph-upgrade store B never became recovery-ready")
    end

    assert wait_for_done(store_b, task_id)

    assert {:ok, %{state: :done}} = TaskStore.status(task_id, name: store_b)
    assert {:ok, completed} = TaskStore.result(task_id, name: store_b)
    assert completed.result_type == :coding_change

    expected_completed_raw =
      historical_raw
      |> Map.put("status", historical_raw["canonical_status"])
      |> Map.put("outcome", archived["terminal_envelope"]["outcome"])

    assert completed.raw === expected_completed_raw
    refute get_in(completed.raw, ["outcome", "code"]) == "task_finalization_failed"

    assert File.read!(terminal_path) == terminal_bytes
    assert File.read!(evidence_path) == evidence_bytes
    assert sha256(File.read!(terminal_path)) == terminal_sha
    assert sha256(File.read!(evidence_path)) == evidence_sha

    recovered_archive = Jason.decode!(File.read!(terminal_path))
    assert hd(recovered_archive["controls"])["control_id"] == control["control_id"]
    assert hd(recovered_archive["controls"])["status"] == "delivered"

    assert wait_until(fn ->
             task_id
             |> TrackingSecurity.caps_for()
             |> Enum.map(& &1.resource_uri)
             |> MapSet.new() == MapSet.new([task_read_uri, task_adopt_uri])
           end)

    refute task_id in TrackingSecurity.revokes_by_task()

    assert {:ok, _marker} =
             TaskControlRecoveryMemory.buffered_store_authoritative_get(
               :arbor_agent_task_control_recovery,
               task_id
             )
  end

  test "security regression: interrupted coding recovery still requires current graph after upgrade",
       %{
         repo: repo,
         agent: agent,
         caller: caller,
         tmp: tmp
       } do
    previous_executors = Application.get_env(:arbor_agent, :task_executors)

    Application.put_env(:arbor_agent, :task_executors, %{
      "coding_change" => AuthenticExecutor
    })

    Application.put_env(:arbor_orchestrator, :g3b_runner_hold, self())

    on_exit(fn ->
      restore(:arbor_agent, :task_executors, previous_executors)
      Application.delete_env(:arbor_orchestrator, :g3b_runner_hold)
    end)

    supervisor = start_supervised!({Task.Supervisor, name: unique(:sup_graph_int)})
    store_a = start_recovery_store(supervisor, :store_graph_int_a, true)

    {task_id, runner_pid} =
      start_held_coding_task(store_a, agent, caller, repo)

    root = task_root(task_id)
    terminal_path = Path.join(root, "coding-task-terminal.json")
    refute File.exists?(terminal_path)

    {:ok, binding} = ArtifactStore.read_run_binding(root)

    PipelineStatusETS.put_record(task_id, %{
      run_id: task_id,
      execution_principal: agent,
      graph_hash: binding["graph_hash"],
      status: :interrupted
    })

    assert {:ok, _marker} =
             TaskControlRecoveryMemory.buffered_store_authoritative_get(
               :arbor_agent_task_control_recovery,
               task_id
             )

    true = Process.exit(store_a, :kill)
    true = Process.exit(runner_pid, :kill)
    Process.sleep(30)
    refute File.exists?(terminal_path)

    install_diverging_coding_graph!(tmp, root)

    store_b = start_recovery_store(supervisor, :store_graph_int_b, false)

    unless wait_until(fn -> TaskStore.recovery_ready?(name: store_b) end, 1_000) do
      flunk("interrupted graph-upgrade store B never became recovery-ready")
    end

    unless wait_until(
             fn ->
               case TaskStore.status(task_id, name: store_b) do
                 {:ok, %{state: state}} when state in [:failed, :cancelled] -> true
                 {:ok, %{state: :done}} -> true
                 _other -> false
               end
             end,
             1_000
           ) do
      flunk(
        "timeout waiting for fail-closed interrupted recovery; " <>
          "status=#{inspect(TaskStore.status(task_id, name: store_b))}; " <>
          "result=#{inspect(TaskStore.result(task_id, name: store_b))}"
      )
    end

    assert {:ok, %{state: state}} = TaskStore.status(task_id, name: store_b)
    refute state == :done

    case TaskStore.result(task_id, name: store_b) do
      {:ok, completed} ->
        refute_settled_change_committed(completed)
        refute_forged_success_finalization(completed)

      {:error, _reason} ->
        :ok
    end

    if File.exists?(terminal_path) do
      body = Jason.decode!(File.read!(terminal_path))
      refute get_in(body, ["terminal_envelope", "outcome", "code"]) == "change_committed"
      refute get_in(body, ["terminal_envelope", "terminal_state"]) == "done"
    end
  end

  test "identity-mismatched first-writer task terminal fails closed across TaskStore restart", %{
    repo: repo,
    agent: agent,
    caller: caller
  } do
    previous_executors = Application.get_env(:arbor_agent, :task_executors)

    Application.put_env(:arbor_agent, :task_executors, %{
      "coding_change" => AuthenticExecutor
    })

    Application.put_env(:arbor_orchestrator, :g3b_runner_hold, self())

    on_exit(fn ->
      restore(:arbor_agent, :task_executors, previous_executors)
      Application.delete_env(:arbor_orchestrator, :g3b_runner_hold)
    end)

    supervisor = start_supervised!({Task.Supervisor, name: unique(:sup_tamper)})
    store_a = start_recovery_store(supervisor, :store_tamper_a, true)

    {task_id, _control} =
      complete_settled_coding_task(store_a, agent, caller, repo)

    root = task_root(task_id)
    terminal_path = Path.join(root, "coding-task-terminal.json")
    evidence_path = Path.join(root, "coding-terminal-evidence.json")
    terminal_bytes = File.read!(terminal_path)
    evidence_bytes = File.read!(evidence_path)

    {:ok, body} = ArtifactStore.read_task_terminal(root, task_id)
    tampered = Map.put(body, "task_id", "task_identity_mismatch")
    File.rm!(terminal_path)
    File.write!(terminal_path, Jason.encode!(tampered))
    File.chmod!(terminal_path, 0o600)

    true = Process.exit(store_a, :kill)
    Process.sleep(30)

    store_b = start_recovery_store(supervisor, :store_tamper_b, false)

    unless wait_until(fn -> TaskStore.recovery_ready?(name: store_b) end, 1_000) do
      flunk("tamper store B never became recovery-ready")
    end

    unless wait_until(
             fn ->
               case TaskStore.status(task_id, name: store_b) do
                 {:ok, %{state: state}} when state in [:failed, :cancelled] -> true
                 {:ok, %{state: :done}} -> true
                 _other -> false
               end
             end,
             1_000
           ) do
      flunk(
        "timeout waiting for fail-closed recovery; " <>
          "status=#{inspect(TaskStore.status(task_id, name: store_b))}; " <>
          "result=#{inspect(TaskStore.result(task_id, name: store_b))}"
      )
    end

    assert {:ok, %{state: state}} = TaskStore.status(task_id, name: store_b)
    refute state == :done

    case TaskStore.result(task_id, name: store_b) do
      {:ok, completed} ->
        refute_settled_change_committed(completed)

      {:error, _reason} ->
        :ok
    end

    refute File.read!(terminal_path) == terminal_bytes
    assert File.read!(evidence_path) == evidence_bytes
  end

  test "tampered first-writer coding-terminal-evidence fails closed across TaskStore restart", %{
    repo: repo,
    agent: agent,
    caller: caller
  } do
    previous_executors = Application.get_env(:arbor_agent, :task_executors)

    Application.put_env(:arbor_agent, :task_executors, %{
      "coding_change" => AuthenticExecutor
    })

    Application.put_env(:arbor_orchestrator, :g3b_runner_hold, self())

    on_exit(fn ->
      restore(:arbor_agent, :task_executors, previous_executors)
      Application.delete_env(:arbor_orchestrator, :g3b_runner_hold)
    end)

    supervisor = start_supervised!({Task.Supervisor, name: unique(:sup_ev_tamper)})
    store_a = start_recovery_store(supervisor, :store_ev_tamper_a, true)

    {task_id, _control} =
      complete_settled_coding_task(store_a, agent, caller, repo)

    root = task_root(task_id)
    terminal_path = Path.join(root, "coding-task-terminal.json")
    evidence_path = Path.join(root, "coding-terminal-evidence.json")
    terminal_bytes = File.read!(terminal_path)
    File.rm!(evidence_path)
    File.write!(evidence_path, "{not-json")
    File.chmod!(evidence_path, 0o600)

    true = Process.exit(store_a, :kill)
    Process.sleep(30)

    store_b = start_recovery_store(supervisor, :store_ev_tamper_b, false)

    unless wait_until(fn -> TaskStore.recovery_ready?(name: store_b) end, 1_000) do
      flunk("evidence-tamper store B never became recovery-ready")
    end

    unless wait_until(
             fn ->
               case TaskStore.status(task_id, name: store_b) do
                 {:ok, %{state: state}} when state in [:failed, :cancelled] -> true
                 {:ok, %{state: :done}} -> true
                 _other -> false
               end
             end,
             1_000
           ) do
      flunk(
        "timeout waiting for evidence tamper fail-closed recovery; " <>
          "status=#{inspect(TaskStore.status(task_id, name: store_b))}; " <>
          "result=#{inspect(TaskStore.result(task_id, name: store_b))}"
      )
    end

    assert {:ok, %{state: state}} = TaskStore.status(task_id, name: store_b)
    refute state == :done

    case TaskStore.result(task_id, name: store_b) do
      {:ok, completed} ->
        refute_settled_change_committed(completed)

      {:error, _reason} ->
        :ok
    end

    assert File.read!(terminal_path) == terminal_bytes
    assert File.read!(evidence_path) == "{not-json"
  end

  defp complete_settled_coding_task(store, agent, caller, repo) do
    {task_id, runner_pid} = start_held_coding_task(store, agent, caller, repo)

    assert {:ok, control} =
             TaskStore.steer(task_id, "apply the correction",
               name: store,
               sender_id: caller
             )

    assert control["status"] == "delivered"

    send(runner_pid, :g3b_runner_release)
    assert wait_for_done(store, task_id)

    root = task_root(task_id)
    {:ok, binding} = ArtifactStore.read_run_binding(root)

    PipelineStatusETS.put_record(task_id, %{
      run_id: task_id,
      execution_principal: agent,
      graph_hash: binding["graph_hash"],
      status: :completed
    })

    {task_id, control}
  end

  defp start_held_coding_task(store, agent, caller, repo) do
    task = %{
      "kind" => "coding_change",
      "task" => "add a feature",
      "repo_path" => repo,
      "acp_agent" => "codex"
    }

    assert {:ok, %{task_id: task_id, reservation_token: token}} =
             TaskStore.reserve(agent, name: store)

    assert :ok =
             TaskStore.commit_recovery_marker(task_id, token,
               name: store,
               agent_id: agent,
               executor_kind: "coding_change",
               control_principal_id: caller,
               cleanup: %{"caller_id" => caller, "principal_id" => agent}
             )

    lease = grant_full_lease(caller, task_id)

    assert {:ok, ^task_id} =
             TaskStore.activate(agent, task, task_id, token,
               name: store,
               task_control_lease: lease,
               caller_id: caller
             )

    # The test deadline covers setup until the runner reaches this fixture hold.
    runner_pid =
      receive do
        {:g3b_runner_waiting, pid} -> pid
      end

    assert wait_until(fn ->
             match?({:ok, %{state: :running}}, TaskStore.status(task_id, name: store))
           end)

    {task_id, runner_pid}
  end

  defp install_diverging_coding_graph!(tmp, root) do
    {:ok, binding} = ArtifactStore.read_run_binding(root)
    original_graph_hash = binding["graph_hash"]
    assert is_binary(original_graph_hash)

    plan_path = Path.join(root, "coding-plan.json")
    archived_plan = Jason.decode!(File.read!(plan_path))

    source = Arbor.Orchestrator.Config.coding_pipeline_path()
    original = File.read!(source)
    upgraded_path = Path.join(tmp, "coding-change-upgraded.dot")

    upgraded =
      String.replace(
        original,
        ~s(label="Coding Change v1"),
        ~s(label="Coding Change v1 upgrade"),
        global: false
      )

    refute upgraded == original
    File.write!(upgraded_path, upgraded)
    File.chmod!(upgraded_path, 0o600)
    Application.put_env(:arbor_orchestrator, :coding_pipeline_path, upgraded_path)

    {:ok, _canonical, live} =
      Arbor.Orchestrator.CodingPlan.Readiness.prepare(archived_plan,
        template_path: upgraded_path
      )

    assert live.graph_hash != original_graph_hash
    upgraded_path
  end

  defp grant_full_lease(caller, task_id) do
    ids =
      Map.new(TaskControlLease.grant_order(), fn kind ->
        {:ok, spec} = TaskControlLease.grant_spec(kind, caller, task_id, DateTime.utc_now())
        {:ok, record} = TrackingSecurity.grant(spec)
        {kind, record.id}
      end)

    {:ok, lease} = TaskControlLease.new(task_id, ids)
    lease
  end

  defp start_recovery_store(supervisor, prefix, force_ready?) do
    name = unique(prefix)

    store =
      start_supervised!(
        {TaskStore,
         name: name,
         task_supervisor: supervisor,
         cleanup_supervisor: supervisor,
         executor_finalization_timeout_ms: 10_000,
         recovery_force_ready: force_ready?,
         task_control_recovery_facade: TaskControlRecoveryMemory,
         task_control_security_module: TrackingSecurity},
        id: name
      )

    if force_ready? do
      true = TaskStore.recovery_ready?(name: store)
    end

    store
  end

  defp wait_for_done(store, task_id) do
    unless wait_until(fn -> settled_status?(store, task_id) end, 1_000) do
      flunk(
        "timeout waiting for settled terminal; " <>
          "status=#{inspect(TaskStore.status(task_id, name: store))}; " <>
          "result=#{inspect(TaskStore.result(task_id, name: store))}"
      )
    end

    true
  end

  defp settled_status?(store, task_id) do
    match?({:ok, %{state: :done}}, TaskStore.status(task_id, name: store))
  catch
    # The fixture's finalizer can occupy the store beyond a single status call.
    :exit, {:timeout, {GenServer, :call, [^store, {:status, ^task_id}, _timeout]}} -> false
  end

  defp refute_forged_success_finalization(result) when is_map(result) do
    payload =
      cond do
        is_map_key(result, :raw) -> Map.get(result, :raw)
        is_map_key(result, "raw") -> Map.get(result, "raw")
        true -> result
      end

    payload = if is_map(payload), do: payload, else: %{}
    code = get_in(payload, ["outcome", "code"]) || get_in(result, ["outcome", "code"])
    evidence_status = get_in(payload, ["evidence", "result", "status"])

    refute(code == "task_finalization_failed" and evidence_status == "change_committed")
    refute code == "change_committed"
  end

  defp refute_settled_change_committed(result) when is_map(result) do
    payload =
      cond do
        is_map_key(result, :raw) -> Map.get(result, :raw)
        is_map_key(result, "raw") -> Map.get(result, "raw")
        true -> result
      end

    payload = if is_map(payload), do: payload, else: %{}

    refute Map.get(payload, "status") == "change_committed"
    refute get_in(payload, ["outcome", "code"]) == "change_committed"
  end

  defp sha256(bytes) when is_binary(bytes),
    do: :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)

  defp task_root(task_id) do
    base = Application.fetch_env!(:arbor_orchestrator, :coding_pipeline_logs_root)
    digest = :crypto.hash(:sha256, task_id) |> Base.encode16(case: :lower)
    Path.join(base, "task-" <> digest)
  end

  defp unique(prefix), do: :"#{prefix}_#{System.unique_integer([:positive])}"

  defp wait_until(fun, attempts \\ 100) do
    cond do
      fun.() ->
        true

      attempts <= 0 ->
        false

      true ->
        Process.sleep(20)
        wait_until(fun, attempts - 1)
    end
  end

  defp restore(app, key, nil), do: Application.delete_env(app, key)
  defp restore(app, key, value), do: Application.put_env(app, key, value)
end
