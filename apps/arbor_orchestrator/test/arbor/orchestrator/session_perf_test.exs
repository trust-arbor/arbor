defmodule Arbor.Orchestrator.SessionPerfTest do
  @moduledoc """
  Performance benchmarks for the Session GenServer.

  Measures:
  1. Single-session graph-run latency and reported end-to-end latency
  2. Concurrent session throughput (N sessions, M turns each)
  3. Heartbeat interleaving under load
  4. Memory scaling with message history growth

  The benchmarks use simulated compute nodes. The concurrency speedup
  benchmark uses a timer stage to model LLM and memory latency.
  """
  use ExUnit.Case, async: false

  alias Arbor.Orchestrator.Session

  @moduletag :perf
  @moduletag timeout: 120_000

  setup tags do
    case Elixir.Registry.start_link(
           keys: :duplicate,
           name: Arbor.Orchestrator.EventRegistry
         ) do
      {:ok, _pid} -> :ok
      {:error, {:already_started, _pid}} -> :ok
    end

    # Write DOT files for all tests
    tmp_dir =
      Path.join(
        System.tmp_dir!(),
        "arbor_session_perf_#{:erlang.unique_integer([:positive])}"
      )

    File.mkdir_p!(tmp_dir)

    llm_stage =
      case tags do
        %{turn_latency_ms: duration} ->
          ~s(call_llm [type="wait", source="timer", duration="#{duration}"])

        _ ->
          ~s(call_llm [type="compute", simulate="true"])
      end

    turn_dot = """
    digraph Turn {
      graph [goal="Perf test turn"]
      start [shape=Mdiamond]
      classify [type="compute", simulate="true"]
      recall [type="compute", simulate="true"]
      #{llm_stage}
      update_memory [type="compute", simulate="true"]
      done [shape=Msquare]

      start -> classify -> recall -> call_llm -> update_memory -> done
    }
    """

    heartbeat_dot = """
    digraph Heartbeat {
      graph [goal="Perf test heartbeat"]
      start [shape=Mdiamond]
      select_mode [type="compute", simulate="true"]
      done [shape=Msquare]

      start -> select_mode -> done
    }
    """

    turn_path = Path.join(tmp_dir, "turn.dot")
    heartbeat_path = Path.join(tmp_dir, "heartbeat.dot")
    File.write!(turn_path, turn_dot)
    File.write!(heartbeat_path, heartbeat_dot)

    on_exit(fn ->
      File.rm_rf(tmp_dir)
    end)

    {:ok, turn_path: turn_path, heartbeat_path: heartbeat_path}
  end

  defp start_session(ctx, id, opts \\ []) do
    agent_id = "agent_perf_#{id}"
    Arbor.Orchestrator.TestCapabilities.grant_orchestrator_access(agent_id)

    adapters = %{
      ensure_session: fn id, _agent_id, [] -> {:ok, %{id: id}} end,
      append_session_entries: fn _id, [_user, _assistant] -> {:ok, 2} end
    }

    {:ok, pid} =
      Session.start_link(
        session_id: "perf-#{id}-#{:erlang.unique_integer([:positive])}",
        agent_id: agent_id,
        trust_tier: :established,
        turn_dot: ctx.turn_path,
        heartbeat_dot: ctx.heartbeat_path,
        adapters: adapters,
        start_heartbeat: false,
        session_type: Keyword.get(opts, :session_type, :primary)
      )

    pid
  end

  defp observe_graph_runs(session_pid, delay_after_measure_ms \\ 0) do
    handler_id = {__MODULE__, make_ref()}
    receiver = self()

    :ok =
      :telemetry.attach(
        handler_id,
        [:arbor, :session, :turn_graph],
        fn _event, %{duration: duration}, %{session_pid: observed_pid}, _config ->
          if observed_pid == session_pid do
            send(receiver, {:turn_graph_duration, session_pid, duration})

            if delay_after_measure_ms > 0 do
              Process.sleep(delay_after_measure_ms)
            end
          end
        end,
        nil
      )

    on_exit(fn -> :telemetry.detach(handler_id) end)
  end

  defp assert_graph_budget!(average_us) do
    assert average_us < 150_000,
           "Average graph run #{average_us}μs exceeds 150ms budget"
  end

  # ── Test 1: Single session graph-run latency (no simulated LLM delay) ──

  describe "single session overhead" do
    @tag :perf
    test "measures Engine.run overhead per turn", ctx do
      pid = start_session(ctx, "overhead")

      # Warm up
      {:ok, _} = Session.send_message(pid, "warmup")

      observe_graph_runs(pid)

      # Measure 100 successful turns. The graph event is captured inside the
      # turn task, while the caller timer reports end-to-end latency separately.
      {graph_times, end_to_end_times} =
        for i <- 1..100 do
          {elapsed, {:ok, _}} =
            :timer.tc(fn -> Session.send_message(pid, "Message #{i}") end)

          assert_receive {:turn_graph_duration, ^pid, graph_duration}, 1_000
          {System.convert_time_unit(graph_duration, :native, :microsecond), elapsed}
        end
        |> Enum.unzip()

      avg_us = Enum.sum(graph_times) / length(graph_times)
      p50 = Enum.sort(graph_times) |> Enum.at(49)
      p99 = Enum.sort(graph_times) |> Enum.at(98)
      min_us = Enum.min(graph_times)
      max_us = Enum.max(graph_times)
      end_to_end_avg_us = Enum.sum(end_to_end_times) / length(end_to_end_times)

      IO.puts("\n── Single Session Graph Run ──")
      IO.puts("  Turns: 100 (no simulated LLM latency)")
      IO.puts("  Graph avg: #{Float.round(avg_us / 1000, 2)} ms")

      IO.puts(
        "  End-to-end avg (reported, not gated): #{Float.round(end_to_end_avg_us / 1000, 2)} ms"
      )

      IO.puts("  P50:   #{Float.round(p50 / 1000, 2)} ms")
      IO.puts("  P99:   #{Float.round(p99 / 1000, 2)} ms")
      IO.puts("  Min:   #{Float.round(min_us / 1000, 2)} ms")
      IO.puts("  Max:   #{Float.round(max_us / 1000, 2)} ms")

      state = Session.get_state(pid)
      assert state.turn_count == 101
      assert state.phase == :idle

      assert_graph_budget!(avg_us)
    end

    @tag :graph_boundary_regression
    @tag turn_latency_ms: 200
    test "a 200 ms stage inside Engine.run exceeds the graph budget", ctx do
      pid = start_session(ctx, "inside-boundary")
      observe_graph_runs(pid)

      assert {:ok, _} = Session.send_message(pid, "inside")
      assert_receive {:turn_graph_duration, ^pid, duration}, 1_000

      graph_us = System.convert_time_unit(duration, :native, :microsecond)
      assert graph_us > 150_000

      assert_raise ExUnit.AssertionError, ~r/exceeds 150ms budget/, fn ->
        assert_graph_budget!(graph_us)
      end

      state = Session.get_state(pid)
      assert state.turn_count == 1
      assert state.phase == :idle
    end

    @tag :graph_boundary_regression
    test "a 200 ms post-graph delay is excluded from the graph metric", ctx do
      pid = start_session(ctx, "outside-boundary")
      observe_graph_runs(pid, 200)

      {end_to_end_us, {:ok, _}} = :timer.tc(fn -> Session.send_message(pid, "outside") end)
      assert_receive {:turn_graph_duration, ^pid, duration}, 1_000

      graph_us = System.convert_time_unit(duration, :native, :microsecond)
      assert end_to_end_us - graph_us >= 180_000
      state = Session.get_state(pid)
      assert state.turn_count == 1
      assert state.phase == :idle
    end

    @tag :perf
    test "measures overhead with growing message history", ctx do
      pid = start_session(ctx, "growth")

      # Send messages and track latency growth
      times =
        for i <- 1..200 do
          {elapsed, {:ok, _}} =
            :timer.tc(fn -> Session.send_message(pid, "Message #{i}") end)

          {i, elapsed}
        end

      first_50_avg =
        times |> Enum.take(50) |> Enum.map(&elem(&1, 1)) |> then(&(Enum.sum(&1) / 50))

      last_50_avg =
        times |> Enum.drop(150) |> Enum.map(&elem(&1, 1)) |> then(&(Enum.sum(&1) / 50))

      growth_ratio = last_50_avg / first_50_avg

      IO.puts("\n── Message History Growth Impact ──")
      IO.puts("  First 50 avg:  #{Float.round(first_50_avg / 1000, 2)} ms")
      IO.puts("  Last 50 avg:   #{Float.round(last_50_avg / 1000, 2)} ms")
      IO.puts("  Growth ratio:  #{Float.round(growth_ratio, 2)}x")

      state = Session.get_state(pid)
      IO.puts("  Final messages: #{length(state.messages)}")
      IO.puts("  State memory:   ~#{estimate_state_bytes(state)} bytes")

      # Expect some growth but not catastrophic — < 5x slowdown over 200 turns
      assert growth_ratio < 5.0,
             "Latency grew #{Float.round(growth_ratio, 1)}x over 200 turns"
    end
  end

  # ── Test 2: Concurrent sessions ──

  describe "concurrent sessions" do
    @tag :perf
    @tag timeout: 120_000
    test "N sessions each processing M turns concurrently", ctx do
      # Reduced scale for CI VMs with fewer CPUs
      session_counts = [1, 5, 10]
      turns_per_session = 5

      results =
        for n <- session_counts do
          pids = for i <- 1..n, do: start_session(ctx, "conc-#{n}-#{i}")

          {total_us, _} =
            :timer.tc(fn ->
              tasks =
                for pid <- pids do
                  Task.async(fn ->
                    for i <- 1..turns_per_session do
                      {:ok, _} = Session.send_message(pid, "Turn #{i}")
                    end
                  end)
                end

              Task.await_many(tasks, 60_000)
            end)

          total_turns = n * turns_per_session
          throughput = total_turns / (total_us / 1_000_000)

          for pid <- pids, do: GenServer.stop(pid)

          {n, total_us, throughput}
        end

      IO.puts("\n── Concurrent Session Throughput ──")
      IO.puts("  Sessions | Total Time | Throughput (turns/sec)")
      IO.puts("  ---------|------------|----------------------")

      for {n, total_us, throughput} <- results do
        IO.puts(
          "  #{String.pad_leading("#{n}", 8)} | " <>
            "#{String.pad_leading("#{Float.round(total_us / 1_000_000, 2)}s", 10)} | " <>
            "#{String.pad_leading("#{Float.round(throughput, 1)}", 10)}"
        )
      end

      # All should complete without errors
      assert length(results) == length(session_counts)
    end

    @tag :perf
    @tag turn_latency_ms: 55
    test "concurrent sessions with simulated turn latency", ctx do
      session_count = 10
      turns = 5
      serial_sessions = for i <- 1..session_count, do: start_session(ctx, "serial-#{i}")
      parallel_sessions = for i <- 1..session_count, do: start_session(ctx, "parallel-#{i}")
      sessions = serial_sessions ++ parallel_sessions

      for pid <- sessions do
        assert {:ok, _} = Session.send_message(pid, "Warmup")
      end

      run_turns = fn pid ->
        for i <- 1..turns do
          assert {:ok, _} = Session.send_message(pid, "Turn #{i}")
        end
      end

      {parallel_us, _} =
        :timer.tc(fn ->
          parallel_sessions
          |> Enum.map(fn pid -> Task.async(fn -> run_turns.(pid) end) end)
          |> Task.await_many(60_000)
        end)

      {serial_us, _} = :timer.tc(fn -> Enum.each(serial_sessions, run_turns) end)
      total_turns = session_count * turns
      throughput = total_turns / (parallel_us / 1_000_000)
      speedup = serial_us / parallel_us

      IO.puts("\n── Concurrent Sessions with Simulated Turn Latency ──")

      IO.puts(
        "  Sessions: #{session_count}, Turns each: #{turns}, Timer: #{ctx.turn_latency_ms}ms"
      )

      IO.puts("  Serial time:     #{Float.round(serial_us / 1_000_000, 2)}s")
      IO.puts("  Parallel time:   #{Float.round(parallel_us / 1_000_000, 2)}s")
      IO.puts("  Throughput:      #{Float.round(throughput, 1)} turns/sec")
      IO.puts("  Speedup:         #{Float.round(speedup, 2)}x")

      for pid <- sessions do
        assert Session.get_state(pid).turn_count == turns + 1
        GenServer.stop(pid)
      end

      assert speedup > 1.2, "Expected parallel speedup but got #{Float.round(speedup, 2)}x"
    end
  end

  # Test 3 (heartbeat interleaving) removed — heartbeats are now handled by
  # Arbor.Orchestrator.HeartbeatService, not Session.

  # ── Test 4: Session type comparison ──

  describe "session types" do
    @tag :perf
    test "different session types have same overhead", ctx do
      types = [:primary, :background, :delegation, :consultation]

      results =
        for type <- types do
          pid = start_session(ctx, "type-#{type}", session_type: type)

          times =
            for i <- 1..50 do
              {elapsed, {:ok, _}} =
                :timer.tc(fn -> Session.send_message(pid, "Message #{i}") end)

              elapsed
            end

          avg = Enum.sum(times) / length(times)

          state = Session.get_state(pid)
          assert state.session_type == type

          GenServer.stop(pid)
          {type, avg}
        end

      IO.puts("\n── Session Type Overhead Comparison ──")

      for {type, avg} <- results do
        IO.puts("  #{String.pad_trailing("#{type}", 15)} #{Float.round(avg / 1000, 2)} ms avg")
      end
    end
  end

  # ── Test 5: New fields verification ──

  describe "new struct fields" do
    @tag :perf
    test "all 6 new fields are accessible and correct", ctx do
      pid = start_session(ctx, "fields", session_type: :delegation)

      state = Session.get_state(pid)

      # Verify new fields
      assert state.phase == :idle
      assert state.session_type == :delegation
      assert is_binary(state.signal_topic)
      assert String.starts_with?(state.signal_topic, "session:")
      assert state.config == %{}
      assert state.seed_ref == nil
      assert state.trace_id == nil

      # Send a message and verify phase transitions back to :idle
      {:ok, _} = Session.send_message(pid, "test")
      state_after = Session.get_state(pid)
      assert state_after.phase == :idle
      assert state_after.turn_count == 1
    end

    @tag :perf
    test "config and trace_id flow into context values" do
      # Verify build_turn_values includes new fields
      state = %Arbor.Orchestrator.Session{
        session_id: "test-123",
        agent_id: "agent_test",
        turn_graph: nil,
        phase: :processing,
        session_type: :consultation,
        trace_id: "trace-abc-def",
        config: %{"max_turns" => 10, "model" => "sonnet"},
        signal_topic: "session:test-123",
        seed_ref: {:seed, "ref-1"}
      }

      values = Session.build_turn_values(state, "hello")

      assert values["session.phase"] == "processing"
      assert values["session.session_type"] == "consultation"
      assert values["session.trace_id"] == "trace-abc-def"
      assert values["session.config"] == %{"max_turns" => 10, "model" => "sonnet"}
      assert values["session.signal_topic"] == "session:test-123"
    end
  end

  # ── Helpers ──

  defp estimate_state_bytes(state) do
    :erlang.external_size(state)
  end
end
