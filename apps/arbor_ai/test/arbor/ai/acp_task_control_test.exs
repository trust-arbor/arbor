defmodule Arbor.AI.AcpTaskControlTest do
  use ExUnit.Case, async: false

  alias Arbor.AI
  alias Arbor.AI.AcpManaged.SessionRegistry
  alias Arbor.AI.AcpSession
  alias Arbor.Signals
  alias Arbor.Signals.Signal
  alias Arbor.Signals.TestSupport.Runtime, as: SignalsRuntime

  @moduletag :fast

  setup_all do
    # Signals.subscribe/3 only accepts the bus that is a child of the signals
    # application supervisor. An ExUnit-supervised bus is registered by name
    # and still returns :unauthorized. A prior test can stop the application,
    # so bring that supervisor back before attaching the local children.
    {:ok, _} = Application.ensure_all_started(:arbor_kernel_runtime)
    :ok = SignalsRuntime.ensure_supervised_local_runtime!()
    :ok
  end

  defmodule FakeClient do
    @moduledoc false

    def start_link(opts), do: Agent.start_link(fn -> Keyword.put(opts, :cancelled?, false) end)

    def new_session(_client, _cwd, _opts), do: {:ok, %{"sessionId" => "same-session"}}
    def load_session(_client, id, _cwd, _opts), do: {:ok, %{"sessionId" => id}}
    def set_config_option(_client, _session_id, _key, _value), do: :ok

    def disconnect(client) do
      opts = Agent.get(client, & &1)

      if opts[:disconnect_mode] == :report_cancel_state do
        send(opts[:test_pid], {:disconnect_cancel_state, client, opts[:cancelled?]})
      end

      send(opts[:test_pid], {:disconnected, client})
      Agent.stop(client, :normal)
    end

    def cancel(client, session_id) do
      opts = Agent.get(client, & &1)

      case opts[:cancel_mode] do
        :gated ->
          send(opts[:test_pid], {:cancel_started, self(), client, session_id})

          receive do
            :release_cancel ->
              Agent.update(client, &Keyword.put(&1, :cancelled?, true))
              send(opts[:test_pid], {:cancelled, client, session_id})
              :ok
          end

        :stall ->
          send(opts[:test_pid], {:cancel_stalled, self(), client, session_id})
          Process.sleep(:infinity)

        _other ->
          send(opts[:test_pid], {:cancelled, client, session_id})
          :ok
      end
    end

    def prompt(client, session_id, content, prompt_opts) do
      opts = Agent.get(client, & &1)
      send(opts[:test_pid], {:prompt_started, self(), client, session_id, content})

      if opts[:report_prompt_budget?] do
        send(
          opts[:test_pid],
          {:prompt_budget, self(), session_id, content, prompt_opts[:deadline_ms],
           prompt_opts[:timeout]}
        )
      end

      receive do
        {:release, result} -> result
      after
        5_000 -> {:error, :fake_timeout}
      end
    end
  end

  defmodule ControlSession do
    @moduledoc false

    def deliver_task_control(pid, control, _opts) do
      send(pid, {:managed_control, control})
      {:ok, :queued, :same_session_follow_up}
    end
  end

  defmodule CaptureSink do
    @moduledoc false
    @parent_key {__MODULE__, :parent}

    def set_parent(pid), do: :persistent_term.put(@parent_key, pid)
    def clear_parent, do: :persistent_term.erase(@parent_key)

    def append(mode, turn) do
      parent = :persistent_term.get(@parent_key)
      send(parent, {:transcript_sink_turn, self(), turn})

      case mode do
        :ok ->
          {:ok, descriptor(turn)}

        :fail ->
          {:error, :disk_unavailable}

        :stall ->
          Process.sleep(:infinity)

        :gated ->
          receive do
            :ack_durable -> {:ok, descriptor(turn)}
          end
      end
    end

    defp descriptor(turn) do
      seen = get_in(turn, ["execution", "capture_index"]) + 1

      %{
        "path" => "/tmp/acp-task-control-transcript.json",
        "sha256" => String.duplicate("a", 64),
        "byte_size" => 1_024,
        "turns_retained" => seen,
        "turns_seen" => seen,
        "turns_omitted" => 0,
        "turns_truncated" => false,
        "aggregate_truncated" => false,
        "schema_version" => 1,
        "task_id" => "task-1"
      }
    end
  end

  setup do
    original = Application.get_env(:arbor_ai, :acp_client_module)
    Application.put_env(:arbor_ai, :acp_client_module, FakeClient)
    CaptureSink.set_parent(self())

    on_exit(fn ->
      if original,
        do: Application.put_env(:arbor_ai, :acp_client_module, original),
        else: Application.delete_env(:arbor_ai, :acp_client_module)

      CaptureSink.clear_parent()
    end)

    :ok
  end

  defp start_session(client_opts \\ []) do
    {:ok, session} =
      AcpSession.start_link(
        provider: :test,
        agent_id: "agent-test",
        owner: nil,
        client_opts: Keyword.put_new(client_opts, :test_pid, self())
      )

    # start_link returns after init; :start_client still runs in handle_continue.
    # send_message while status is :starting replies {:error, {:not_ready, :starting}}
    # and never calls FakeClient.prompt — a ~50% 100ms assert_receive miss.
    # await_ready is a GenServer.call, so it waits for continue to finish.
    assert :ok = AcpSession.await_ready(session)

    on_exit(fn -> close_session(session) end)
    session
  end

  defp close_session(session) do
    if Process.alive?(session) do
      previous_client = Application.get_env(:arbor_ai, :acp_client_module)
      Application.put_env(:arbor_ai, :acp_client_module, FakeClient)

      try do
        AcpSession.close(session)
      catch
        :exit, _reason -> :ok
      after
        if previous_client,
          do: Application.put_env(:arbor_ai, :acp_client_module, previous_client),
          else: Application.delete_env(:arbor_ai, :acp_client_module)
      end
    end
  end

  defp control(id, message),
    do: %{"control_id" => id, "message" => message, "task_id" => "task-1"}

  defp capture_opts(mode, extra \\ []) do
    Keyword.merge(
      [
        transcript_sink: {CaptureSink, :append, [mode]},
        transcript_execution_id: "exec_task_control_capture",
        transcript_sink_timeout_ms: 100,
        timeout: 1_000
      ],
      extra
    )
  end

  defp claude_spend_limit_result do
    text =
      "You've hit your monthly spend limit · raise it at claude.ai/settings/usage?from=cc_cli_limit_message"

    raw_result = %{
      "type" => "result",
      "subtype" => "success",
      "is_error" => true,
      "terminal_reason" => "api_error",
      "api_error_status" => 429,
      "stop_reason" => "stop_sequence",
      "session_id" => "claude-provider-session",
      "total_cost_usd" => 0,
      "usage" => %{
        "input_tokens" => 0,
        "output_tokens" => 0,
        "cache_read_input_tokens" => 0,
        "cache_creation_input_tokens" => 0
      },
      "result" => text
    }

    state = %ExMCP.ACP.Adapters.ClaudeSDK{
      pending_prompt_id: "prompt-spend-limit",
      session_id: "claude-provider-session"
    }

    {messages, [], _state} =
      ExMCP.ACP.Adapters.ClaudeSDK.Mapper.reduce_message(raw_result, state)

    response =
      messages
      |> Enum.find(&(&1["id"] == "prompt-spend-limit"))
      |> Map.fetch!("result")

    update =
      messages
      |> Enum.find(&(get_in(&1, ["params", "update", "sessionUpdate"]) == "agent_message_chunk"))
      |> get_in(["params", "update"])

    {response, update, text}
  end

  defp subscribe_to_task_control_signals do
    test_pid = self()

    {:ok, subscription_id} =
      Signals.subscribe(
        "agent.*",
        fn %Signal{type: type} = signal ->
          if String.starts_with?(Atom.to_string(type), "acp_task_control_") do
            send(test_pid, {:task_control_signal, signal})
          end

          :ok
        end,
        async: false
      )

    on_exit(fn -> Signals.unsubscribe(subscription_id) end)
  end

  defp assert_durable_control_signal(type, control_id, status, reason) do
    assert_receive {:task_control_signal, %Signal{type: ^type, data: data}}, 1_000
    assert data.control_id == control_id
    assert data.task_id == "task-1"
    assert data.agent_id == "agent-test"
    assert data.session_id in [nil, "same-session"]
    assert data.provider == :test
    assert data.mode == :same_session_follow_up
    assert data.status == status
    assert data.reason == reason
    assert data.permanent == true
    refute Map.has_key?(data, :message)
    refute Map.has_key?(data, :session_pid)
    refute Enum.any?(Map.values(data), &is_pid/1)
    data
  end

  defp install_pending_timeout_settlement(session, control_id) do
    ref = make_ref()
    session_id = "pending-#{control_id}"

    terminal_control = %{
      control_id: control_id,
      message: "must-not-run",
      task_id: "task-1",
      status: :not_delivered,
      reason: :provider_prompt_timed_out_before_delivery
    }

    settlement = %{
      kind: :timeout,
      control_events: [
        {
          :acp_task_control_not_delivered,
          terminal_control,
          :provider_prompt_timed_out_before_delivery
        }
      ]
    }

    :sys.replace_state(session, fn state ->
      %{
        state
        | session_id: session_id,
          last_session_id: session_id,
          status: :recovery_required,
          task_controls: Map.put(state.task_controls, control_id, terminal_control),
          task_control_history_order: state.task_control_history_order ++ [control_id],
          pending_settlements: %{ref => settlement},
          pending_settlement_order: [ref]
      }
    end)

    {ref, session_id}
  end

  defp subscribe_to_settlement_signals(session_id) do
    test_pid = self()

    {:ok, subscription_id} =
      Signals.subscribe(
        "agent.*",
        fn %Signal{type: type, data: data} = signal ->
          if Map.get(data, :session_id) == session_id and
               type in [
                 :acp_task_control_not_delivered,
                 :acp_session_error,
                 :acp_session_closed
               ] do
            send(test_pid, {:settlement_signal, signal})
          end

          :ok
        end,
        async: false
      )

    on_exit(fn -> Signals.unsubscribe(subscription_id) end)
  end

  defp assert_timeout_settlement_once(control_id, close_expected? \\ false) do
    assert_receive {:settlement_signal,
                    %Signal{
                      type: :acp_task_control_not_delivered,
                      data: %{control_id: ^control_id}
                    }},
                   1_000

    assert_receive {:settlement_signal,
                    %Signal{type: :acp_session_error, data: %{error: :timeout}}},
                   1_000

    if close_expected? do
      assert_receive {:settlement_signal, %Signal{type: :acp_session_closed}}, 1_000
    end

    refute_receive {:settlement_signal, %Signal{type: :acp_task_control_not_delivered}},
                   50

    refute_receive {:settlement_signal, %Signal{type: :acp_session_error}}, 50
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

  test "source sink captures initial and queued follow-up prompts separately in order" do
    session = start_session()
    caller = Task.async(fn -> AcpSession.send_message(session, "initial", capture_opts(:ok)) end)

    assert_receive {:prompt_started, initial_worker, client, "same-session", "initial"}

    assert {:ok, :queued, :same_session_follow_up} =
             AcpSession.deliver_task_control(session, control("capture-1", "follow-up"))

    send(initial_worker, {:release, {:ok, %{"text" => "initial-response"}}})

    assert_receive {:transcript_sink_turn, _sink_worker, initial_turn}
    assert initial_turn["execution"]["capture_index"] == 0
    assert initial_turn["prompt"]["kind"] == "initial"
    assert initial_turn["prompt"]["content"]["text"] == "initial"
    assert initial_turn["terminal"]["response"]["text"] == "initial-response"
    assert initial_turn["stream_tail"]["events_seen"] == 0

    assert_receive {:prompt_started, follow_worker, ^client, "same-session", "follow-up"}
    send(follow_worker, {:release, {:ok, %{"text" => "follow-response"}}})

    assert_receive {:transcript_sink_turn, _sink_worker, follow_turn}
    assert follow_turn["execution"]["capture_index"] == 1
    assert follow_turn["prompt"]["kind"] == "task_control"
    assert follow_turn["prompt"]["control_id"]["text"] == "capture-1"
    assert follow_turn["prompt"]["content"]["text"] == "follow-up"
    assert follow_turn["terminal"]["response"]["text"] == "follow-response"
    assert follow_turn["turn_id"] != initial_turn["turn_id"]

    assert {:ok, result} = Task.await(caller)
    assert result["text"] == "follow-response"
    assert result["transcript"]["turns_seen"] == 2
    refute Map.has_key?(result, "stream_tail")
  end

  test "controls arriving during durability acknowledgement run as same-session follow-ups" do
    session = start_session()

    caller =
      Task.async(fn ->
        AcpSession.send_message(
          session,
          "initial",
          capture_opts(:gated, timeout: 2_000, transcript_sink_timeout_ms: 1_000)
        )
      end)

    assert_receive {:prompt_started, initial_worker, client, "same-session", "initial"}
    send(initial_worker, {:release, {:ok, %{"text" => "initial-response"}}})

    assert_receive {:transcript_sink_turn, initial_sink_worker, initial_turn}
    assert initial_turn["execution"]["capture_index"] == 0

    control_delivery =
      Task.async(fn ->
        AcpSession.deliver_task_control(
          session,
          control("during-durability", "follow-up"),
          timeout: 1_000
        )
      end)

    assert eventually(fn ->
             {:messages, messages} = Process.info(session, :messages)

             Enum.any?(messages, fn
               {:acp_task_control, _ref, _reply_to, %{"control_id" => "during-durability"}} ->
                 true

               _other ->
                 false
             end)
           end)

    send(initial_sink_worker, :ack_durable)

    assert {:ok, :queued, :same_session_follow_up} = Task.await(control_delivery)
    assert_receive {:prompt_started, follow_worker, ^client, "same-session", "follow-up"}
    send(follow_worker, {:release, {:ok, %{"text" => "follow-response"}}})

    assert_receive {:transcript_sink_turn, follow_sink_worker, follow_turn}
    assert follow_turn["execution"]["capture_index"] == 1
    assert follow_turn["prompt"]["control_id"]["text"] == "during-durability"
    send(follow_sink_worker, :ack_durable)

    assert {:ok, result} = Task.await(caller)
    assert result["text"] == "follow-response"
    assert result["transcript"]["turns_seen"] == 2
  end

  test "provider error captures the associated prompt and source stream tail" do
    session = start_session()

    caller =
      Task.async(fn -> AcpSession.send_message(session, "will-error", capture_opts(:ok)) end)

    assert_receive {:prompt_started, worker, _client, "same-session", "will-error"}

    send(session, {
      :acp_session_update,
      "same-session",
      %{
        "sessionUpdate" => "agent_message_chunk",
        "content" => %{"text" => "partial"}
      }
    })

    send(worker, {:release, {:error, :provider_failed}})

    assert_receive {:transcript_sink_turn, _sink_worker, turn}
    assert turn["terminal"]["status"] == "provider_error"
    assert turn["terminal"]["error"]["text"] == ":provider_failed"
    assert turn["prompt"]["content"]["text"] == "will-error"

    assert get_in(turn, ["stream_tail", "events", Access.at(0), "content", "text"]) ==
             "partial"

    assert {:error, :provider_failed} = Task.await(caller)
  end

  test "security regression: reassembled Claude spend exhaustion is captured as provider error" do
    session = start_session()

    caller =
      Task.async(fn ->
        AcpSession.send_message(session, "will-hit-spend-limit", capture_opts(:ok))
      end)

    assert_receive {:prompt_started, worker, _client, "same-session", "will-hit-spend-limit"}
    {result, update, text} = claude_spend_limit_result()

    send(session, {
      :acp_session_update,
      "same-session",
      update
    })

    send(worker, {:release, {:ok, result}})

    reason =
      {:provider_account_exhausted,
       %{
         provider: "claude",
         http_status: 429,
         provider_session_id: "claude-provider-session"
       }}

    assert_receive {:transcript_sink_turn, _sink_worker, turn}
    assert turn["terminal"]["status"] == "provider_error"
    assert turn["terminal"]["response"]["text"] == text
    assert turn["terminal"]["error"]["text"] == inspect(reason)
    assert turn["terminal"]["stop_reason"]["text"] == "end_turn"
    assert turn["continuity"]["provider_session_id"]["text"] == "claude-provider-session"
    assert {:error, ^reason} = Task.await(caller)
    assert %{status: :error, session_id: "same-session"} = AcpSession.status(session)
  end

  test "security regression: unattested Claude spend exhaustion fails closed" do
    session = start_session()

    caller =
      Task.async(fn ->
        AcpSession.send_message(session, "will-hit-unattested-limit", capture_opts(:ok))
      end)

    assert_receive {:prompt_started, worker, _client, "same-session", "will-hit-unattested-limit"}

    {result, update, text} = claude_spend_limit_result()
    result = Map.delete(result, "_meta")

    send(session, {:acp_session_update, "same-session", update})
    send(worker, {:release, {:ok, result}})

    reason =
      {:acp_protocol_failure,
       %{
         provider: "claude",
         reason: :unattested_provider_account_exhaustion
       }}

    assert_receive {:transcript_sink_turn, _sink_worker, turn}
    assert turn["terminal"]["status"] == "provider_error"
    assert turn["terminal"]["response"]["text"] == text
    assert turn["terminal"]["error"]["text"] == inspect(reason)
    assert turn["terminal"]["stop_reason"]["text"] == "end_turn"
    assert {:error, ^reason} = Task.await(caller)
  end

  test "hard timeout captures the prompt and stream tail before replying" do
    session = start_session()

    caller =
      Task.async(fn ->
        AcpSession.send_message(session, "will-timeout", capture_opts(:ok, timeout: 40))
      end)

    assert_receive {:prompt_started, _worker, _client, "same-session", "will-timeout"}

    send(session, {
      :acp_session_update,
      "same-session",
      %{"kind" => "text", "content" => "before-timeout"}
    })

    assert_receive {:transcript_sink_turn, _sink_worker, turn}, 500
    assert turn["terminal"]["status"] == "timeout"
    assert turn["prompt"]["content"]["text"] == "will-timeout"

    assert get_in(turn, ["stream_tail", "events", Access.at(0), "content", "text"]) ==
             "before-timeout"

    assert {:error, :timeout} = Task.await(caller)
  end

  test "sink failure prevents a queued follow-up and success reply" do
    session = start_session()

    caller =
      Task.async(fn -> AcpSession.send_message(session, "initial", capture_opts(:fail)) end)

    assert_receive {:prompt_started, worker, _client, "same-session", "initial"}

    assert {:ok, :queued, :same_session_follow_up} =
             AcpSession.deliver_task_control(session, control("blocked", "must-not-run"))

    send(worker, {:release, {:ok, %{"text" => "provider-success"}}})
    assert_receive {:transcript_sink_turn, _sink_worker, _turn}

    assert {:error, {:transcript_durability_failed, {:transcript_sink_failed, :disk_unavailable}}} =
             Task.await(caller)

    refute_receive {:prompt_started, _worker, _client, "same-session", "must-not-run"}, 50
  end

  test "sink timeout is monitored and prevents return success" do
    session = start_session()

    caller =
      Task.async(fn ->
        AcpSession.send_message(
          session,
          "initial",
          capture_opts(:stall, transcript_sink_timeout_ms: 20)
        )
      end)

    assert_receive {:prompt_started, worker, _client, "same-session", "initial"}
    send(worker, {:release, {:ok, %{"text" => "provider-success"}}})
    assert_receive {:transcript_sink_turn, sink_worker, _turn}

    assert {:error, {:transcript_durability_failed, :transcript_sink_timeout}} =
             Task.await(caller)

    assert eventually(fn -> not Process.alive?(sink_worker) end)
  end

  test "security regression: sink failure cannot weaken caller-cancellation teardown" do
    session = start_session()
    session_ref = Process.monitor(session)

    caller =
      spawn(fn ->
        _ = AcpSession.send_message(session, "cancel-me", capture_opts(:fail))
      end)

    assert_receive {:prompt_started, _worker, client, "same-session", "cancel-me"}
    Process.exit(caller, :kill)

    assert_receive {:transcript_sink_turn, _sink_worker, turn}
    assert turn["terminal"]["status"] == "cancelled"
    assert_receive {:cancelled, ^client, "same-session"}
    assert_receive {:disconnected, ^client}
    assert_receive {:DOWN, ^session_ref, :process, ^session, :normal}
  end

  test "security regression: sink failure preserves hard and inactivity timeout recovery" do
    # Session creation shares this deadline. A 35ms budget expired before the
    # prompt started. These windows still fire while the fake prompt is blocked.
    scenarios = [
      {:timeout, [timeout: 400]},
      {:inactivity_timeout, [timeout: 2_000, inactivity_timeout_ms: 150]}
    ]

    for {timeout_kind, timeout_opts} <- scenarios do
      session = start_session()

      caller =
        Task.async(fn ->
          AcpSession.send_message(
            session,
            "timeout-#{timeout_kind}",
            capture_opts(:fail, timeout_opts)
          )
        end)

      assert_receive {:prompt_started, _worker, client, "same-session", _prompt}, 1_000
      assert_receive {:transcript_sink_turn, _sink_worker, turn}, 3_000
      assert turn["terminal"]["status"] == Atom.to_string(timeout_kind)

      assert {:error,
              {:transcript_durability_failed, ^timeout_kind,
               {:transcript_sink_failed, :disk_unavailable}}} = Task.await(caller)

      assert_receive {:cancelled, ^client, "same-session"}
      assert %{status: :recovery_required} = AcpSession.status(session)
    end
  end

  test "busy controls queue and drain in order through the same ACP client and session" do
    subscribe_to_task_control_signals()
    session = start_session()
    caller = Task.async(fn -> AcpSession.send_message(session, "initial", timeout: 1_000) end)

    assert_receive {:prompt_started, initial_worker, client, "same-session", "initial"}

    assert {:ok, :queued, :same_session_follow_up} =
             AcpSession.deliver_task_control(
               session,
               Map.put(control("c-1", "follow-1"), "target_stage", "implement")
             )

    assert {:ok, :queued, :same_session_follow_up} =
             AcpSession.deliver_task_control(session, control("c-2", "follow-2"))

    send(initial_worker, {:release, {:ok, %{"text" => "initial"}}})
    assert_receive {:prompt_started, first_worker, ^client, "same-session", "follow-1"}
    send(first_worker, {:release, {:ok, %{"text" => "first"}}})
    assert_receive {:prompt_started, second_worker, ^client, "same-session", "follow-2"}
    send(second_worker, {:release, {:ok, %{"text" => "last"}}})

    assert {:ok, %{"text" => "last"}} = Task.await(caller)

    assert {:ok, :delivered, :same_session_follow_up} =
             AcpSession.deliver_task_control(
               session,
               Map.put(control("c-1", "follow-1"), "target_stage", "implement")
             )

    assert_durable_control_signal(
      :acp_task_control_queued,
      "c-1",
      :queued,
      :accepted_while_prompt_active
    )

    assert_durable_control_signal(
      :acp_task_control_delivered,
      "c-1",
      :delivered,
      :provider_prompt_completed
    )

    assert {:ok, :delivered, :same_session_follow_up} =
             AcpSession.deliver_task_control(session, control("c-1", "ignored"))

    refute_receive {:task_control_signal,
                    %Signal{type: :acp_task_control_delivered, data: %{control_id: "c-1"}}},
                   50
  end

  test "controls arriving during a follow-up append after the existing queue" do
    session = start_session()
    caller = Task.async(fn -> AcpSession.send_message(session, "initial", timeout: 1_000) end)

    assert_receive {:prompt_started, initial_worker, _client, "same-session", "initial"}

    assert {:ok, :queued, :same_session_follow_up} =
             AcpSession.deliver_task_control(session, control("c-1", "follow-1"))

    send(initial_worker, {:release, {:ok, %{"text" => "initial"}}})

    assert_receive {:prompt_started, first_worker, _client, "same-session", "follow-1"}

    assert {:ok, :queued, :same_session_follow_up} =
             AcpSession.deliver_task_control(session, control("c-2", "follow-2"))

    send(first_worker, {:release, {:ok, %{"text" => "first"}}})

    assert_receive {:prompt_started, second_worker, _client, "same-session", "follow-2"}
    send(second_worker, {:release, {:ok, %{"text" => "last"}}})
    assert {:ok, %{"text" => "last"}} = Task.await(caller)
  end

  test "security regression: queued follow-ups retain the initial prompt deadline" do
    session = start_session(report_prompt_budget?: true)
    caller = Task.async(fn -> AcpSession.send_message(session, "initial", timeout: 4_000) end)

    assert_receive {:prompt_started, initial_worker, client, "same-session", "initial"}

    assert_receive {:prompt_budget, ^initial_worker, "same-session", "initial", deadline,
                    initial_remaining}

    initial_budget_seen_at = System.monotonic_time(:millisecond)
    assert is_integer(deadline)
    assert is_integer(initial_remaining) and initial_remaining > 0

    assert {:ok, :queued, :same_session_follow_up} =
             AcpSession.deliver_task_control(session, control("deadline-follow", "follow"))

    # Separate the two prompt budgets while leaving ample time for follow-up.
    Process.sleep(max(initial_budget_seen_at + 2_000 - System.monotonic_time(:millisecond), 0))
    release_at = System.monotonic_time(:millisecond)
    assert release_at < deadline
    send(initial_worker, {:release, {:ok, %{"text" => "initial"}}})
    assert_receive {:prompt_started, follow_worker, ^client, "same-session", "follow"}, 1_000

    assert_receive {:prompt_budget, ^follow_worker, "same-session", "follow", ^deadline,
                    follow_remaining}

    assert is_integer(follow_remaining) and follow_remaining > 0
    assert follow_remaining <= deadline - release_at

    # The exact deadline and release-time bound check the provider budget. The
    # caller must also finish before a restarted hard timer could fire.
    timeout_result = Task.yield(caller, 3_000)
    if is_nil(timeout_result), do: Task.shutdown(caller, :brutal_kill)
    assert {:ok, {:error, :timeout}} = timeout_result
    assert_receive {:cancelled, ^client, "same-session"}, 1_000
    assert Process.alive?(session)

    assert %{status: :recovery_required, session_id: "same-session"} =
             AcpSession.status(session)
  end

  test "ready sessions defer controls and invalid controls do not enter the queue" do
    subscribe_to_task_control_signals()
    session = start_session()

    assert {:ok, :deferred, :same_session_follow_up} =
             AcpSession.deliver_task_control(session, control("c-ready", "later"))

    assert {:ok, :deferred, :same_session_follow_up} =
             AcpSession.deliver_task_control(session, control("c-ready", "later"))

    assert {:error, :invalid_control_message} =
             AcpSession.deliver_task_control(session, control("bad", ""))

    assert_durable_control_signal(
      :acp_task_control_unsupported,
      "c-ready",
      :deferred,
      :native_steer_unavailable
    )

    assert_durable_control_signal(
      :acp_task_control_deferred,
      "c-ready",
      :deferred,
      :no_active_prompt
    )

    refute_receive {:task_control_signal,
                    %Signal{type: :acp_task_control_deferred, data: %{control_id: "c-ready"}}},
                   50
  end

  test "a deferred control retries once into the next busy prompt and delivers once" do
    session = start_session()

    assert {:ok, :deferred, :same_session_follow_up} =
             AcpSession.deliver_task_control(session, control("c-deferred", "original-follow-up"))

    caller = Task.async(fn -> AcpSession.send_message(session, "initial", timeout: 1_000) end)
    assert_receive {:prompt_started, initial_worker, _client, "same-session", "initial"}

    assert {:ok, :queued, :same_session_follow_up} =
             AcpSession.deliver_task_control(
               session,
               control("c-deferred", "replacement-must-not-run")
             )

    send(initial_worker, {:release, {:ok, %{"text" => "initial"}}})

    assert_receive {:prompt_started, follow_up_worker, _client, "same-session",
                    "original-follow-up"}

    send(follow_up_worker, {:release, {:ok, %{"text" => "last"}}})

    assert {:ok, %{"text" => "last"}} = Task.await(caller)

    refute_receive {:prompt_started, _worker, _client, "same-session",
                    "replacement-must-not-run"},
                   50

    assert {:ok, :delivered, :same_session_follow_up} =
             AcpSession.deliver_task_control(session, control("c-deferred", "ignored"))
  end

  test "task-control history prunes terminal entries but preserves deferred controls" do
    session = start_session()

    ids = Enum.map(1..256, &"history-#{&1}")

    :sys.replace_state(session, fn state ->
      controls =
        Map.new(ids, fn id ->
          {id,
           %{
             control_id: id,
             message: "later",
             task_id: "task-1",
             status: :deferred
           }}
        end)

      %{state | task_controls: controls, task_control_history_order: ids}
    end)

    assert {:error, :task_control_history_full} =
             AcpSession.deliver_task_control(session, control("history-257", "later"))

    state = :sys.get_state(session)
    assert map_size(state.task_controls) == 256
    assert Map.has_key?(state.task_controls, "history-1")

    :sys.replace_state(session, fn state ->
      oldest = Map.fetch!(state.task_controls, "history-1")

      %{
        state
        | task_controls:
            Map.put(state.task_controls, "history-1", %{
              oldest
              | status: :delivered
            })
      }
    end)

    assert {:ok, :deferred, :same_session_follow_up} =
             AcpSession.deliver_task_control(session, control("history-257", "later"))

    state = :sys.get_state(session)
    assert map_size(state.task_controls) == 256
    refute Map.has_key?(state.task_controls, "history-1")
    assert Map.has_key?(state.task_controls, "history-257")
  end

  test "busy task-control queue rejects backpressure beyond its bounded limit" do
    session = start_session()
    session_ref = Process.monitor(session)
    parent = self()

    caller =
      spawn(fn ->
        send(
          parent,
          {:prompt_result, AcpSession.send_message(session, "initial", timeout: 1_000)}
        )
      end)

    assert_receive {:prompt_started, _worker, client, "same-session", "initial"}

    for index <- 1..64 do
      assert {:ok, :queued, :same_session_follow_up} =
               AcpSession.deliver_task_control(session, control("queued-#{index}", "later"))
    end

    assert {:error, :task_control_queue_full} =
             AcpSession.deliver_task_control(session, control("queued-overflow", "later"))

    Process.exit(caller, :kill)
    assert_receive {:cancelled, ^client, "same-session"}
    assert_receive {:DOWN, ^session_ref, :process, ^session, :normal}
  end

  test "initial prompt failure terminally marks waiting controls not delivered" do
    subscribe_to_task_control_signals()
    session = start_session()
    caller = Task.async(fn -> AcpSession.send_message(session, "initial", timeout: 1_000) end)

    assert_receive {:prompt_started, worker, _client, "same-session", "initial"}

    assert {:ok, :queued, :same_session_follow_up} =
             AcpSession.deliver_task_control(session, control("c-error", "never"))

    send(worker, {:release, {:error, :provider_failed}})

    assert {:error, :provider_failed} = Task.await(caller)
    refute_receive {:prompt_started, _worker, _client, "same-session", "never"}, 50

    terminal =
      {:error, {:task_control_terminal, :not_delivered, :provider_prompt_failed_before_delivery}}

    assert ^terminal =
             AcpSession.deliver_task_control(session, control("c-error", "never"))

    assert ^terminal =
             AcpSession.deliver_task_control(session, control("c-error", "never"))

    state = :sys.get_state(session)
    assert state.task_controls["c-error"].status == :not_delivered

    assert_durable_control_signal(
      :acp_task_control_not_delivered,
      "c-error",
      :not_delivered,
      :provider_prompt_failed_before_delivery
    )

    refute_receive {:task_control_signal,
                    %Signal{
                      type: :acp_task_control_not_delivered,
                      data: %{control_id: "c-error"}
                    }},
                   50
  end

  test "follow-up failure makes the active control unknown and aborts the remaining queue" do
    subscribe_to_task_control_signals()
    session = start_session()
    caller = Task.async(fn -> AcpSession.send_message(session, "initial", timeout: 1_000) end)

    assert_receive {:prompt_started, initial_worker, _client, "same-session", "initial"}

    assert {:ok, :queued, :same_session_follow_up} =
             AcpSession.deliver_task_control(session, control("c-active", "follow-active"))

    assert {:ok, :queued, :same_session_follow_up} =
             AcpSession.deliver_task_control(session, control("c-waiting", "follow-waiting"))

    send(initial_worker, {:release, {:ok, %{"text" => "initial"}}})

    assert_receive {:prompt_started, active_worker, _client, "same-session", "follow-active"}
    send(active_worker, {:release, {:error, :provider_failed}})

    assert {:error, :provider_failed} = Task.await(caller)

    refute_receive {:prompt_started, _worker, _client, "same-session", "follow-waiting"}, 50

    active_terminal =
      {:error, {:task_control_terminal, :delivery_unknown, :provider_delivery_failed}}

    waiting_terminal =
      {:error, {:task_control_terminal, :not_delivered, :provider_prompt_failed_before_delivery}}

    assert ^active_terminal =
             AcpSession.deliver_task_control(session, control("c-active", "must-not-replay"))

    assert ^waiting_terminal =
             AcpSession.deliver_task_control(session, control("c-waiting", "must-not-run"))

    assert ^active_terminal =
             AcpSession.deliver_task_control(session, control("c-active", "must-not-replay"))

    refute_receive {:prompt_started, _worker, _client, "same-session", "must-not-replay"}, 50

    assert_durable_control_signal(
      :acp_task_control_delivery_unknown,
      "c-active",
      :delivery_unknown,
      :provider_delivery_failed
    )

    assert_durable_control_signal(
      :acp_task_control_not_delivered,
      "c-waiting",
      :not_delivered,
      :provider_prompt_failed_before_delivery
    )

    refute_receive {:task_control_signal,
                    %Signal{
                      type: :acp_task_control_delivery_unknown,
                      data: %{control_id: "c-active"}
                    }},
                   50
  end

  test "follow-up timeout leaves active delivery unknown and marks waiting controls not delivered" do
    subscribe_to_task_control_signals()
    session = start_session()
    caller = Task.async(fn -> AcpSession.send_message(session, "initial", timeout: 1_000) end)

    assert_receive {:prompt_started, initial_worker, client, "same-session", "initial"}

    assert {:ok, :queued, :same_session_follow_up} =
             AcpSession.deliver_task_control(session, control("timeout-active", "follow-active"))

    assert {:ok, :queued, :same_session_follow_up} =
             AcpSession.deliver_task_control(
               session,
               control("timeout-waiting", "follow-waiting")
             )

    send(initial_worker, {:release, {:ok, %{"text" => "initial"}}})
    assert_receive {:prompt_started, active_worker, ^client, "same-session", "follow-active"}
    send(active_worker, {:release, {:error, :timeout}})

    assert {:error, :timeout} = Task.await(caller)
    assert_receive {:cancelled, ^client, "same-session"}
    refute_receive {:disconnected, ^client}, 50
    assert Process.alive?(session)

    assert %{status: :recovery_required, session_id: "same-session"} =
             AcpSession.status(session)

    assert {:error, {:not_ready, :recovery_required}} =
             AcpSession.deliver_task_control(
               session,
               control("timeout-after-recovery", "must-not-run")
             )

    refute_receive {:prompt_started, _worker, _client, "same-session", "follow-waiting"}, 50

    assert_durable_control_signal(
      :acp_task_control_delivery_unknown,
      "timeout-active",
      :delivery_unknown,
      :provider_delivery_timed_out
    )

    assert_durable_control_signal(
      :acp_task_control_not_delivered,
      "timeout-waiting",
      :not_delivered,
      :provider_prompt_timed_out_before_delivery
    )
  end

  @tag timeout: 2_000
  test "security regression: timeout replies before queued task-control settlement work" do
    test_pid = self()

    {:ok, subscription_id} =
      Signals.subscribe(
        "agent.*",
        fn
          %Signal{type: :acp_task_control_delivery_unknown} ->
            send(test_pid, {:settlement_started, self()})

            receive do
              :release_settlement -> :ok
            end

          _signal ->
            :ok
        end,
        async: false
      )

    on_exit(fn -> Signals.unsubscribe(subscription_id) end)

    session = start_session()
    caller = Task.async(fn -> AcpSession.send_message(session, "initial", timeout: 1_000) end)

    assert_receive {:prompt_started, initial_worker, _client, "same-session", "initial"}

    assert {:ok, :queued, :same_session_follow_up} =
             AcpSession.deliver_task_control(session, control("settlement", "follow"))

    send(initial_worker, {:release, {:ok, %{"text" => "initial"}}})
    assert_receive {:prompt_started, active_worker, _client, "same-session", "follow"}
    send(active_worker, {:release, {:error, :timeout}})

    assert {:error, :timeout} = Task.await(caller)
    assert_receive {:settlement_started, settlement_pid}

    send(settlement_pid, :release_settlement)
    assert %{status: :recovery_required} = AcpSession.status(session)
  end

  test "security regression: settlement wakeups reject forged payloads and emit once" do
    session = start_session()
    control_id = "wakeup-once"
    {ref, session_id} = install_pending_timeout_settlement(session, control_id)
    subscribe_to_settlement_signals(session_id)

    forged_control = %{
      control_id: "forged",
      task_id: "task-1",
      status: :not_delivered,
      reason: :forged
    }

    send(session, {
      :acp_timeout_settlement,
      ref,
      [{:acp_task_control_not_delivered, forged_control, :forged}]
    })

    send(session, {:acp_timeout_settlement, :not_a_reference})
    send(session, {:acp_timeout_settlement})
    send(session, {:acp_timeout_settlement, make_ref()})
    send(session, {:acp_timeout_settlement, ref})
    send(session, {:acp_timeout_settlement, ref})

    assert %{status: :recovery_required} = AcpSession.status(session)
    assert_timeout_settlement_once(control_id)

    state = :sys.get_state(session)
    assert state.pending_settlements == %{}
    assert state.pending_settlement_order == []
    refute_receive {:settlement_signal, %Signal{data: %{control_id: "forged"}}}, 50
  end

  test "security regression: close queued before wakeup flushes the settlement once" do
    session = start_session()
    session_ref = Process.monitor(session)
    control_id = "close-race"
    {ref, session_id} = install_pending_timeout_settlement(session, control_id)
    subscribe_to_settlement_signals(session_id)

    :ok = :sys.suspend(session)
    close_task = Task.async(fn -> AcpSession.close(session) end)

    assert eventually(fn ->
             case Process.info(session, :messages) do
               {:messages, messages} ->
                 Enum.any?(messages, &match?({:"$gen_call", _from, {:close, _opts}}, &1))

               nil ->
                 false
             end
           end)

    send(session, {:acp_timeout_settlement, ref})
    :ok = :sys.resume(session)

    assert :ok = Task.await(close_task)
    assert_receive {:DOWN, ^session_ref, :process, ^session, :normal}
    assert_timeout_settlement_once(control_id, true)
  end

  test "security regression: owner DOWN queued before wakeup flushes the settlement once" do
    test_pid = self()

    owner =
      spawn(fn ->
        {:ok, session} =
          AcpSession.start_link(
            provider: :test,
            agent_id: "agent-test",
            client_opts: [test_pid: test_pid]
          )

        send(test_pid, {:owned_session, session})
        Process.sleep(:infinity)
      end)

    assert_receive {:owned_session, session}
    session_ref = Process.monitor(session)
    control_id = "owner-race"
    {ref, session_id} = install_pending_timeout_settlement(session, control_id)
    subscribe_to_settlement_signals(session_id)
    owner_monitor = :sys.get_state(session).owner_monitor

    :ok = :sys.suspend(session)
    send(session, {:DOWN, owner_monitor, :process, owner, :killed})
    send(session, {:acp_timeout_settlement, ref})
    :ok = :sys.resume(session)

    assert_receive {:DOWN, ^session_ref, :process, ^session, :normal}
    assert_timeout_settlement_once(control_id, true)
    Process.exit(owner, :kill)
  end

  test "caller cancellation aborts the active prompt and does not run queued controls" do
    subscribe_to_task_control_signals()
    session = start_session()
    session_ref = Process.monitor(session)
    parent = self()

    caller =
      spawn(fn ->
        send(
          parent,
          {:prompt_result, AcpSession.send_message(session, "initial", timeout: 1_000)}
        )
      end)

    assert_receive {:prompt_started, _worker, client, "same-session", "initial"}

    assert {:ok, :queued, :same_session_follow_up} =
             AcpSession.deliver_task_control(session, control("c-cancel", "never"))

    Process.exit(caller, :kill)

    assert_receive {:cancelled, ^client, "same-session"}
    assert_receive {:disconnected, ^client}
    assert_receive {:DOWN, ^session_ref, :process, ^session, :normal}
    refute_receive {:prompt_started, _worker, _client, "same-session", "never"}, 50

    assert_durable_control_signal(
      :acp_task_control_cancelled,
      "c-cancel",
      :cancelled,
      :caller_cancelled
    )
  end

  test "security regression: caller cancellation completes ACP cancel before eager disconnect" do
    session =
      start_session(cancel_mode: :gated, disconnect_mode: :report_cancel_state)

    session_ref = Process.monitor(session)

    caller =
      spawn(fn ->
        _ = AcpSession.send_message(session, "initial", timeout: 1_000)
      end)

    assert_receive {:prompt_started, _worker, client, "same-session", "initial"}
    Process.exit(caller, :kill)

    assert_receive {:cancel_started, cancel_worker, ^client, "same-session"}
    refute_receive {:disconnected, ^client}, 50

    send(cancel_worker, :release_cancel)

    assert_receive {:cancelled, ^client, "same-session"}
    assert_receive {:disconnect_cancel_state, ^client, true}
    assert_receive {:disconnected, ^client}
    assert_receive {:DOWN, ^session_ref, :process, ^session, :normal}
  end

  @tag timeout: 1_500
  test "security regression: non-returning ACP cancel is killed before bounded disconnect" do
    session =
      start_session(cancel_mode: :stall, disconnect_mode: :report_cancel_state)

    session_ref = Process.monitor(session)

    caller =
      spawn(fn ->
        _ = AcpSession.send_message(session, "initial", timeout: 1_000)
      end)

    assert_receive {:prompt_started, _worker, client, "same-session", "initial"}
    Process.exit(caller, :kill)

    assert_receive {:cancel_stalled, cancel_worker, ^client, "same-session"}
    refute_receive {:disconnected, ^client}, 50

    assert_receive {:disconnect_cancel_state, ^client, false}, 750
    assert_receive {:disconnected, ^client}
    assert_receive {:DOWN, ^session_ref, :process, ^session, :normal}
    refute Process.alive?(cancel_worker)
  end

  test "cancellation leaves an active follow-up unknown and cancels controls not started" do
    subscribe_to_task_control_signals()
    session = start_session()
    session_ref = Process.monitor(session)
    parent = self()

    caller =
      spawn(fn ->
        send(
          parent,
          {:prompt_result, AcpSession.send_message(session, "initial", timeout: 1_000)}
        )
      end)

    assert_receive {:prompt_started, initial_worker, client, "same-session", "initial"}

    assert {:ok, :queued, :same_session_follow_up} =
             AcpSession.deliver_task_control(session, control("cancel-active", "follow-active"))

    assert {:ok, :queued, :same_session_follow_up} =
             AcpSession.deliver_task_control(session, control("cancel-waiting", "follow-waiting"))

    send(initial_worker, {:release, {:ok, %{"text" => "initial"}}})
    assert_receive {:prompt_started, _active_worker, ^client, "same-session", "follow-active"}

    Process.exit(caller, :kill)

    assert_receive {:cancelled, ^client, "same-session"}
    assert_receive {:disconnected, ^client}
    assert_receive {:DOWN, ^session_ref, :process, ^session, :normal}
    refute_receive {:prompt_started, _worker, _client, "same-session", "follow-waiting"}, 50

    assert_durable_control_signal(
      :acp_task_control_delivery_unknown,
      "cancel-active",
      :delivery_unknown,
      :caller_cancelled_during_delivery
    )

    assert_durable_control_signal(
      :acp_task_control_cancelled,
      "cancel-waiting",
      :cancelled,
      :caller_cancelled
    )
  end

  test "task/principal control authority resolves one live session and rejects ambiguity" do
    registry = :"task_control_registry_#{System.unique_integer([:positive])}"
    start_supervised!({SessionRegistry, name: registry})
    {:ok, session} = Agent.start_link(fn -> :ok end)

    attrs = %{
      session_pid: session,
      session_module: ControlSession,
      provider: :test,
      task_id: "task-1",
      principal_id: "agent-1"
    }

    assert {:ok, _} = SessionRegistry.register(attrs, server: registry)

    assert {:ok, resolved} =
             SessionRegistry.resolve_task_control("task-1", "agent-1", server: registry)

    assert resolved.session_pid == session

    assert {:error, :not_found} =
             SessionRegistry.resolve_task_control("task-1", "", server: registry)

    assert {:ok, _} = SessionRegistry.register(attrs, server: registry)

    assert {:error, :ambiguous_task_control_session} =
             SessionRegistry.resolve_task_control("task-1", "agent-1", server: registry)
  end

  test "managed facade delivers only by task and principal" do
    registry = :"task_control_facade_registry_#{System.unique_integer([:positive])}"
    start_supervised!({SessionRegistry, name: registry})

    assert {:ok, _} =
             SessionRegistry.register(
               %{
                 session_pid: self(),
                 session_module: ControlSession,
                 provider: :test,
                 task_id: "task-1",
                 principal_id: "agent-1"
               },
               server: registry
             )

    assert {:ok, :queued, :same_session_follow_up} =
             AI.acp_managed_deliver_task_control(
               "task-1",
               "agent-1",
               %{"control_id" => "managed-1", "message" => "continue"},
               server: registry
             )

    assert_receive {:managed_control, %{"task_id" => "task-1", "control_id" => "managed-1"}}
  end

  test "extra target_stage does not select session or change control identity" do
    registry = :"task_control_stage_registry_#{System.unique_integer([:positive])}"
    start_supervised!({SessionRegistry, name: registry})

    assert {:ok, _} =
             SessionRegistry.register(
               %{
                 session_pid: self(),
                 session_module: ControlSession,
                 provider: :test,
                 task_id: "task-1",
                 principal_id: "agent-1"
               },
               server: registry
             )

    control = %{
      "control_id" => "managed-stage-1",
      "message" => "continue",
      "task_id" => "task-1",
      "target_stage" => "implement"
    }

    assert {:ok, :queued, :same_session_follow_up} =
             AI.acp_managed_deliver_task_control("task-1", "agent-1", control, server: registry)

    assert_receive {:managed_control, delivered}
    assert delivered["control_id"] == "managed-stage-1"
    assert delivered["task_id"] == "task-1"

    assert {:ok, :queued, :same_session_follow_up} =
             AI.acp_managed_deliver_task_control("task-1", "agent-1", control, server: registry)

    assert_receive {:managed_control, replayed}
    assert replayed["control_id"] == "managed-stage-1"
    assert replayed["task_id"] == "task-1"
  end

  test "capability reporting defaults to follow-up and permits explicit operator declaration" do
    assert %{native_steer: false, native_steer_acknowledged: false, same_session_follow_up: true} =
             AI.acp_task_control_capabilities(:gemini)

    original = Application.get_env(:arbor_ai, :acp_providers)

    Application.put_env(:arbor_ai, :acp_providers, %{
      future: %{task_control: %{native_steer: true}}
    })

    assert %{
             native_steer: false,
             native_steer_configured: true,
             native_steer_acknowledged: false,
             same_session_follow_up: true,
             fallback_mode: :same_session_follow_up
           } =
             AI.acp_task_control_capabilities(:future)

    if original,
      do: Application.put_env(:arbor_ai, :acp_providers, original),
      else: Application.delete_env(:arbor_ai, :acp_providers)
  end
end
