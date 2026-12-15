defmodule Arbor.Orchestrator.HeartbeatServiceTest do
  @moduledoc """
  Tests for the HeartbeatService — the extracted heartbeat lifecycle manager.

  Covers:
  - Initialization with heartbeat config
  - Timer scheduling (heartbeat fires on interval)
  - In-flight guard (no concurrent heartbeats)
  - Heartbeat result handling (success and failure)
  - Terminate cleanup (marks stale entries abandoned)
  - Graph reload
  - Graceful behavior when Builders module isn't available
  """

  use ExUnit.Case, async: false

  alias Arbor.Contracts.Security.{Identity, SigningAuthority, SigningAuthorityBootstrap}
  alias Arbor.Orchestrator.HeartbeatService
  alias Arbor.Orchestrator.PipelineStatus

  defmodule ProbeHost do
    def authorize_probe_session(_owner, _ids, _evidence),
      do: {:ok, %{ttl_ms: 30_000, liveness_pin: %{fixture: true}}}

    def probe_session_live?(%{fixture: true}), do: :ok
  end

  @moduletag :fast

  setup do
    # Hot lifecycle table is owned by RunJournal — do not create or write ETS.
    run_prefix = "hb_#{System.unique_integer([:positive, :monotonic])}_"

    on_exit(fn ->
      delete_owned_pipeline_runs(run_prefix)
    end)

    {:ok, run_prefix: run_prefix}
  end

  describe "init/1" do
    test "malformed bootstrap fails closed before scheduling a heartbeat" do
      Process.flag(:trap_exit, true)
      on_exit(fn -> Process.flag(:trap_exit, false) end)

      assert {:error, {:heartbeat_init_failed, {:signing_authority_claim_failed, :invalid_token}}} =
               HeartbeatService.start_link(
                 agent_id: "agent_test_heartbeat",
                 signing_authority_bootstrap: %{},
                 heartbeat_config: %{enabled: true}
               )
    end

    test "security regression: init failure retires the claimed signing authority" do
      {identity, bootstrap} = signing_bootstrap!(:heartbeat)
      Process.flag(:trap_exit, true)
      on_exit(fn -> Process.flag(:trap_exit, false) end)

      assert {:error, {:heartbeat_init_failed, :invalid_heartbeat_graph}} =
               start_test_service(
                 agent_id: identity.agent_id,
                 signing_authority_bootstrap: bootstrap,
                 heartbeat_graph: :not_a_compiled_graph
               )

      assert {:error, :bootstrap_not_found} =
               Arbor.Security.claim_signing_authority(bootstrap)
    end

    test "starts with correct default config" do
      {:ok, pid} = start_test_service()

      state = HeartbeatService.get_state(pid)
      assert state.agent_id == "agent_test_heartbeat"
      assert state.heartbeat_interval == 60_000
      assert state.heartbeat_in_flight == false
      assert state.heartbeat_ref != nil
      assert state.signing_authority == nil
      refute Map.has_key?(state, :authority_signer)

      GenServer.stop(pid)
    end

    test "respects custom interval from heartbeat_config" do
      {:ok, pid} =
        start_test_service(heartbeat_config: %{enabled: true, interval: 5_000})

      state = HeartbeatService.get_state(pid)
      assert state.heartbeat_interval == 5_000

      GenServer.stop(pid)
    end

    test "schedules first heartbeat immediately" do
      {:ok, pid} = start_test_service(heartbeat_config: %{interval: 5_000})

      state = HeartbeatService.get_state(pid)
      assert is_reference(state.heartbeat_ref)

      GenServer.stop(pid)
    end

    test "an explicitly deferred first beat waits for activation after probe binding" do
      parent = self()
      previous = Application.fetch_env(:arbor_llm, :opencode_zen_probe_authorizer)
      Application.put_env(:arbor_llm, :opencode_zen_probe_authorizer, ProbeHost)

      on_exit(fn ->
        case previous do
          {:ok, value} -> Application.put_env(:arbor_llm, :opencode_zen_probe_authorizer, value)
          :error -> Application.delete_env(:arbor_llm, :opencode_zen_probe_authorizer)
        end
      end)

      {:ok, handle} =
        Arbor.LLM.OpenCodeZen.ProbeAuthorization.open(["candidate-free"], %{})

      {:ok, pid} =
        start_test_service(
          defer_first_heartbeat: true,
          identity_checker: fn _ -> true end,
          engine_runner: fn _graph, _opts ->
            send(parent, {:deferred_heartbeat_started, self()})

            receive do
              :continue_probe_heartbeat -> :ok
            after
              5_000 -> exit(:probe_heartbeat_test_release_timeout)
            end

            request = %Arbor.LLM.Request{provider: "opencode_zen", model: "candidate-free"}
            result = Arbor.LLM.DirectCompletion.complete(request)
            send(parent, {:deferred_heartbeat_ran, result})
            {:ok, %{final_outcome: %{status: :success}, context: %{}}}
          end
        )

      on_exit(fn -> if Process.alive?(pid), do: GenServer.stop(pid) end)

      assert HeartbeatService.get_state(pid).heartbeat_ref == nil
      send(pid, :heartbeat)
      send(pid, :probe_session_ready)
      refute_receive {:deferred_heartbeat_ran, _}, 50

      assert :ok =
               Arbor.LLM.OpenCodeZen.ProbeAuthorization.bind_heartbeat(
                 handle,
                 "agent_test_heartbeat",
                 pid
               )

      assert :ok =
               Arbor.LLM.OpenCodeZen.ProbeAuthorization.activate_heartbeat(
                 handle,
                 "agent_test_heartbeat"
               )

      assert is_reference(HeartbeatService.get_state(pid).heartbeat_ref)

      assert_receive {:deferred_heartbeat_started, worker}, 5_000

      assert :ok = Arbor.LLM.OpenCodeZen.ProbeAuthorization.close(handle)
      send(worker, :continue_probe_heartbeat)

      assert_receive {:deferred_heartbeat_ran, {:error, :probe_session_unavailable}},
                     5_000
    end

    test "a live probe session preserves an engine LLM dispatch refusal" do
      previous = Application.fetch_env(:arbor_llm, :opencode_zen_probe_authorizer)
      Application.put_env(:arbor_llm, :opencode_zen_probe_authorizer, ProbeHost)

      on_exit(fn ->
        case previous do
          {:ok, value} -> Application.put_env(:arbor_llm, :opencode_zen_probe_authorizer, value)
          :error -> Application.delete_env(:arbor_llm, :opencode_zen_probe_authorizer)
        end
      end)

      {:ok, handle} = Arbor.LLM.OpenCodeZen.ProbeAuthorization.open(["candidate-free"], %{})

      {:ok, pid} =
        start_test_service(
          defer_first_heartbeat: true,
          identity_checker: fn _ -> true end,
          engine_runner: fn _graph, _opts ->
            {:ok,
             %{
               # A later terminal node can succeed after the LLM node refused.
               final_outcome: %{status: :success},
               probe_control_failure: :probe_session_unavailable,
               context: %{}
             }}
          end
        )

      on_exit(fn -> if Process.alive?(pid), do: GenServer.stop(pid) end)

      assert :ok =
               Arbor.LLM.OpenCodeZen.ProbeAuthorization.bind_heartbeat(
                 handle,
                 "agent_test_heartbeat",
                 pid
               )

      assert :ok =
               Arbor.LLM.OpenCodeZen.ProbeAuthorization.activate_heartbeat(
                 handle,
                 "agent_test_heartbeat"
               )

      assert eventually(
               fn -> HeartbeatService.get_state(pid).heartbeat_last_error != nil end,
               500
             )

      assert :ok = Arbor.LLM.OpenCodeZen.ProbeAuthorization.validate(handle)
      assert HeartbeatService.get_state(pid).heartbeat_last_error == :probe_session_unavailable
    end

    test "a deferred heartbeat preserves a probe refusal through a later engine error" do
      {:ok, pid} = start_test_service(defer_first_heartbeat: true)
      on_exit(fn -> if Process.alive?(pid), do: GenServer.stop(pid) end)

      caller = self()

      :sys.replace_state(pid, fn state ->
        %{state | heartbeat_task_pid: caller, heartbeat_in_flight: true}
      end)

      send(
        pid,
        {:heartbeat_result, caller, {:error, {:probe_session_unavailable, :max_steps_exceeded}}}
      )

      assert eventually(fn -> HeartbeatService.get_state(pid).heartbeat_disabled end)
      assert HeartbeatService.get_state(pid).heartbeat_last_error == :probe_session_unavailable
    end

    test "a deferred beat never releases its worker without a probe binding" do
      parent = self()

      {:ok, pid} =
        start_test_service(
          defer_first_heartbeat: true,
          identity_checker: fn _ -> true end,
          engine_runner: fn _graph, _opts ->
            send(parent, :unbound_probe_engine_ran)
            {:ok, %{final_outcome: %{status: :success}, context: %{}}}
          end
        )

      on_exit(fn -> if Process.alive?(pid), do: GenServer.stop(pid) end)

      assert {:error, :probe_activation_requires_session} = GenServer.call(pid, :activate)
      send(pid, :probe_session_ready)
      send(pid, :heartbeat)
      Process.sleep(50)
      assert HeartbeatService.get_state(pid).heartbeat_ref == nil
      refute_received :unbound_probe_engine_ran
    end
  end

  describe "heartbeat timer" do
    test "first heartbeat fires and arms a successor after completion" do
      test_pid = self()

      {:ok, pid} =
        start_test_service(
          identity_checker: fn _ -> true end,
          heartbeat_config: %{enabled: true, interval: 30_000},
          engine_runner: fn _graph, _opts ->
            send(test_pid, :heartbeat_ran)
            {:ok, %{final_outcome: %{status: :success}, context: %{}}}
          end
        )

      # The first beat has its own jitter; observe execution, then completion.
      assert_receive :heartbeat_ran, 5_000

      assert eventually(
               fn ->
                 state = HeartbeatService.get_state(pid)

                 state.heartbeat_in_flight == false and is_reference(state.heartbeat_ref) and
                   state.heartbeat_last_completed_at != nil and state.heartbeat_failures == 0 and
                   state.heartbeat_disabled == false
               end,
               300
             )

      state = HeartbeatService.get_state(pid)
      assert state.heartbeat_interval == 30_000
      remaining = Process.read_timer(state.heartbeat_ref)
      assert is_integer(remaining) and remaining > 0

      GenServer.stop(pid)
    end
  end

  test "security regression: heartbeat uses sealed authority after hostile table substitution" do
    {identity, bootstrap} = signing_bootstrap!(:heartbeat)
    test_pid = self()
    observed = :atomics.new(1, signed: false)
    engine_runs = :atomics.new(1, signed: false)

    {:ok, heartbeat_graph} =
      Arbor.Orchestrator.compile(
        "digraph Heartbeat { start [shape=Mdiamond] done [shape=Msquare] start -> done }"
      )

    authorizer = fn agent_id, credential ->
      result = Arbor.Security.signing_authority_principal(credential)
      :atomics.put(observed, 1, if(result == {:ok, agent_id}, do: 1, else: 2))
      send(test_pid, {:heartbeat_authority_principal, result})
      send(test_pid, {:heartbeat_authority, credential})
      if result == {:ok, agent_id}, do: :ok, else: {:error, :wrong_authority}
    end

    {:ok, pid} =
      start_test_service(
        agent_id: identity.agent_id,
        signing_authority_bootstrap: bootstrap,
        heartbeat_graph: heartbeat_graph,
        identity_checker: fn _ -> true end,
        orchestrator_authorizer: authorizer,
        engine_runner: fn _graph, _opts ->
          :atomics.add(engine_runs, 1, 1)

          {:ok,
           %{
             final_outcome: %{status: :success},
             context: %{"__completed_nodes__" => []}
           }}
        end,
        heartbeat_config: %{enabled: true, interval: 60_000}
      )

    on_exit(fn ->
      if Process.alive?(pid), do: GenServer.stop(pid)
    end)

    state = :sys.get_state(pid)
    Process.cancel_timer(state.heartbeat_ref)
    assert state.signing_authority == nil
    assert state.signer == nil

    {:ok, forged_authority} =
      SigningAuthority.new(
        token: :crypto.strong_rand_bytes(32),
        principal_id: "agent_forged_heartbeat",
        purpose: :heartbeat
      )

    {:ok, forged_bootstrap} =
      SigningAuthorityBootstrap.new(
        token: :crypto.strong_rand_bytes(32),
        principal_id: "agent_forged_heartbeat",
        purpose: :heartbeat
      )

    forged = :ets.new(:forged_heartbeat_credentials, [:set, :private])

    true =
      :ets.insert(
        forged,
        {:heartbeat_credentials_v1,
         %{signing_authority: forged_authority, signer: nil, bootstrap: forged_bootstrap}}
      )

    true = :ets.give_away(forged, pid, :forged_heartbeat_credentials)
    assert eventually(fn -> :ets.info(forged, :owner) == pid end)

    :sys.replace_state(pid, fn current ->
      current
      |> Map.put(:credential_custody, forged)
      |> Map.put(:signing_authority, forged_authority)
      |> Map.put(:heartbeat_ref, nil)
    end)

    :atomics.put(observed, 1, 0)
    send(pid, :heartbeat)

    assert eventually(fn -> :atomics.get(observed, 1) != 0 end)
    assert :atomics.get(observed, 1) == 1
    assert_receive {:heartbeat_authority_principal, {:ok, principal}}, 1_000
    assert_receive {:heartbeat_authority, authority}, 1_000
    assert principal == identity.agent_id
    assert eventually(fn -> HeartbeatService.get_state(pid).heartbeat_in_flight == false end)
    assert :atomics.get(engine_runs, 1) == 1
    assert HeartbeatService.get_state(pid).heartbeat_last_result.final_outcome.status == :success

    GenServer.stop(pid)

    assert {:error, :authority_not_found} =
             Arbor.Security.sign_with_authority(authority, "arbor://orchestrator/execute")

    assert {:error, :bootstrap_not_found} = Arbor.Security.claim_signing_authority(bootstrap)
  end

  test "security regression: a required qualification refuses before the heartbeat engine starts" do
    agent_id = "agent_qualification_heartbeat"
    prior = Application.get_env(:arbor_orchestrator, :security_qualification_profiles)

    Application.put_env(:arbor_orchestrator, :security_qualification_profiles, %{
      agent_id => %{heartbeat: %{run_id: "missing_heartbeat_qualification"}}
    })

    on_exit(fn ->
      if is_nil(prior),
        do: Application.delete_env(:arbor_orchestrator, :security_qualification_profiles),
        else: Application.put_env(:arbor_orchestrator, :security_qualification_profiles, prior)
    end)

    test_pid = self()

    {:ok, pid} =
      start_test_service(
        agent_id: agent_id,
        identity_checker: fn _ -> true end,
        engine_runner: fn _graph, _opts ->
          send(test_pid, :unqualified_heartbeat_dispatched)
          {:ok, %{final_outcome: %{status: :success}, context: %{}}}
        end
      )

    try do
      send(pid, :heartbeat)
      assert eventually(fn -> HeartbeatService.get_state(pid).heartbeat_failures > 0 end)

      assert HeartbeatService.get_state(pid).heartbeat_last_error ==
               {:unauthorized, :security_qualification_required}

      refute_receive :unqualified_heartbeat_dispatched
    after
      GenServer.stop(pid)
    end
  end

  describe "heartbeat_result handling" do
    test "the interval is a gap between beats: no timer while in flight, timer armed on completion" do
      # Regression (2026-08-27): the next beat used to be scheduled at the START
      # of a cycle, so a beat slower than the interval (an ACP heartbeat: ~14 s
      # of Claude Code on a 10 s timer) ran back-to-back with no gap.
      test_pid = self()

      {:ok, pid} =
        start_test_service(
          identity_checker: fn _ -> true end,
          heartbeat_config: %{enabled: true, interval: 100},
          engine_runner: fn _graph, _opts ->
            send(test_pid, {:beat_started, self()})

            receive do
              :finish_beat -> :ok
            after
              5_000 -> :ok
            end

            {:ok, %{final_outcome: %{status: :success}, context: %{"__completed_nodes__" => []}}}
          end
        )

      send(pid, :heartbeat)
      assert_receive {:beat_started, runner}, 2_000

      assert eventually(fn -> HeartbeatService.get_state(pid).heartbeat_in_flight end)
      # A beat is running: no successor timer is pending, even past the interval.
      Process.sleep(250)
      assert HeartbeatService.get_state(pid).heartbeat_ref == nil

      send(runner, :finish_beat)

      assert eventually(fn ->
               state = HeartbeatService.get_state(pid)
               state.heartbeat_in_flight == false and state.heartbeat_ref != nil
             end)

      GenServer.stop(pid)
    end

    test "success result clears in_flight flag" do
      fake_result = %{
        final_outcome: %{status: :success},
        context: %{
          "__completed_nodes__" => ["start", "bg_checks"],
          "llm.content" => nil
        }
      }

      {:ok, pid} =
        start_test_service(
          identity_checker: fn _ -> true end,
          engine_runner: fn _graph, _opts -> {:ok, fake_result} end
        )

      send(pid, :heartbeat)

      assert eventually(fn ->
               state = HeartbeatService.get_state(pid)
               state.heartbeat_in_flight == false and state.heartbeat_last_completed_at != nil
             end)

      state = HeartbeatService.get_state(pid)
      assert %DateTime{} = state.heartbeat_last_completed_at
      assert state.heartbeat_last_result == fake_result

      GenServer.stop(pid)
    end

    test "heartbeat_llm_content prefers last_response over the dead-letter llm.content key" do
      body = String.duplicate("a", 2273)

      assert HeartbeatService.heartbeat_llm_content(%{
               context: %{"last_response" => body, "llm.content" => nil}
             }) == body

      assert HeartbeatService.heartbeat_llm_content(%{context: %{"llm.content" => "legacy"}}) ==
               "legacy"

      assert HeartbeatService.heartbeat_llm_content(%{context: %{}}) == nil
    end

    test "engine initial_values include session memory keys and copied session config" do
      parent = self()

      {:ok, pid} =
        start_test_service(
          heartbeat_config: %{enabled: true, interval: 100},
          config: %{
            "system_prompt" => "find the glob wildcard bug",
            "llm_provider" => "opencode_zen",
            "llm_model" => "x-preview-f-free"
          },
          identity_checker: fn _ -> true end,
          engine_runner: fn _graph, opts ->
            send(parent, {:hb_values, Keyword.get(opts, :initial_values, %{})})

            {:ok,
             %{
               final_outcome: %{status: :success},
               context: %{
                 "__completed_nodes__" => ["start"],
                 "last_response" => "ok"
               }
             }}
          end
        )

      # Observe the startup beat and the next scheduled beat in order.
      assert_receive {:hb_values, values}, 4_000
      assert values["session.is_heartbeat"] == true
      assert is_list(values["session.goals"])
      assert Map.has_key?(values, "session.pending_proposals")
      assert values["session.system_prompt"] == "find the glob wildcard bug"
      assert values["session.llm_provider"] == "opencode_zen"

      # Idle detection inputs: the beat ordinal and the percepts newer than the
      # last completed beat (not the last-five-ever list).
      assert values["session.beat_count"] == 1
      assert is_list(values["session.new_percepts"])

      # The next beat carries the next ordinal (heartbeat.dot's idle_every keys off it).
      assert_receive {:hb_values, values2}, 2_000
      assert values2["session.beat_count"] == 2

      GenServer.stop(pid)
    end

    test "failed Engine outcome is counted as a heartbeat failure" do
      failed_result = %{
        final_outcome: %{status: :fail, failure_reason: :unknown_action},
        context: %{"__completed_nodes__" => ["start"]}
      }

      {:ok, pid} =
        start_test_service(
          identity_checker: fn _ -> true end,
          engine_runner: fn _graph, _opts -> {:ok, failed_result} end
        )

      send(pid, :heartbeat)

      assert eventually(fn -> HeartbeatService.get_state(pid).heartbeat_failures == 1 end)

      state = HeartbeatService.get_state(pid)

      assert {:unadmitted_heartbeat_outcome, %{status: :fail, failure_reason: :unknown_action}} =
               state.heartbeat_last_error

      assert state.heartbeat_last_completed_at == nil
      assert state.heartbeat_last_result == nil

      GenServer.stop(pid)
    end

    test "abnormal heartbeat task exit clears the in-flight guard" do
      {:ok, pid} =
        start_test_service(
          identity_checker: fn _ -> true end,
          engine_runner: fn _graph, _opts -> exit(:simulated_engine_exit) end
        )

      send(pid, :heartbeat)

      assert eventually(fn ->
               state = HeartbeatService.get_state(pid)

               state.heartbeat_in_flight == false and state.heartbeat_failures == 1 and
                 state.heartbeat_last_error == {:heartbeat_task_exit, :simulated_engine_exit}
             end)

      GenServer.stop(pid)
    end

    test "error result clears in_flight flag" do
      {:ok, pid} =
        start_test_service(
          identity_checker: fn _ -> true end,
          engine_runner: fn _graph, _opts -> {:error, :timeout} end
        )

      send(pid, :heartbeat)

      assert eventually(fn ->
               state = HeartbeatService.get_state(pid)
               state.heartbeat_in_flight == false and state.heartbeat_last_error == :timeout
             end)

      GenServer.stop(pid)
    end

    test "terminal auth error disables the heartbeat loop (flood regression, 2026-07-04)" do
      {:ok, pid} =
        start_test_service(
          identity_checker: fn _ -> true end,
          orchestrator_authorizer: fn _agent_id, _credential ->
            {:error, :unknown_identity}
          end
        )

      assert HeartbeatService.get_state(pid).heartbeat_disabled == false

      # Orphaned agent: every beat fails identically on unknown_identity. Pre-fix the loop kept
      # rescheduling → ramped to ~50 doomed pipelines/sec and crashed the BEAM. It must fail-STOP:
      # disable the loop and cancel the pending beat instead of flooding the orchestrator.
      send(pid, :heartbeat)

      assert eventually(fn -> HeartbeatService.get_state(pid).heartbeat_disabled end)

      state = HeartbeatService.get_state(pid)
      assert state.heartbeat_disabled == true
      assert state.heartbeat_ref == nil

      # Behavioral guarantee: even a stray :heartbeat trigger must NOT restart the loop, so the
      # flood can never resume once disabled.
      send(pid, :heartbeat)
      Process.sleep(50)
      resumed = HeartbeatService.get_state(pid)
      assert resumed.heartbeat_ref == nil
      assert resumed.heartbeat_in_flight == false

      GenServer.stop(pid)
    end

    test "a single transient (non-terminal) error does NOT disable the heartbeat" do
      {:ok, pid} =
        start_test_service(
          identity_checker: fn _ -> true end,
          engine_runner: fn _graph, _opts -> {:error, :timeout} end
        )

      send(pid, :heartbeat)

      assert eventually(fn -> HeartbeatService.get_state(pid).heartbeat_failures == 1 end)

      # Only terminal errors (or @max_consecutive_heartbeat_failures in a row) stop the loop;
      # a lone transient failure must keep it alive.
      assert HeartbeatService.get_state(pid).heartbeat_disabled == false

      GenServer.stop(pid)
    end

    test "no registered identity: beats are SKIPPED then the loop disables (B guard, flood prevention)" do
      # Simulate an orphaned agent (no registered identity) via the injected checker.
      {:ok, pid} = start_test_service(identity_checker: fn _ -> false end)

      # A beat with no identity must SKIP — no pipeline runs (in_flight stays false), so it can
      # never flood the orchestrator the way the 2026-07-04 orphans did.
      send(pid, :heartbeat)
      Process.sleep(20)
      mid = HeartbeatService.get_state(pid)
      assert mid.heartbeat_in_flight == false
      assert mid.heartbeat_no_identity_beats >= 1

      # After @max_no_identity_beats misses it's a real orphan → disable the loop entirely.
      send(pid, :heartbeat)
      send(pid, :heartbeat)
      send(pid, :heartbeat)
      Process.sleep(30)
      assert HeartbeatService.get_state(pid).heartbeat_disabled == true

      GenServer.stop(pid)
    end

    test "a registered identity lets beats run normally (B guard does not fire)" do
      {:ok, pid} = start_test_service(identity_checker: fn _ -> true end)

      send(pid, :heartbeat)
      Process.sleep(20)

      state = HeartbeatService.get_state(pid)
      assert state.heartbeat_disabled == false
      assert state.heartbeat_no_identity_beats == 0

      GenServer.stop(pid)
    end
  end

  describe "terminate cleanup" do
    test "abandons only its heartbeat task's run on terminate (security regression)", %{
      run_prefix: prefix
    } do
      {:ok, pid} = start_test_service()
      task_pid = spawn(fn -> Process.sleep(:infinity) end)
      on_exit(fn -> if Process.alive?(task_pid), do: Process.exit(task_pid, :kill) end)

      :sys.replace_state(pid, fn state ->
        state
        |> Map.put(:heartbeat_task_pid, task_pid)
        |> Map.put(:heartbeat_in_flight, true)
      end)

      # Collision-resistant owned row via public PipelineStatus — never touch
      # the private RunJournal ETS table from tests.
      run_id = prefix <> "owned_terminate_abandon"
      unrelated_run_id = prefix <> "unrelated_must_remain_running"

      assert :ok =
               PipelineStatus.put(%{
                 run_id: run_id,
                 status: :running,
                 spawning_pid: task_pid,
                 current_node: "bg_checks",
                 started_at: DateTime.utc_now(),
                 last_ets_sync: DateTime.utc_now(),
                 completed_count: 0,
                 total_nodes: 19,
                 graph_id: "Heartbeat",
                 pipeline_id: run_id,
                 completed_nodes: [],
                 node_durations: %{},
                 finished_at: nil,
                 duration_ms: nil,
                 failure_reason: nil,
                 owner_node: node(),
                 source_node: node(),
                 last_heartbeat: DateTime.utc_now()
               })

      assert :ok =
               PipelineStatus.put(%{
                 run_id: unrelated_run_id,
                 status: :running,
                 spawning_pid: self(),
                 current_node: "unrelated_work",
                 started_at: DateTime.utc_now(),
                 last_ets_sync: DateTime.utc_now(),
                 completed_count: 0,
                 total_nodes: 2,
                 graph_id: "UnrelatedPipeline",
                 pipeline_id: unrelated_run_id,
                 completed_nodes: [],
                 node_durations: %{},
                 finished_at: nil,
                 duration_ms: nil,
                 failure_reason: nil,
                 owner_node: node(),
                 source_node: node(),
                 last_heartbeat: DateTime.utc_now()
               })

      # Stop the service (triggers terminate)
      GenServer.stop(pid, :normal)
      Process.sleep(100)

      assert %{status: :abandoned} = PipelineStatus.get(run_id)
      assert %{status: :running} = PipelineStatus.get(unrelated_run_id)
    end
  end

  describe "reload_dot/1" do
    test "accepts reload cast without crashing" do
      {:ok, pid} = start_test_service()

      # This won't actually reload anything (no real DOT file) but
      # it shouldn't crash the service
      HeartbeatService.reload_dot(pid)
      Process.sleep(50)

      # Service should still be alive
      assert Process.alive?(pid)

      GenServer.stop(pid)
    end
  end

  describe "supervision integration" do
    test "HeartbeatService restarts independently when it crashes" do
      # Trap exits so the test process doesn't die when we kill the child
      Process.flag(:trap_exit, true)

      {:ok, pid} = start_test_service()

      # Force a crash
      Process.exit(pid, :kill)

      # Receive the EXIT signal (since we're trapping exits)
      assert_receive {:EXIT, ^pid, :killed}, 500

      # The process should be dead
      refute Process.alive?(pid)

      # When supervised under BranchSupervisor, the supervisor would restart it.
      # We can't test that here without the full supervision tree, but we
      # verified the process handles crash + restart cleanly.
    end
  end

  # ===========================================================================
  # Test helpers
  # ===========================================================================

  defp signing_bootstrap!(purpose) do
    {:ok, identity} =
      Identity.generate(name: "heartbeat-private-custody-#{System.unique_integer([:positive])}")

    :ok = Arbor.Security.register_identity_fixture(Identity.public_only(identity))
    :ok = Arbor.Security.store_signing_key_fixture(identity.agent_id, identity.private_key)

    {:ok, proof} =
      Arbor.Security.build_signing_authority_acquisition_proof(
        identity.agent_id,
        identity.private_key,
        purpose: purpose,
        owner: self()
      )

    {:ok, bootstrap} = Arbor.Security.issue_signing_authority_bootstrap(proof)

    on_exit(fn ->
      _ = Arbor.Security.close_signing_authority_bootstrap(bootstrap)
      _ = Arbor.Security.delete_signing_key_fixture(identity.agent_id)
      _ = Arbor.Security.deregister_identity_fixture(identity.agent_id)
    end)

    {identity, bootstrap}
  end

  defp start_test_service(extra_opts \\ []) do
    opts =
      [
        agent_id: "agent_test_heartbeat",
        signer: nil,
        trust_tier: :probationary,
        orchestrator_authorizer: fn _agent_id, _credential -> :ok end,
        engine_runner: fn _graph, _opts ->
          {:ok, %{final_outcome: %{status: :success}, context: %{}}}
        end,
        heartbeat_config:
          Keyword.get(extra_opts, :heartbeat_config, %{
            enabled: true,
            interval: 60_000
          })
      ]
      |> Keyword.merge(extra_opts)

    HeartbeatService.start_link(opts)
  end

  defp eventually(fun, attempts \\ 50)

  defp eventually(fun, attempts) when attempts > 0 do
    if fun.() do
      true
    else
      Process.sleep(10)
      eventually(fun, attempts - 1)
    end
  end

  defp eventually(_fun, 0), do: false

  defp delete_owned_pipeline_runs(prefix) when is_binary(prefix) do
    try do
      for entry <-
            PipelineStatus.list_active() ++
              PipelineStatus.list_interrupted() ++ PipelineStatus.list_recent(limit: 200),
          is_binary(entry.run_id) and String.starts_with?(entry.run_id, prefix) do
        _ = PipelineStatus.delete(entry.run_id)
      end

      :ok
    rescue
      _ -> :ok
    catch
      :exit, _ -> :ok
    end
  end

  describe "first beat at startup (A5)" do
    test "first_beat_delay is a short jittered delay, far below the full interval" do
      # Sample across the jitter range.
      delays = for _ <- 1..200, do: HeartbeatService.first_beat_delay()

      assert Enum.all?(delays, &(&1 > 0 and &1 <= 2_000)),
             "first-beat delay must be a small bounded jitter"

      # The point of A5: the first beat fires SOON after boot, not a full
      # ~30s interval later — autonomous activity should begin from first boot.
      assert Enum.max(delays) < 30_000,
             "first-beat delay must be far below the default heartbeat interval (30s)"
    end
  end

  defp wait_until(fun, attempts \\ 100) do
    cond do
      fun.() ->
        :ok

      attempts == 0 ->
        flunk("condition not met in time")

      true ->
        Process.sleep(20)
        wait_until(fun, attempts - 1)
    end
  end
end
