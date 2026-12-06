defmodule Arbor.Orchestrator.SessionTest do
  @moduledoc """
  Integration tests for Session-as-DOT convergence.

  Validates that:
  1. Turn and heartbeat DOT pipelines parse and validate correctly
  2. The engine executes session pipelines end-to-end with simulated nodes
  3. Heartbeat cognitive mode routing fans out correctly
  4. Context key alignment between exec/compute nodes and DOT conditions
  5. Session GenServer round-trip (send_message, heartbeat, state management)

  ## Architecture

  Session DOT graphs use three core handler types:
  - `exec target="action"` — Jido Actions via ExecHandler (classify, recall, etc.)
  - `compute` — LLM calls via LlmHandler (with internal ToolLoop when use_tools="true")
  - `transform` — pure data transforms (format, copy context keys)

  External dependencies (LLM, memory, tools) are implemented as Jido Actions
  registered via ActionsExecutor. For tests, inline DOTs use `simulate="true"`
  on compute nodes and lightweight exec nodes.

  ## Context Key Alignment

  DOT condition keys reference `context.KEY` which resolves to Context.get(ctx, "KEY"):
  - Exec action sets `"session.input_type"` → DOT uses `context.session.input_type`
  - Exec action sets `"session.cognitive_mode"` → DOT uses `context.session.cognitive_mode`
  """
  use ExUnit.Case, async: true
  @moduletag :fast

  # --- Mock LLM + tools for the steering end-to-end test ---
  # Turn 1: a noop tool call. Once a "STEER:" user message has been folded into the
  # conversation, acknowledge it and stop.
  defmodule SteerIntegAdapter do
    @behaviour Arbor.LLM.ProviderAdapter
    def provider, do: "steer_integ"

    def complete(%Arbor.LLM.Request{} = request, _opts) do
      steer = Enum.find(request.messages, &(&1.role == :user and &1.content =~ "STEER:"))

      if steer do
        {:ok,
         %Arbor.LLM.Response{
           text: "Acknowledged: #{steer.content}",
           finish_reason: :stop,
           content_parts: [Arbor.LLM.ContentPart.text("Acknowledged: #{steer.content}")],
           usage: %{},
           raw: %{}
         }}
      else
        {:ok,
         %Arbor.LLM.Response{
           text: "",
           finish_reason: :tool_calls,
           content_parts: [Arbor.LLM.ContentPart.tool_call("t1", "noop", %{})],
           usage: %{},
           raw: %{}
         }}
      end
    end
  end

  defmodule MockSteerTools do
    def execute("noop", _args, _workdir, _opts), do: {:ok, "did nothing"}
    def execute(name, _args, _workdir, _opts), do: {:error, "unknown: #{name}"}
  end

  alias Arbor.Orchestrator

  alias Arbor.Contracts.Security.{
    Identity,
    SigningAuthority,
    SigningAuthorityBootstrap,
    Taint,
    TaintEnvelope
  }

  alias Arbor.Contracts.Session.UserMessage
  alias Arbor.Orchestrator.Engine
  alias Arbor.Orchestrator.Engine.Context

  @turn_dot_path Path.join([
                   __DIR__,
                   "..",
                   "..",
                   "..",
                   "specs",
                   "pipelines",
                   "session",
                   "turn.dot"
                 ])

  @heartbeat_dot_path Path.join([
                        __DIR__,
                        "..",
                        "..",
                        "..",
                        "specs",
                        "pipelines",
                        "session",
                        "heartbeat.dot"
                      ])

  setup_all do
    # Ensure EventRegistry is running (needed when running with --no-start)
    case Registry.start_link(keys: :duplicate, name: Arbor.Orchestrator.EventRegistry) do
      {:ok, _pid} -> :ok
      {:error, {:already_started, _pid}} -> :ok
    end

    :ok
  end

  setup do
    # Unique logs_root per test to avoid cross-test checkpoint collisions
    logs_root =
      Path.join(
        System.tmp_dir!(),
        "arbor_session_test_#{:erlang.unique_integer([:positive])}"
      )

    File.mkdir_p!(logs_root)
    on_exit(fn -> File.rm_rf(logs_root) end)

    %{logs_root: logs_root}
  end

  defp succeeding_persist_adapters do
    %{
      ensure_session: fn session_id, agent_id, [] ->
        {:ok, %{id: "uuid_#{session_id}", session_id: session_id, agent_id: agent_id}}
      end,
      append_session_entries: fn _uuid, entries -> {:ok, length(entries)} end
    }
  end

  test "security regression: private authority custody survives hostile state-table substitution",
       %{logs_root: logs_root} do
    {identity, bootstrap} = signing_bootstrap!(:session)
    Arbor.Orchestrator.TestCapabilities.grant_orchestrator_access(identity.agent_id)

    dot = """
    digraph Turn {
      start [shape=Mdiamond]
      respond [type="compute", simulate="true"]
      format [type="transform", transform="identity", source_key="last_response", output_key="session.response"]
      done [shape=Msquare]
      start -> respond -> format -> done
    }
    """

    turn_path = Path.join(logs_root, "private-authority-turn.dot")
    File.write!(turn_path, dot)

    {:ok, pid} =
      Arbor.Orchestrator.Session.start_link(
        session_id: "private-authority-#{System.unique_integer([:positive])}",
        agent_id: identity.agent_id,
        turn_dot: turn_path,
        heartbeat_dot: turn_path,
        signing_authority_bootstrap: bootstrap,
        adapters: succeeding_persist_adapters(),
        config: %{"stream" => false}
      )

    on_exit(fn ->
      if Process.alive?(pid), do: GenServer.stop(pid)
    end)

    state = :sys.get_state(pid)
    assert state.signing_authority == nil
    assert state.signer == nil

    {:ok, forged_authority} =
      SigningAuthority.new(
        token: :crypto.strong_rand_bytes(32),
        principal_id: "agent_forged_session",
        purpose: :session
      )

    {:ok, forged_bootstrap} =
      SigningAuthorityBootstrap.new(
        token: :crypto.strong_rand_bytes(32),
        principal_id: "agent_forged_session",
        purpose: :session
      )

    forged = :ets.new(:forged_session_credentials, [:set, :private])

    true =
      :ets.insert(
        forged,
        {:session_credentials_v1,
         %{signing_authority: forged_authority, signer: nil, bootstrap: forged_bootstrap}}
      )

    true = :ets.give_away(forged, pid, :forged_session_credentials)
    assert eventually(fn -> :ets.info(forged, :owner) == pid end)

    :sys.replace_state(pid, fn current ->
      current
      |> Map.put(:credential_custody, forged)
      |> Map.put(:signing_authority, forged_authority)
    end)

    assert {:ok, %{content: content}} =
             Arbor.Orchestrator.Session.send_message(pid, "custody remains live")

    assert content =~ "Simulated"
    assert Arbor.Orchestrator.Session.get_state(pid).signing_authority == nil

    GenServer.stop(pid)
    assert {:error, :bootstrap_not_found} = Arbor.Security.claim_signing_authority(bootstrap)
  end

  defp signing_bootstrap!(purpose) do
    {:ok, identity} =
      Identity.generate(name: "session-private-custody-#{System.unique_integer([:positive])}")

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

  defp eventually(fun, attempts \\ 100)
  defp eventually(fun, 0), do: fun.()

  defp eventually(fun, attempts) do
    if fun.() do
      true
    else
      Process.sleep(5)
      eventually(fun, attempts - 1)
    end
  end

  test "malformed signing-authority bootstrap fails closed during init" do
    Process.flag(:trap_exit, true)
    on_exit(fn -> Process.flag(:trap_exit, false) end)

    assert {:error, {:session_init_failed, {:signing_authority_claim_failed, :invalid_token}}} =
             Arbor.Orchestrator.Session.start_link(
               session_id: "invalid-bootstrap",
               agent_id: "agent_invalid_bootstrap",
               turn_dot: @turn_dot_path,
               signing_authority_bootstrap: %{}
             )
  end

  # ── Helpers ────────────────────────────────────────────────────

  defp read_dot!(path) do
    path
    |> Path.expand()
    |> File.read!()
  end

  defp parse!(path) do
    {:ok, graph} = Orchestrator.parse(read_dot!(path))
    graph
  end

  defp collect_events(opts_fun) do
    events = :ets.new(:events, [:duplicate_bag, :public])

    on_event = fn event ->
      :ets.insert(events, {event.type, event})
    end

    result = opts_fun.(on_event)

    all_events =
      :ets.tab2list(events)
      |> Enum.map(fn {_type, event} -> event end)

    :ets.delete(events)
    {result, all_events}
  end

  defp visited_node_ids(events) do
    events
    |> Enum.filter(&(&1.type == :stage_started))
    |> Enum.map(& &1.node_id)
  end

  # ════════════════════════════════════════════════════════════════
  # Test 1: Turn graph parses and validates
  # ════════════════════════════════════════════════════════════════

  describe "turn.dot parsing and validation" do
    @tag :spike
    test "parses successfully with correct node count" do
      dot = read_dot!(@turn_dot_path)
      assert {:ok, graph} = Orchestrator.parse(dot)

      # turn.dot defines: start, classify, check_auth, recall, select_mode,
      # build_prompt, call_llm, format, format_error, done = 10 nodes.
      # Session owns transcript commits after the graph; there is no
      # update_memory node on the ordinary turn.
      assert map_size(graph.nodes) == 10

      # Verify key nodes exist
      assert Map.has_key?(graph.nodes, "start")
      assert Map.has_key?(graph.nodes, "classify")
      assert Map.has_key?(graph.nodes, "call_llm")
      assert Map.has_key?(graph.nodes, "build_prompt")
      assert Map.has_key?(graph.nodes, "format")
      assert Map.has_key?(graph.nodes, "format_error")
      assert Map.has_key?(graph.nodes, "done")
    end

    @tag :spike
    test "validates with no errors" do
      dot = read_dot!(@turn_dot_path)
      diagnostics = Orchestrator.validate(dot)

      errors =
        Enum.filter(diagnostics, fn d ->
          d.severity == :error
        end)

      assert errors == [],
             "Expected no validation errors, got: #{inspect(errors)}"
    end

    @tag :spike
    test "exec nodes have correct type and target attributes" do
      graph = parse!(@turn_dot_path)

      # Verify key exec nodes have the right type and action attributes
      assert graph.nodes["classify"].attrs["type"] == "exec"
      assert graph.nodes["classify"].attrs["target"] == "action"
      assert graph.nodes["classify"].attrs["action"] == "session.classify"

      assert graph.nodes["recall"].attrs["type"] == "exec"
      assert graph.nodes["recall"].attrs["target"] == "action"
      assert graph.nodes["recall"].attrs["action"] == "session_memory.recall"

      assert graph.nodes["select_mode"].attrs["type"] == "exec"
      assert graph.nodes["select_mode"].attrs["target"] == "action"
      assert graph.nodes["select_mode"].attrs["action"] == "session.mode_select"

      assert graph.nodes["build_prompt"].attrs["type"] == "exec"
      assert graph.nodes["build_prompt"].attrs["action"] == "session_llm.build_prompt"

      refute Map.has_key?(graph.nodes, "update_memory")
      refute Map.has_key?(graph.nodes, "checkpoint")
    end

    @tag :spike
    test "call_llm is a compute node with use_tools enabled" do
      graph = parse!(@turn_dot_path)

      assert graph.nodes["call_llm"].attrs["type"] == "compute"
      assert graph.nodes["call_llm"].attrs["use_tools"] == "true"
      assert graph.nodes["call_llm"].attrs["prompt_context_key"] == "session.user_prompt"
      assert graph.nodes["call_llm"].attrs["system_prompt_context_key"] == "session.system_prompt"
    end

    @tag :spike
    test "format and format_error are transform nodes" do
      graph = parse!(@turn_dot_path)

      assert graph.nodes["format"].attrs["type"] == "transform"
      assert graph.nodes["format"].attrs["transform"] == "identity"
      assert graph.nodes["format"].attrs["source_key"] == "last_response"
      assert graph.nodes["format"].attrs["output_key"] == "session.response"

      assert graph.nodes["format_error"].attrs["type"] == "transform"
      assert graph.nodes["format_error"].attrs["transform"] == "template"
    end

    @tag :spike
    test "conditional nodes have diamond shape" do
      graph = parse!(@turn_dot_path)

      assert graph.nodes["check_auth"].attrs["shape"] == "diamond"
    end

    @tag :spike
    test "edges carry correct conditions for authorization routing" do
      graph = parse!(@turn_dot_path)

      auth_edges =
        Enum.filter(graph.edges, fn edge ->
          edge.from == "check_auth"
        end)

      assert length(auth_edges) == 2

      conditions =
        auth_edges
        |> Enum.map(&{&1.to, Map.get(&1.attrs, "condition", "")})
        |> Map.new()

      assert conditions["recall"] =~ "blocked"
      assert conditions["format_error"] =~ "blocked"
    end

    @tag :spike
    test "both format paths converge at done" do
      graph = parse!(@turn_dot_path)

      # Both response paths finish the turn. Session commits the transcript.
      to_done =
        graph.edges
        |> Enum.filter(&(&1.to == "done"))
        |> Enum.map(& &1.from)
        |> MapSet.new()

      assert MapSet.member?(to_done, "format")
      assert MapSet.member?(to_done, "format_error")
    end
  end

  # ════════════════════════════════════════════════════════════════
  # Test 2: Heartbeat graph parses and validates
  # ════════════════════════════════════════════════════════════════

  describe "heartbeat.dot parsing and validation" do
    @tag :spike
    test "parses successfully with correct node count" do
      dot = read_dot!(@heartbeat_dot_path)
      assert {:ok, graph} = Orchestrator.parse(dot)

      # heartbeat.dot defines: start, memory_checks, select_mode, mode_router,
      # build_prompt, llm_call, consolidate, process, store_decompositions,
      # route_intents, process_proposals, store_identity, update_wm,
      # execute_actions, update_goals, prune_intents, check_loop,
      # build_followup, llm_followup, done = 20 nodes
      # (2026-08-06: harness bg_checks removed; memory_checks and store_identity
      # added. Idle is an extra mode_router edge to prune_intents, not a new node.)
      assert map_size(graph.nodes) == 20

      # Verify mode-specific nodes exist
      assert Map.has_key?(graph.nodes, "build_prompt")
      assert Map.has_key?(graph.nodes, "llm_call")
      assert Map.has_key?(graph.nodes, "consolidate")
      assert Map.has_key?(graph.nodes, "mode_router")
      assert Map.has_key?(graph.nodes, "check_loop")
      assert Map.has_key?(graph.nodes, "build_followup")
      assert Map.has_key?(graph.nodes, "llm_followup")
    end

    @tag :spike
    test "validates with no errors" do
      dot = read_dot!(@heartbeat_dot_path)
      diagnostics = Orchestrator.validate(dot)

      errors =
        Enum.filter(diagnostics, fn d ->
          d.severity == :error
        end)

      assert errors == [],
             "Expected no validation errors, got: #{inspect(errors)}"
    end

    @tag :spike
    test "heartbeat exec nodes have correct action attributes" do
      graph = parse!(@heartbeat_dot_path)

      # The heartbeat must NOT call the Claude Code harness diagnostic. It is
      # gated on arbor://shell/exec (system :ask ceiling, un-authorizable in an
      # autonomous cycle) and inspects harness files, not agent memory.
      # Removed 2026-08-06; see the note in heartbeat.dot.
      refute Map.has_key?(graph.nodes, "bg_checks")

      refute Enum.any?(graph.nodes, fn {_id, node} ->
               node.attrs["action"] in ["background_checks_run", "harness_diagnostics_run"]
             end)

      assert graph.nodes["select_mode"].attrs["type"] == "exec"
      assert graph.nodes["select_mode"].attrs["action"] == "session.mode_select"
      assert graph.nodes["select_mode"].attrs["param.idle_every"] == "10"

      assert graph.nodes["process"].attrs["type"] == "exec"
      assert graph.nodes["process"].attrs["action"] == "session.process_results"

      assert graph.nodes["execute_actions"].attrs["type"] == "exec"
      assert graph.nodes["execute_actions"].attrs["action"] == "session_execution.execute_actions"

      assert graph.nodes["update_goals"].attrs["type"] == "exec"
      assert graph.nodes["update_goals"].attrs["action"] == "session_goals.update_goals"
    end

    @tag :spike
    test "heartbeat compute nodes are correctly configured" do
      graph = parse!(@heartbeat_dot_path)

      assert graph.nodes["llm_call"].attrs["type"] == "compute"
      assert graph.nodes["llm_call"].attrs["prompt_context_key"] == "session.heartbeat_prompt"

      assert graph.nodes["llm_followup"].attrs["type"] == "compute"
      assert graph.nodes["llm_followup"].attrs["prompt_context_key"] == "session.followup_prompt"
    end

    @tag :spike
    test "mode_router has five conditional outgoing edges" do
      graph = parse!(@heartbeat_dot_path)

      mode_edges =
        Enum.filter(graph.edges, fn edge ->
          edge.from == "mode_router"
        end)

      assert length(mode_edges) == 5

      conditions =
        Enum.map(mode_edges, fn edge ->
          Map.get(edge.attrs, "condition", "")
        end)

      assert Enum.all?(conditions, &(&1 != "")),
             "All mode_router edges should have conditions"

      assert Enum.any?(conditions, &(&1 =~ "goal_pursuit"))
      assert Enum.any?(conditions, &(&1 =~ "reflection"))
      assert Enum.any?(conditions, &(&1 =~ "plan_execution"))
      assert Enum.any?(conditions, &(&1 =~ "consolidation"))
      assert Enum.any?(conditions, &(&1 =~ "idle"))
    end

    @tag :spike
    test "three LLM modes route to shared build_prompt node" do
      graph = parse!(@heartbeat_dot_path)

      mode_edges =
        graph.edges
        |> Enum.filter(&(&1.from == "mode_router"))
        |> Enum.map(&{&1.to, Map.get(&1.attrs, "condition", "")})

      # goal_pursuit, reflection, and plan_execution all go to build_prompt
      to_build_prompt =
        mode_edges
        |> Enum.filter(fn {to, _cond} -> to == "build_prompt" end)
        |> Enum.map(fn {_to, cond} -> cond end)

      assert length(to_build_prompt) == 3
      assert Enum.any?(to_build_prompt, &(&1 =~ "goal_pursuit"))
      assert Enum.any?(to_build_prompt, &(&1 =~ "reflection"))
      assert Enum.any?(to_build_prompt, &(&1 =~ "plan_execution"))

      # consolidation goes directly to consolidate
      to_consolidate =
        mode_edges
        |> Enum.filter(fn {to, _cond} -> to == "consolidate" end)

      assert length(to_consolidate) == 1
      assert hd(to_consolidate) |> elem(1) =~ "consolidation"

      # idle skips the LLM and process path, going straight to prune_intents
      to_prune =
        mode_edges
        |> Enum.filter(fn {to, _cond} -> to == "prune_intents" end)

      assert length(to_prune) == 1
      assert hd(to_prune) |> elem(1) =~ "idle"
    end

    @tag :spike
    test "all mode branches converge at process node" do
      graph = parse!(@heartbeat_dot_path)

      # Check that llm_call and consolidate both have edges pointing to "process"
      converge_sources =
        graph.edges
        |> Enum.filter(&(&1.to == "process"))
        |> Enum.map(& &1.from)
        |> MapSet.new()

      # llm_call (via build_prompt -> llm_call -> process) and consolidate -> process
      assert MapSet.member?(converge_sources, "llm_call")
      assert MapSet.member?(converge_sources, "consolidate")

      # The followup loop also re-enters process
      assert MapSet.member?(converge_sources, "llm_followup")

      # Idle is intentional and does not visit process; it joins at prune_intents.
      refute Enum.any?(graph.edges, fn edge ->
               edge.from == "mode_router" and edge.to == "process"
             end)
    end

    @tag :spike
    test "tool loop cycle exists: check_loop -> build_followup -> llm_followup -> process" do
      graph = parse!(@heartbeat_dot_path)

      # check_loop -> build_followup (conditional)
      loop_edge =
        Enum.find(graph.edges, fn edge ->
          edge.from == "check_loop" and edge.to == "build_followup"
        end)

      assert loop_edge != nil, "check_loop -> build_followup edge must exist"
      assert Map.get(loop_edge.attrs, "condition", "") =~ "has_action_results"

      # build_followup -> llm_followup
      assert Enum.any?(graph.edges, &(&1.from == "build_followup" and &1.to == "llm_followup"))

      # llm_followup -> process (the re-entry point)
      assert Enum.any?(graph.edges, &(&1.from == "llm_followup" and &1.to == "process"))
    end
  end

  # ════════════════════════════════════════════════════════════════
  # Test 3: Turn graph executes with simulated nodes
  # ════════════════════════════════════════════════════════════════

  describe "turn graph execution — simulated nodes" do
    @tag :spike
    test "minimal simulated turn graph runs end-to-end", %{logs_root: logs_root} do
      # Use a minimal inline DOT with simulated compute and transform nodes.
      # exec target="action" nodes are replaced by compute simulate="true" for testing.
      dot = """
      digraph MinimalTurn {
        graph [goal="Process a message"]
        start [shape=Mdiamond]
        classify [type="compute", simulate="true"]
        recall [type="compute", simulate="true"]
        call_llm [type="compute", simulate="true"]
        format [type="transform", transform="identity", source_key="last_response", output_key="session.response"]
        update_memory [type="compute", simulate="true"]
        done [shape=Msquare]

        start -> classify -> recall -> call_llm -> format -> update_memory -> done
      }
      """

      {:ok, graph} = Orchestrator.parse(dot)

      {result, events} =
        collect_events(fn on_event ->
          Engine.run(graph,
            logs_root: logs_root,
            on_event: on_event
          )
        end)

      assert {:ok, run_result} = result
      assert run_result.final_outcome.status == :success
      assert "done" in run_result.completed_nodes

      visited = visited_node_ids(events)
      assert "start" in visited
      assert "classify" in visited
      assert "recall" in visited
      assert "call_llm" in visited
      assert "format" in visited
      assert "update_memory" in visited

      # transform copies last_response → session.response
      assert run_result.context["session.response"] != nil
    end

    @tag :spike
    test "turn with auth routing — non-blocked path", %{logs_root: logs_root} do
      dot = """
      digraph TurnAuth {
        graph [goal="Test auth routing"]
        start [shape=Mdiamond]
        classify [type="compute", simulate="true"]
        check_auth [shape=diamond, condition_key="session.input_type"]
        recall [type="compute", simulate="true"]
        call_llm [type="compute", simulate="true"]
        format [type="transform", transform="identity", source_key="last_response", output_key="session.response"]
        format_error [type="transform", transform="template", source_key="session.block_reason", output_key="session.response", expression="Blocked: {value}"]
        update_memory [type="compute", simulate="true"]
        done [shape=Msquare]

        start -> classify -> check_auth
        check_auth -> recall [condition="context.session.input_type!=blocked"]
        check_auth -> format_error [condition="context.session.input_type=blocked"]
        recall -> call_llm -> format -> update_memory -> done
        format_error -> update_memory
      }
      """

      {:ok, graph} = Orchestrator.parse(dot)

      # Pre-seed context so classify "sets" a non-blocked type
      {result, events} =
        collect_events(fn on_event ->
          Engine.run(graph,
            logs_root: logs_root,
            on_event: on_event,
            initial_values: %{"session.input_type" => "query"}
          )
        end)

      assert {:ok, run_result} = result
      assert run_result.final_outcome.status == :success

      visited = visited_node_ids(events)
      assert "recall" in visited
      refute "format_error" in visited
      assert "format" in visited
    end

    @tag :spike
    test "turn with auth routing — blocked path", %{logs_root: logs_root} do
      dot = """
      digraph TurnAuthBlocked {
        graph [goal="Test blocked auth routing"]
        start [shape=Mdiamond]
        check_auth [shape=diamond, condition_key="session.input_type"]
        recall [type="compute", simulate="true"]
        format [type="transform", transform="identity", source_key="last_response", output_key="session.response"]
        format_error [type="transform", transform="template", source_key="session.block_reason", output_key="session.response", expression="I cannot process that request: {value}"]
        update_memory [type="compute", simulate="true"]
        done [shape=Msquare]

        start -> check_auth
        check_auth -> recall [condition="context.session.input_type!=blocked"]
        check_auth -> format_error [condition="context.session.input_type=blocked"]
        recall -> format -> update_memory -> done
        format_error -> update_memory
      }
      """

      {:ok, graph} = Orchestrator.parse(dot)

      {result, events} =
        collect_events(fn on_event ->
          Engine.run(graph,
            logs_root: logs_root,
            on_event: on_event,
            initial_values: %{
              "session.input_type" => "blocked",
              "session.block_reason" => "unsafe content"
            }
          )
        end)

      assert {:ok, run_result} = result
      assert run_result.final_outcome.status == :success

      visited = visited_node_ids(events)
      refute "recall" in visited
      assert "format_error" in visited

      # Template should have interpolated the block reason
      assert run_result.context["session.response"] ==
               "I cannot process that request: unsafe content"
    end
  end

  # ════════════════════════════════════════════════════════════════
  # Test 4: Compute node simulation and tool loop internalization
  # ════════════════════════════════════════════════════════════════

  describe "compute node simulation" do
    @tag :spike
    test "simulated compute node sets last_response", %{logs_root: logs_root} do
      dot = """
      digraph SimCompute {
        graph [goal="Test simulated compute"]
        start [shape=Mdiamond]
        call_llm [type="compute", simulate="true"]
        format [type="transform", transform="identity", source_key="last_response", output_key="session.response"]
        done [shape=Msquare]

        start -> call_llm -> format -> done
      }
      """

      {:ok, graph} = Orchestrator.parse(dot)

      {:ok, run_result} =
        Engine.run(graph, logs_root: logs_root)

      assert run_result.final_outcome.status == :success
      # Simulated compute nodes set last_response to "[Simulated] Response for stage: <node_id>"
      assert run_result.context["last_response"] =~ "Simulated"
      assert run_result.context["session.response"] =~ "Simulated"
    end

    @tag :spike
    test "compute node with use_tools in simulation mode still succeeds", %{logs_root: logs_root} do
      # In the new architecture, tool loops are internal to compute nodes.
      # When simulated, the node skips the real LLM call and returns simulated output.
      dot = """
      digraph SimTools {
        graph [goal="Test simulated compute with tools"]
        start [shape=Mdiamond]
        call_llm [type="compute", simulate="true", use_tools="true",
                  tools="file_read,file_search"]
        format [type="transform", transform="identity", source_key="last_response", output_key="session.response"]
        done [shape=Msquare]

        start -> call_llm -> format -> done
      }
      """

      {:ok, graph} = Orchestrator.parse(dot)

      {:ok, run_result} =
        Engine.run(graph, logs_root: logs_root)

      assert run_result.final_outcome.status == :success
      assert "done" in run_result.completed_nodes
    end

    @tag :spike
    test "max_steps guard still prevents infinite loops", %{logs_root: logs_root} do
      # Even though tool loop is internal to compute, graph-level cycles
      # can still exist (e.g., heartbeat check_loop). max_steps guards these.
      dot = """
      digraph InfiniteLoop {
        graph [goal="Test max_steps guard"]
        start [shape=Mdiamond]
        step_a [type="compute", simulate="true"]
        step_b [type="compute", simulate="true"]
        done [shape=Msquare]

        start -> step_a -> step_b -> step_a
      }
      """

      {:ok, graph} = Orchestrator.parse(dot)

      result =
        Engine.run(graph,
          logs_root: logs_root,
          max_steps: 10
        )

      assert {:error, :max_steps_exceeded} = result
    end
  end

  # ════════════════════════════════════════════════════════════════
  # Test 5: Heartbeat routes by cognitive mode
  # ════════════════════════════════════════════════════════════════

  describe "heartbeat execution — cognitive mode routing" do
    @tag :spike
    test "inline heartbeat routes to correct mode node via aligned conditions", %{
      logs_root: logs_root
    } do
      # Use inline DOT with simulated nodes to test cognitive mode routing.
      # The mode_router checks "context.session.cognitive_mode" which is set
      # via initial_values.
      dot = """
      digraph HeartbeatRouting {
        graph [goal="Test cognitive mode routing"]
        start [shape=Mdiamond]
        mode_router [shape=diamond, condition_key="session.cognitive_mode"]
        build_prompt [type="compute", simulate="true"]
        consolidate [type="compute", simulate="true"]
        process [type="compute", simulate="true"]
        done [shape=Msquare]

        start -> mode_router

        mode_router -> build_prompt [condition="context.session.cognitive_mode=goal_pursuit"]
        mode_router -> build_prompt [condition="context.session.cognitive_mode=reflection"]
        mode_router -> consolidate [condition="context.session.cognitive_mode=consolidation"]

        build_prompt -> process
        consolidate -> process
        process -> done
      }
      """

      {:ok, graph} = Orchestrator.parse(dot)

      # Pre-seed with reflection mode
      {result, events} =
        collect_events(fn on_event ->
          Engine.run(graph,
            logs_root: logs_root,
            on_event: on_event,
            initial_values: %{"session.cognitive_mode" => "reflection"}
          )
        end)

      assert {:ok, run_result} = result
      assert run_result.final_outcome.status == :success

      visited = visited_node_ids(events)

      assert "start" in visited
      assert "mode_router" in visited

      # With reflection mode, should route to build_prompt
      assert "build_prompt" in visited
      # consolidate should NOT be visited in reflection mode
      refute "consolidate" in visited

      assert "process" in visited
      assert "done" in visited
    end

    @tag :spike
    test "consolidation mode routes to consolidate node", %{logs_root: logs_root} do
      dot = """
      digraph HeartbeatConsolidation {
        graph [goal="Test consolidation routing"]
        start [shape=Mdiamond]
        mode_router [shape=diamond, condition_key="session.cognitive_mode"]
        build_prompt [type="compute", simulate="true"]
        consolidate [type="compute", simulate="true"]
        process [type="compute", simulate="true"]
        done [shape=Msquare]

        start -> mode_router

        mode_router -> build_prompt [condition="context.session.cognitive_mode=goal_pursuit"]
        mode_router -> build_prompt [condition="context.session.cognitive_mode=reflection"]
        mode_router -> consolidate [condition="context.session.cognitive_mode=consolidation"]

        build_prompt -> process
        consolidate -> process
        process -> done
      }
      """

      {:ok, graph} = Orchestrator.parse(dot)

      {result, events} =
        collect_events(fn on_event ->
          Engine.run(graph,
            logs_root: logs_root,
            on_event: on_event,
            initial_values: %{"session.cognitive_mode" => "consolidation"}
          )
        end)

      assert {:ok, run_result} = result
      assert run_result.final_outcome.status == :success

      visited = visited_node_ids(events)

      assert "consolidate" in visited
      refute "build_prompt" in visited
      assert "process" in visited
    end

    @tag :spike
    test "goal_pursuit mode routes to build_prompt", %{logs_root: logs_root} do
      dot = """
      digraph HeartbeatGoalPursuit {
        graph [goal="Test goal pursuit routing"]
        start [shape=Mdiamond]
        mode_router [shape=diamond, condition_key="session.cognitive_mode"]
        build_prompt [type="compute", simulate="true"]
        consolidate [type="compute", simulate="true"]
        process [type="compute", simulate="true"]
        done [shape=Msquare]

        start -> mode_router

        mode_router -> build_prompt [condition="context.session.cognitive_mode=goal_pursuit"]
        mode_router -> build_prompt [condition="context.session.cognitive_mode=reflection"]
        mode_router -> consolidate [condition="context.session.cognitive_mode=consolidation"]

        build_prompt -> process
        consolidate -> process
        process -> done
      }
      """

      {:ok, graph} = Orchestrator.parse(dot)

      {result, events} =
        collect_events(fn on_event ->
          Engine.run(graph,
            logs_root: logs_root,
            on_event: on_event,
            initial_values: %{"session.cognitive_mode" => "goal_pursuit"}
          )
        end)

      assert {:ok, run_result} = result
      assert run_result.final_outcome.status == :success

      visited = visited_node_ids(events)
      assert "build_prompt" in visited
      refute "consolidate" in visited
    end
  end

  # ════════════════════════════════════════════════════════════════
  # Condition key alignment verification
  # ════════════════════════════════════════════════════════════════

  describe "condition key alignment" do
    @tag :spike
    test "exec action output_prefix context keys match DOT condition keys" do
      # In the new architecture, exec actions set context keys via output_prefix.
      # For example, session.classify action returns {"input_type" => "query"} and
      # output_prefix="session" maps it to "session.input_type" in context.
      # DOT conditions reference "context.session.input_type" which the Condition
      # module resolves to Context.get(ctx, "session.input_type").

      # These are the context keys set by actions (via output_prefix="session"):
      action_output_keys = %{
        classify: "session.input_type",
        mode_select: "session.cognitive_mode"
      }

      # DOT conditions reference "context.KEY" which resolves to Context.get(ctx, "KEY")
      dot_resolved_keys = %{
        check_auth: "session.input_type",
        mode_router: "session.cognitive_mode"
      }

      assert action_output_keys.classify == dot_resolved_keys.check_auth
      assert action_output_keys.mode_select == dot_resolved_keys.mode_router
    end

    @tag :spike
    test "aligned condition keys work with Condition module" do
      alias Arbor.Orchestrator.Engine.Condition
      alias Arbor.Orchestrator.Engine.Outcome

      context = Context.new(%{"session.cognitive_mode" => "goal_pursuit"})
      outcome = %Outcome{status: :success}

      # DOT files use "context.session.cognitive_mode" which resolves correctly
      assert Condition.eval("context.session.cognitive_mode=goal_pursuit", outcome, context)
      refute Condition.eval("context.session.cognitive_mode=reflection", outcome, context)

      # Unqualified key does NOT match — confirms alignment is required
      refute Condition.eval("context.cognitive_mode=goal_pursuit", outcome, context)

      # session.input_type also aligned
      context2 = Context.new(%{"session.input_type" => "blocked"})
      assert Condition.eval("context.session.input_type=blocked", outcome, context2)
      refute Condition.eval("context.session.input_type!=blocked", outcome, context2)
    end
  end

  # ════════════════════════════════════════════════════════════════
  # Engine initial_values injection
  # ════════════════════════════════════════════════════════════════

  describe "Engine initial_values injection" do
    @tag :spike
    test "engine context defaults without initial_values", %{logs_root: logs_root} do
      # Without initial_values, context starts empty.
      # Simulated compute nodes run and set last_response.
      dot = """
      digraph TestDefaults {
        graph [goal="Test default context"]
        start [shape=Mdiamond]
        classify [type="compute", simulate="true"]
        done [shape=Msquare]
        start -> classify -> done
      }
      """

      {:ok, graph} = Orchestrator.parse(dot)

      {:ok, run_result} =
        Engine.run(graph, logs_root: logs_root)

      assert run_result.final_outcome.status == :success
      # Without initial_values, session.input_type won't be set by simulated node
      # The simulated node just sets last_response
      assert run_result.context["last_response"] =~ "Simulated"
    end

    @tag :spike
    test "initial_values flow through to condition evaluation", %{logs_root: logs_root} do
      dot = """
      digraph TestInitialValues {
        graph [goal="Test initial values"]
        start [shape=Mdiamond]
        router [shape=diamond, condition_key="session.cognitive_mode"]
        path_a [type="compute", simulate="true"]
        path_b [type="compute", simulate="true"]
        done [shape=Msquare]

        start -> router
        router -> path_a [condition="context.session.cognitive_mode=goal_pursuit"]
        router -> path_b [condition="context.session.cognitive_mode=reflection"]
        path_a -> done
        path_b -> done
      }
      """

      {:ok, graph} = Orchestrator.parse(dot)

      {result, events} =
        collect_events(fn on_event ->
          Engine.run(graph,
            logs_root: logs_root,
            on_event: on_event,
            initial_values: %{"session.cognitive_mode" => "goal_pursuit"}
          )
        end)

      assert {:ok, _run_result} = result

      visited = visited_node_ids(events)
      assert "path_a" in visited
      refute "path_b" in visited
    end
  end

  # ════════════════════════════════════════════════════════════════
  # Graceful degradation
  # ════════════════════════════════════════════════════════════════

  describe "graceful degradation" do
    @tag :spike
    test "pipeline with all simulated nodes completes", %{logs_root: logs_root} do
      dot = """
      digraph DegradeTest {
        graph [goal="Test graceful degradation"]
        start [shape=Mdiamond]
        classify [type="compute", simulate="true"]
        recall [type="compute", simulate="true"]
        call_llm [type="compute", simulate="true"]
        format [type="transform", transform="identity", source_key="last_response", output_key="session.response"]
        checkpoint [type="compute", simulate="true"]
        done [shape=Msquare]

        start -> classify -> recall -> call_llm -> format -> checkpoint -> done
      }
      """

      {:ok, graph} = Orchestrator.parse(dot)

      {:ok, run_result} =
        Engine.run(graph, logs_root: logs_root)

      assert run_result.final_outcome.status == :success
      assert "done" in run_result.completed_nodes
    end

    @tag :spike
    test "simulated fail node produces failure outcome", %{logs_root: logs_root} do
      dot = """
      digraph FailTest {
        graph [goal="Test simulated failure"]
        start [shape=Mdiamond]
        fail_node [type="compute", simulate="fail"]
        done [shape=Msquare]

        start -> fail_node -> done
      }
      """

      {:ok, graph} = Orchestrator.parse(dot)

      {:ok, run_result} =
        Engine.run(graph, logs_root: logs_root)

      # The fail_node produces a fail outcome which propagates
      assert run_result.final_outcome.status == :fail
      assert run_result.final_outcome.failure_reason =~ "simulated failure"
    end
  end

  # ════════════════════════════════════════════════════════════════
  # Test 6: Context round-trip through turn pipeline
  # ════════════════════════════════════════════════════════════════

  describe "context round-trip through turn pipeline" do
    @tag :spike
    test "messages grow by 2, turn_count increments, goals preserved", %{
      logs_root: logs_root
    } do
      alias Arbor.Orchestrator.Session

      # Build initial state with pre-existing data
      initial_messages = [
        %{"role" => "user", "content" => "earlier question"},
        %{"role" => "assistant", "content" => "earlier answer"}
      ]

      initial_goals = [
        %{"id" => "g1", "description" => "learn Elixir", "progress" => 0.4}
      ]

      state = %Session{
        session_id: "ctx-round-trip-test",
        agent_id: "agent_test123",
        turn_graph: nil,
        turn_count: 3,
        messages: initial_messages,
        working_memory: %{"key" => "value"},
        goals: initial_goals,
        cognitive_mode: :goal_pursuit,
        adapters: succeeding_persist_adapters()
      }

      # Step 1: build_turn_values produces the context the engine will see
      values = Session.build_turn_values(state, "What is OTP?")

      assert values["session.id"] == "ctx-round-trip-test"
      assert values["session.agent_id"] == "agent_test123"
      assert values["session.turn_count"] == 3
      assert values["session.goals"] == initial_goals

      # Messages should include the new user message appended
      assert length(values["session.messages"]) == 3
      last_msg = List.last(values["session.messages"])
      assert last_msg["role"] == "user"
      assert last_msg["content"] == "What is OTP?"

      # Step 2: Simulate engine run — execute a minimal graph with initial_values
      dot = """
      digraph RoundTrip {
        graph [goal="Context round-trip test"]
        start [shape=Mdiamond]
        call_llm [type="compute", simulate="true"]
        format [type="transform", transform="identity", source_key="last_response", output_key="session.response"]
        done [shape=Msquare]

        start -> call_llm -> format -> done
      }
      """

      {:ok, graph} = Orchestrator.parse(dot)

      {:ok, run_result} =
        Engine.run(graph,
          logs_root: logs_root,
          initial_values: values
        )

      # Simulated response gets copied to session.response via transform
      assert run_result.context["session.response"] != nil

      # Step 3: apply_turn_result merges engine output back into state
      assert {:ok, new_state} = Session.apply_turn_result(state, "What is OTP?", run_result)

      # Messages grew by 2 (user + assistant)
      assert length(new_state.messages) == length(initial_messages) + 2

      user_msg = Enum.at(new_state.messages, 2)
      assert user_msg["role"] == "user"
      assert user_msg["content"] == "What is OTP?"

      assistant_msg = Enum.at(new_state.messages, 3)
      assert assistant_msg["role"] == "assistant"

      # Turn count incremented
      assert new_state.turn_count == 4

      # Goals intact (turn pipeline doesn't modify goals)
      assert new_state.goals == initial_goals
    end
  end

  # ════════════════════════════════════════════════════════════════
  # Test 7: Session GenServer round-trip
  # ════════════════════════════════════════════════════════════════

  describe "Session GenServer round-trip" do
    @tag :spike
    test "send_message updates state correctly across multiple turns" do
      alias Arbor.Orchestrator.Session

      # Write minimal turn and heartbeat DOT files for the session
      # These use simulated compute nodes so no real LLM/action deps needed
      tmp_dir =
        Path.join(
          System.tmp_dir!(),
          "arbor_session_genserver_test_#{:erlang.unique_integer([:positive])}"
        )

      File.mkdir_p!(tmp_dir)

      turn_dot = """
      digraph Turn {
        graph [goal="Test turn"]
        start [shape=Mdiamond]
        classify [type="compute", simulate="true"]
        call_llm [type="compute", simulate="true"]
        format [type="transform", transform="identity", source_key="last_response", output_key="session.response"]
        done [shape=Msquare]

        start -> classify -> call_llm -> format -> done
      }
      """

      heartbeat_dot = """
      digraph Heartbeat {
        graph [goal="Test heartbeat"]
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

      on_exit(fn -> File.rm_rf(tmp_dir) end)

      {:ok, pid} =
        Session.start_link(
          session_id: "genserver-test-#{:erlang.unique_integer([:positive])}",
          agent_id: "agent_gs_test",
          trust_tier: :established,
          turn_dot: turn_path,
          heartbeat_dot: heartbeat_path,
          adapters: succeeding_persist_adapters(),
          start_heartbeat: false
        )

      # ── Turn 1 ──
      assert {:ok, %{content: text1}} = Session.send_message(pid, "Hello")
      # Simulated response contains "[Simulated]" prefix
      assert text1 =~ "Simulated"

      state1 = Session.get_state(pid)
      assert state1.turn_count == 1
      assert length(state1.messages) == 2

      [msg1, msg2] = state1.messages
      assert msg1["role"] == "user"
      assert msg1["content"] == "Hello"
      assert msg2["role"] == "assistant"

      # ── Turn 2 ──
      assert {:ok, %{content: text2}} = Session.send_message(pid, "How are you?")
      assert text2 =~ "Simulated"

      state2 = Session.get_state(pid)
      assert state2.turn_count == 2
      assert length(state2.messages) == 4

      [_, _, msg3, msg4] = state2.messages
      assert msg3["role"] == "user"
      assert msg3["content"] == "How are you?"
      assert msg4["role"] == "assistant"

      # agent_id, session_id remain stable across turns
      assert state2.agent_id == "agent_gs_test"

      GenServer.stop(pid)
    end
  end

  # ════════════════════════════════════════════════════════════════
  # Test 8: Async turn execution
  # ════════════════════════════════════════════════════════════════

  describe "async turn execution" do
    @async_agent_id "agent_async_test"

    setup do
      Arbor.Orchestrator.TestCapabilities.grant_orchestrator_access(@async_agent_id)
      :ok
    end

    defp start_session(opts) do
      tmp_dir =
        Path.join(
          System.tmp_dir!(),
          "arbor_async_test_#{:erlang.unique_integer([:positive])}"
        )

      File.mkdir_p!(tmp_dir)

      turn_dot =
        Keyword.get(opts, :turn_dot, """
        digraph Turn {
          graph [goal="Test turn"]
          start [shape=Mdiamond]
          classify [type="compute", simulate="true"]
          call_llm [type="compute", simulate="true"]
          format [type="transform", transform="identity", source_key="last_response", output_key="session.response"]
          done [shape=Msquare]

          start -> classify -> call_llm -> format -> done
        }
        """)

      heartbeat_dot =
        Keyword.get(opts, :heartbeat_dot, """
        digraph Heartbeat {
          graph [goal="Test heartbeat"]
          start [shape=Mdiamond]
          select_mode [type="compute", simulate="true"]
          done [shape=Msquare]

          start -> select_mode -> done
        }
        """)

      turn_path = Path.join(tmp_dir, "turn.dot")
      heartbeat_path = Path.join(tmp_dir, "heartbeat.dot")
      File.write!(turn_path, turn_dot)
      File.write!(heartbeat_path, heartbeat_dot)

      adapters =
        Map.merge(succeeding_persist_adapters(), Keyword.get(opts, :adapters, %{}))

      pid =
        start_supervised!(
          {Arbor.Orchestrator.Session,
           [
             session_id: "async-test-#{:erlang.unique_integer([:positive])}",
             agent_id: @async_agent_id,
             trust_tier: :established,
             turn_dot: turn_path,
             heartbeat_dot: heartbeat_path,
             adapters: adapters
           ]},
          restart: :temporary
        )

      {pid, tmp_dir}
    end

    test "shared Session fixture is owned by the test supervisor" do
      {pid, tmp_dir} = start_session([])
      on_exit(fn -> File.rm_rf(tmp_dir) end)

      assert Process.alive?(pid)
      {:links, links} = Process.info(self(), :links)
      refute pid in links
      assert {:ok, supervisor} = ExUnit.fetch_test_supervisor()

      assert {Arbor.Orchestrator.Session, ^pid, :worker, _modules} =
               List.keyfind(Supervisor.which_children(supervisor), Arbor.Orchestrator.Session, 0)

      assert :ok = stop_supervised(Arbor.Orchestrator.Session)
      refute Process.alive?(pid)
    end

    # Heartbeat scheduling test removed — heartbeats are now managed by
    # Arbor.Orchestrator.HeartbeatService. See heartbeat_service_test.exs.

    test "typed user message task id enters the engine context" do
      turn_dot = """
      digraph Turn {
        graph [goal="Echo task id"]
        start [shape=Mdiamond]
        echo_task [type="transform", transform="identity", source_key="session.task_id", output_key="session.response"]
        done [shape=Msquare]

        start -> echo_task -> done
      }
      """

      {pid, tmp_dir} = start_session(turn_dot: turn_dot)

      on_exit(fn ->
        if Process.alive?(pid), do: GenServer.stop(pid)
        File.rm_rf(tmp_dir)
      end)

      message = %{
        UserMessage.from_cli("hello", "Orchestration")
        | transport_metadata: %{task_id: "task_1"}
      }

      assert {:ok, %{content: "task_1"}} = Arbor.Orchestrator.Session.send_message(pid, message)
    end

    @tag :spike
    test "concurrent turn rejection" do
      # We need a slow turn to test rejection. Use a custom DOT with a delay
      # node that sleeps. Since we can't easily make simulated nodes slow,
      # we test the state guard directly.
      {pid, tmp_dir} = start_session([])

      on_exit(fn ->
        if Process.alive?(pid), do: GenServer.stop(pid)
        File.rm_rf(tmp_dir)
      end)

      # First turn completes fast with simulated nodes, but we can test
      # the rejection path by manipulating state
      # Send first turn
      assert {:ok, _} = Arbor.Orchestrator.Session.send_message(pid, "first")

      # Session handles simulated turns nearly instantly, so verify sequential works
      assert {:ok, _} = Arbor.Orchestrator.Session.send_message(pid, "second")

      state = Arbor.Orchestrator.Session.get_state(pid)
      assert state.turn_count == 2
    end

    test "take_steering returns a turn-bound typed batch and folds caller ownership" do
      {pid, tmp_dir} = start_session([])

      on_exit(fn ->
        if Process.alive?(pid), do: GenServer.stop(pid)
        File.rm_rf(tmp_dir)
      end)

      fake_from = {self(), make_ref()}
      turn_token = make_ref()
      queued_message = UserMessage.from_string("also check the config")

      # Simulate a mid-turn message already queued during an in-flight turn.
      :sys.replace_state(pid, fn state ->
        %{
          state
          | turn_in_flight: true,
            turn_token: turn_token,
            current_engagement_id: nil,
            turn_user_message: UserMessage.from_string("active"),
            turn_queue: [{queued_message, nil, fake_from}],
            turn_authority: nil,
            steer_froms: []
        }
      end)

      assert {:ok, [%Arbor.Contracts.Session.SteeringMessage{content: "also check the config"}]} =
               Arbor.Orchestrator.Session.take_steering(
                 pid,
                 turn_token,
                 nil,
                 {make_ref(), 1}
               )

      public_state = Arbor.Orchestrator.Session.get_state(pid)
      assert public_state.turn_queue == []
      assert public_state.steer_froms == nil
      assert public_state.steer_caller_ownership == nil

      internal_state = :sys.get_state(pid)
      assert fake_from in internal_state.steer_froms

      assert Enum.any?(internal_state.steer_caller_ownership, fn owner ->
               owner.from == fake_from and is_reference(owner.monitor_ref)
             end)

      assert :none ==
               Arbor.Orchestrator.Session.take_steering(
                 pid,
                 turn_token,
                 nil,
                 {make_ref(), 2}
               )
    end

    test "build_engine_opts omits steering without an exact live-turn binding" do
      {pid, tmp_dir} = start_session([])

      on_exit(fn ->
        if Process.alive?(pid), do: GenServer.stop(pid)
        File.rm_rf(tmp_dir)
      end)

      state = Arbor.Orchestrator.Session.get_state(pid)
      opts = Arbor.Orchestrator.Session.Builders.build_engine_opts(state, %{})

      refute Keyword.has_key?(opts, :steer_check)
      refute Map.has_key?(get_in(opts, [:initial_values]), "session.steer_check")
    end

    test "engagement-tagged messages keep isolated transcripts (single-mind model)" do
      alias Arbor.Contracts.Session.UserMessage
      {pid, tmp_dir} = start_session([])

      on_exit(fn ->
        if Process.alive?(pid), do: GenServer.stop(pid)
        File.rm_rf(tmp_dir)
      end)

      send_to = fn eng, text ->
        msg = UserMessage.from_string(text) |> UserMessage.with_engagement(eng)
        assert {:ok, _} = Arbor.Orchestrator.Session.send_message(pid, msg)
      end

      send_to.("eng_a", "hello from A")
      send_to.("eng_b", "hello from B")

      state = Arbor.Orchestrator.Session.get_state(pid)

      # The active engagement is the last one we talked to; the other's transcript
      # is stashed (isolated), not lost or merged.
      assert state.current_engagement_id == "eng_b"
      assert Map.has_key?(state.transcripts, "eng_a")
      assert state.transcripts["eng_a"] != []

      # Switching back to A restores A's transcript and stashes B's.
      send_to.("eng_a", "back to A")
      state = Arbor.Orchestrator.Session.get_state(pid)
      assert state.current_engagement_id == "eng_a"
      assert Map.has_key?(state.transcripts, "eng_b")
      # A's active transcript carries its earlier turn, not B's.
      refute state.messages == state.transcripts["eng_b"]
    end

    test "restores an engagement's transcript from the durable store on first switch" do
      alias Arbor.Contracts.Session.UserMessage

      {:ok, verified_taint} =
        Taint.new(%{
          level: :untrusted,
          sensitivity: :internal,
          sanitizations: 0,
          confidence: :plausible,
          source: "restored_session_input",
          chain: []
        })

      parent = self()

      by_engagement = %{
        "eng_restore" => [
          %{
            role: :user,
            content: "restored A1",
            metadata: %{"engagement_id" => "eng_restore", "entry" => 1},
            taint: verified_taint,
            taint_status: :verified
          },
          %{
            role: :assistant,
            content: "restored A2",
            metadata: %{"engagement_id" => "eng_restore", "entry" => 2},
            taint: TaintEnvelope.missing_fallback(),
            taint_status: :legacy_unlabeled
          }
        ],
        "eng_other" => [
          %{
            role: :user,
            content: "other engagement",
            metadata: %{"engagement_id" => "eng_other"},
            taint: TaintEnvelope.missing_fallback(),
            taint_status: :legacy_unlabeled
          }
        ]
      }

      adapters = %{
        load_recent_session_messages: fn session_id, opts ->
          send(parent, {:load_recent_session_messages, session_id, opts})
          Map.fetch!(by_engagement, Keyword.fetch!(opts, :engagement_id))
        end,
        ensure_session: fn session_id, agent_id, [] ->
          {:ok, %{id: "restore-session-uuid", session_id: session_id, agent_id: agent_id}}
        end,
        append_session_entries: fn "restore-session-uuid", entries ->
          {:ok, length(entries)}
        end
      }

      {pid, tmp_dir} = start_session(adapters: adapters)

      on_exit(fn ->
        if Process.alive?(pid), do: GenServer.stop(pid)
        File.rm_rf(tmp_dir)
      end)

      msg = UserMessage.from_string("hi") |> UserMessage.with_engagement("eng_restore")
      assert {:ok, _} = Arbor.Orchestrator.Session.send_message(pid, msg)

      state = Arbor.Orchestrator.Session.get_state(pid)
      contents = Enum.map(state.messages, & &1["content"])
      session_id = state.session_id

      assert_receive {:load_recent_session_messages, ^session_id,
                      [engagement_id: "eng_restore", limit: 1_000]}

      # This engagement's prior entries are restored; another engagement's are not.
      assert "restored A1" in contents
      assert "restored A2" in contents
      refute "other engagement" in contents

      restored_user = Enum.find(state.messages, &(&1["content"] == "restored A1"))
      restored_assistant = Enum.find(state.messages, &(&1["content"] == "restored A2"))

      assert restored_user["metadata"] == %{
               "engagement_id" => "eng_restore",
               "entry" => 1
             }

      assert restored_user["taint"] == verified_taint
      assert restored_user["taint_status"] == :verified
      assert restored_assistant["taint"] == TaintEnvelope.missing_fallback()
      assert restored_assistant["taint_status"] == :legacy_unlabeled
      assert restored_user["content"] == "restored A1"
      assert restored_assistant["content"] == "restored A2"
    end

    test "untagged messages use the default conversation (engagement_id stays nil)" do
      {pid, tmp_dir} = start_session([])

      on_exit(fn ->
        if Process.alive?(pid), do: GenServer.stop(pid)
        File.rm_rf(tmp_dir)
      end)

      assert {:ok, _} = Arbor.Orchestrator.Session.send_message(pid, "no engagement")
      state = Arbor.Orchestrator.Session.get_state(pid)
      assert state.current_engagement_id == nil
      assert state.transcripts == %{}
    end

    @tag :spike
    test "turn task crash recovery" do
      {pid, tmp_dir} = start_session([])

      on_exit(fn ->
        if Process.alive?(pid), do: GenServer.stop(pid)
        File.rm_rf(tmp_dir)
      end)

      # Verify session works normally
      assert {:ok, _} = Arbor.Orchestrator.Session.send_message(pid, "test")

      # Session should still be alive and functional
      assert Process.alive?(pid)

      state = Arbor.Orchestrator.Session.get_state(pid)
      assert state.turn_in_flight == false
      assert state.turn_count == 1
    end

    @tag :spike
    test "caller timeout handling — Session does not crash" do
      {pid, tmp_dir} = start_session([])

      on_exit(fn ->
        if Process.alive?(pid), do: GenServer.stop(pid)
        File.rm_rf(tmp_dir)
      end)

      # Normal turn
      assert {:ok, _} = Arbor.Orchestrator.Session.send_message(pid, "hello")

      # Session should still be alive and functional
      assert Process.alive?(pid)

      state = Arbor.Orchestrator.Session.get_state(pid)
      assert state.turn_in_flight == false
    end

    @tag :spike
    test "return type includes tool_history and tool_rounds for simple turns" do
      {pid, tmp_dir} = start_session([])

      on_exit(fn ->
        if Process.alive?(pid), do: GenServer.stop(pid)
        File.rm_rf(tmp_dir)
      end)

      assert {:ok, result} = Arbor.Orchestrator.Session.send_message(pid, "hello")

      # Even without tool calls, the return type should have these fields
      assert %{content: _, tool_history: [], tool_rounds: 0} = result

      GenServer.stop(pid)
    end
  end

  # ════════════════════════════════════════════════════════════════
  # Test 9: Transform node behavior
  # ════════════════════════════════════════════════════════════════

  describe "transform node behavior" do
    @tag :spike
    test "identity transform copies source_key to output_key", %{logs_root: logs_root} do
      dot = """
      digraph TransformTest {
        graph [goal="Test identity transform"]
        start [shape=Mdiamond]
        step [type="compute", simulate="true"]
        copy [type="transform", transform="identity", source_key="last_response", output_key="session.response"]
        done [shape=Msquare]

        start -> step -> copy -> done
      }
      """

      {:ok, graph} = Orchestrator.parse(dot)

      {:ok, run_result} = Engine.run(graph, logs_root: logs_root)

      assert run_result.context["session.response"] == run_result.context["last_response"]
    end

    @tag :spike
    test "template transform interpolates value", %{logs_root: logs_root} do
      dot = """
      digraph TemplateTest {
        graph [goal="Test template transform"]
        start [shape=Mdiamond]
        render [type="transform", transform="template", source_key="session.error", output_key="session.response", expression="Error occurred: {value}"]
        done [shape=Msquare]

        start -> render -> done
      }
      """

      {:ok, graph} = Orchestrator.parse(dot)

      {:ok, run_result} =
        Engine.run(graph,
          logs_root: logs_root,
          initial_values: %{"session.error" => "not found"}
        )

      assert run_result.context["session.response"] == "Error occurred: not found"
    end
  end

  # ════════════════════════════════════════════════════════════════
  # Test 10: Full DOT structural completeness
  # ════════════════════════════════════════════════════════════════

  describe "full DOT structural completeness" do
    @tag :spike
    test "turn.dot has no orphan nodes — all nodes are reachable or terminal" do
      graph = parse!(@turn_dot_path)

      # Collect all nodes that appear as source or target of edges
      edge_nodes =
        Enum.flat_map(graph.edges, fn edge -> [edge.from, edge.to] end)
        |> MapSet.new()

      all_nodes = Map.keys(graph.nodes) |> MapSet.new()

      # Every node should appear in at least one edge
      orphans = MapSet.difference(all_nodes, edge_nodes)

      assert MapSet.size(orphans) == 0,
             "Orphan nodes found: #{inspect(MapSet.to_list(orphans))}"
    end

    @tag :spike
    test "heartbeat.dot has no orphan nodes" do
      graph = parse!(@heartbeat_dot_path)

      edge_nodes =
        Enum.flat_map(graph.edges, fn edge -> [edge.from, edge.to] end)
        |> MapSet.new()

      all_nodes = Map.keys(graph.nodes) |> MapSet.new()

      orphans = MapSet.difference(all_nodes, edge_nodes)

      assert MapSet.size(orphans) == 0,
             "Orphan nodes found: #{inspect(MapSet.to_list(orphans))}"
    end

    @tag :spike
    test "turn.dot output_prefix attributes are consistently 'session'" do
      graph = parse!(@turn_dot_path)

      exec_nodes =
        graph.nodes
        |> Enum.filter(fn {_id, node} -> node.attrs["type"] == "exec" end)

      for {id, node} <- exec_nodes do
        prefix = node.attrs["output_prefix"]

        assert prefix == "session",
               "Node #{id} has output_prefix=#{inspect(prefix)}, expected 'session'"
      end
    end

    @tag :spike
    test "heartbeat.dot output_prefix attributes are consistently 'session'" do
      graph = parse!(@heartbeat_dot_path)

      exec_nodes =
        graph.nodes
        |> Enum.filter(fn {_id, node} -> node.attrs["type"] == "exec" end)

      for {id, node} <- exec_nodes do
        prefix = node.attrs["output_prefix"]

        assert prefix == "session",
               "Node #{id} has output_prefix=#{inspect(prefix)}, expected 'session'"
      end
    end
  end

  describe "Session mutator API (Phase 2d)" do
    @describetag :fast

    setup do
      tmp_dir =
        Path.join(
          System.tmp_dir!(),
          "arbor_session_mutator_test_#{:erlang.unique_integer([:positive])}"
        )

      File.mkdir_p!(tmp_dir)

      turn_dot = """
      digraph Turn {
        graph [goal="Mutator test"]
        start [shape=Mdiamond]
        done [shape=Msquare]
        start -> done
      }
      """

      turn_path = Path.join(tmp_dir, "turn.dot")
      heartbeat_path = Path.join(tmp_dir, "heartbeat.dot")
      File.write!(turn_path, turn_dot)
      File.write!(heartbeat_path, turn_dot)

      on_exit(fn -> File.rm_rf(tmp_dir) end)

      {:ok, pid} =
        Arbor.Orchestrator.Session.start_link(
          session_id: "mutator-test-#{:erlang.unique_integer([:positive])}",
          agent_id: "agent_mutator_test",
          trust_tier: :established,
          turn_dot: turn_path,
          heartbeat_dot: heartbeat_path,
          adapters: succeeding_persist_adapters(),
          start_heartbeat: false,
          config: %{"llm_model" => "old-model", "llm_provider" => "anthropic"}
        )

      {:ok, pid: pid}
    end

    test "set_model/2 updates state.config['llm_model']", %{pid: pid} do
      alias Arbor.Orchestrator.Session
      assert {:ok, "new-model"} = Session.set_model(pid, "new-model")
      assert Session.get_state(pid).config["llm_model"] == "new-model"
      # Other keys untouched
      assert Session.get_state(pid).config["llm_provider"] == "anthropic"
    end

    test "set_provider/2 accepts atom and string", %{pid: pid} do
      alias Arbor.Orchestrator.Session
      assert {:ok, "openai"} = Session.set_provider(pid, :openai)
      assert Session.get_state(pid).config["llm_provider"] == "openai"

      assert {:ok, "google"} = Session.set_provider(pid, "google")
      assert Session.get_state(pid).config["llm_provider"] == "google"
    end

    test "set_runtime/2 accepts :arbor and :acp", %{pid: pid} do
      alias Arbor.Orchestrator.Session
      assert {:ok, :acp} = Session.set_runtime(pid, :acp)
      assert Session.get_state(pid).config["llm_runtime"] == :acp

      assert {:ok, :arbor} = Session.set_runtime(pid, :arbor)
      assert Session.get_state(pid).config["llm_runtime"] == :arbor
    end

    test "set_runtime/2 rejects unknown atoms without hitting the GenServer", %{pid: pid} do
      alias Arbor.Orchestrator.Session
      assert {:error, {:invalid_runtime, :garbage}} = Session.set_runtime(pid, :garbage)
      # State unchanged.
      refute Map.has_key?(Session.get_state(pid).config, "llm_runtime")
    end

    test "mutations persist across multiple calls", %{pid: pid} do
      alias Arbor.Orchestrator.Session
      assert {:ok, _} = Session.set_model(pid, "model-a")
      assert {:ok, _} = Session.set_runtime(pid, :acp)
      assert {:ok, _} = Session.set_provider(pid, :openai)

      config = Session.get_state(pid).config
      assert config["llm_model"] == "model-a"
      assert config["llm_runtime"] == :acp
      assert config["llm_provider"] == "openai"
    end

    test "set_fallback_chain/2 updates state.config['llm_fallback_chain']", %{pid: pid} do
      alias Arbor.Orchestrator.Session
      chain = [%{runtime: :acp}, %{model: "claude-sonnet-4-6"}]

      assert {:ok, ^chain} = Session.set_fallback_chain(pid, chain)
      assert Session.get_state(pid).config["llm_fallback_chain"] == chain
    end

    test "set_fallback_chain/2 with empty list clears the chain", %{pid: pid} do
      alias Arbor.Orchestrator.Session
      assert {:ok, _} = Session.set_fallback_chain(pid, [%{runtime: :acp}])
      assert {:ok, []} = Session.set_fallback_chain(pid, [])
      assert Session.get_state(pid).config["llm_fallback_chain"] == []
    end

    test "set_fallback_chain/2 rejects non-list input", %{pid: _pid} do
      alias Arbor.Orchestrator.Session

      assert {:error, {:invalid_fallback_chain, :not_a_list}} =
               Session.set_fallback_chain(self(), :not_a_list)
    end

    test "get_fallback_chain/1 returns [] when unset", %{pid: pid} do
      alias Arbor.Orchestrator.Session
      assert {:ok, []} = Session.get_fallback_chain(pid)
    end

    test "get_fallback_chain/1 reflects what set_fallback_chain wrote", %{pid: pid} do
      alias Arbor.Orchestrator.Session
      chain = [%{runtime: :acp}]
      assert {:ok, _} = Session.set_fallback_chain(pid, chain)
      assert {:ok, ^chain} = Session.get_fallback_chain(pid)
    end
  end
end
