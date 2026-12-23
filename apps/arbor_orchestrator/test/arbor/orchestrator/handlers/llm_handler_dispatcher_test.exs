defmodule Arbor.Orchestrator.Handlers.LlmHandlerDispatcherTest do
  @moduledoc """
  Pin that `LlmHandler.call_llm_direct` now routes through the
  `Arbor.LLM.Dispatcher` behaviour (Phase 4+ B2) instead of calling
  `Arbor.LLM.Client.complete` directly.

  Drives execution through the public `LlmHandler.execute/4` with
  `simulate="false"` so the real call path fires, but installs a
  recording dispatcher via Application env so no network call happens
  and the request + opts handed to dispatch are observable.
  """

  use ExUnit.Case, async: false
  @moduletag :fast

  alias Arbor.Orchestrator.Handlers.LlmHandler

  defmodule RecordingDispatcher do
    @moduledoc false
    @behaviour Arbor.LLM.Dispatcher

    def start_link do
      Agent.start_link(fn -> [] end, name: __MODULE__)
    end

    def calls, do: Agent.get(__MODULE__, & &1) |> Enum.reverse()

    @impl true
    def dispatch(request, opts) do
      Agent.update(__MODULE__, fn calls -> [{request, opts} | calls] end)

      {:ok,
       %Arbor.LLM.Response{
         text: "from RecordingDispatcher",
         finish_reason: :stop,
         usage: %{input_tokens: 10, output_tokens: 5}
       }}
    end
  end

  defmodule RefusalDispatcher do
    @moduledoc false
    @behaviour Arbor.LLM.Dispatcher

    @impl true
    def dispatch(_request, _opts) do
      if owner = Application.get_env(:arbor_orchestrator, :_test_probe_refusal_owner),
        do: send(owner, :probe_refusal_dispatch)

      Application.fetch_env!(:arbor_orchestrator, :_test_probe_refusal_result)
    end
  end

  setup do
    previous_dispatcher = Application.fetch_env(:arbor_llm, :llm_dispatcher)
    start_supervised!(%{id: RecordingDispatcher, start: {RecordingDispatcher, :start_link, []}})
    Application.put_env(:arbor_llm, :llm_dispatcher, RecordingDispatcher)

    on_exit(fn ->
      Application.delete_env(:arbor_orchestrator, :_test_probe_refusal_result)
      Application.delete_env(:arbor_orchestrator, :_test_probe_refusal_owner)

      case previous_dispatcher do
        {:ok, dispatcher} -> Application.put_env(:arbor_llm, :llm_dispatcher, dispatcher)
        :error -> Application.delete_env(:arbor_llm, :llm_dispatcher)
      end
    end)

    :ok
  end

  defp build_node(attrs) do
    %{
      id: "test-node",
      attrs: Map.merge(%{"simulate" => "false", "prompt" => "hi there"}, attrs)
    }
  end

  defp build_graph, do: %{attrs: %{"goal" => "test goal"}}

  defp build_context do
    Arbor.Orchestrator.Engine.Context.new(%{
      "session.llm_provider" => "anthropic",
      "session.llm_model" => "claude-opus-4-6",
      "session.llm_runtime" => :arbor
    })
  end

  describe "call_llm_direct path → Dispatcher" do
    test "only closed probe control refusals set the engine marker" do
      Application.put_env(:arbor_llm, :llm_dispatcher, RefusalDispatcher)

      for reason <- [:probe_session_unavailable, :probe_dispatch_wrong_worker] do
        Application.put_env(:arbor_orchestrator, :_test_probe_refusal_result, {:error, reason})

        outcome = LlmHandler.execute(build_node(%{}), build_context(), build_graph(), [])
        assert outcome.status == :fail
        assert Arbor.Orchestrator.Engine.Outcome.probe_session_unavailable?(outcome)
      end

      for reason <- [{:http_status, 429}, {:http_status, 503}, ":probe_session_unavailable"] do
        Application.put_env(:arbor_orchestrator, :_test_probe_refusal_result, {:error, reason})

        outcome = LlmHandler.execute(build_node(%{}), build_context(), build_graph(), [])
        assert outcome.status == :fail
        refute Arbor.Orchestrator.Engine.Outcome.probe_session_unavailable?(outcome)
      end
    end

    test "an LLM probe refusal survives a later overwrite and loop restart" do
      Application.put_env(:arbor_llm, :llm_dispatcher, RefusalDispatcher)
      Application.put_env(:arbor_orchestrator, :_test_probe_refusal_owner, self())

      Application.put_env(
        :arbor_orchestrator,
        :_test_probe_refusal_result,
        {:error, :probe_session_unavailable}
      )

      dot = """
      digraph ProbeRefusal {
        start [shape=Mdiamond]
        llm_call [type="compute", purpose="llm", simulate="false", prompt="hi", auto_status="true", max_retries=2, retry_target="overwrite"]
        overwrite [type="transform", transform="constant", expression="other", output_key="arbor.probe_failure_code"]
        done [shape=Msquare]
        start -> llm_call -> overwrite
        overwrite -> done [loop_restart="true"]
      }
      """

      initial_values = %{
        "session.llm_provider" => "anthropic",
        "session.llm_model" => "claude-opus-4-6",
        "session.llm_runtime" => :arbor
      }

      assert {:ok, result} = Arbor.Orchestrator.run(dot, initial_values: initial_values)
      assert result.final_outcome.status == :success
      refute "overwrite" in result.completed_nodes
      assert result.probe_control_failure == :probe_session_unavailable
      assert result.context["arbor.probe_failure_code"] == "other"
      assert_received :probe_refusal_dispatch
      refute_received :probe_refusal_dispatch
    end

    test "preseeded and non-LLM context markers cannot forge a probe refusal" do
      dot = """
      digraph MarkerInput {
        start [shape=Mdiamond]
        llm_call [type="compute", purpose="llm", simulate="false", prompt="hi"]
        done [shape=Msquare]
        start -> llm_call -> done
      }
      """

      initial_values =
        Map.put(
          %{
            "session.llm_provider" => "anthropic",
            "session.llm_model" => "claude-opus-4-6",
            "session.llm_runtime" => :arbor
          },
          "arbor.probe_failure_code",
          "session_unavailable"
        )

      assert {:ok, success} = Arbor.Orchestrator.run(dot, initial_values: initial_values)
      assert success.final_outcome.status == :success
      refute Map.has_key?(success, :probe_control_failure)

      Application.put_env(:arbor_llm, :llm_dispatcher, RefusalDispatcher)

      Application.put_env(
        :arbor_orchestrator,
        :_test_probe_refusal_result,
        {:error, {:http_status, 503}}
      )

      assert {:ok, outage} = Arbor.Orchestrator.run(dot, initial_values: initial_values)
      assert outage.final_outcome.status == :fail
      refute Map.has_key?(outage, :probe_control_failure)

      auto_status_dot =
        String.replace(dot, "prompt=\"hi\"", "prompt=\"hi\", auto_status=\"true\"")

      assert {:ok, ordinary_auto_status} =
               Arbor.Orchestrator.run(auto_status_dot, initial_values: initial_values)

      assert ordinary_auto_status.final_outcome.status == :success
      refute Map.has_key?(ordinary_auto_status, :probe_control_failure)

      transform_dot = """
      digraph MarkerTransform {
        start [shape=Mdiamond]
        inject [type="transform", transform="constant", expression="session_unavailable", output_key="arbor.probe_failure_code"]
        done [shape=Msquare]
        start -> inject -> done
      }
      """

      assert {:ok, transformed} = Arbor.Orchestrator.run(transform_dot)
      assert transformed.context["arbor.probe_failure_code"] == "session_unavailable"
      refute Map.has_key?(transformed, :probe_control_failure)
    end

    test "an engine failure after a probe refusal preserves the control error" do
      Application.put_env(:arbor_llm, :llm_dispatcher, RefusalDispatcher)

      dot = """
      digraph ProbeMixedFailure {
        start [shape=Mdiamond]
        llm_call [type="compute", purpose="llm", simulate="false", prompt="hi", retry_target="repair"]
        repair [type="transform", transform="constant", expression="repair", output_key="repair_status"]
        done [shape=Msquare]
        start -> llm_call -> repair -> done
      }
      """

      initial_values = %{
        "session.llm_provider" => "anthropic",
        "session.llm_model" => "claude-opus-4-6",
        "session.llm_runtime" => :arbor
      }

      Application.put_env(
        :arbor_orchestrator,
        :_test_probe_refusal_result,
        {:error, :probe_session_unavailable}
      )

      assert {:error, {:probe_session_unavailable, :max_steps_exceeded}} =
               Arbor.Orchestrator.run(dot, initial_values: initial_values, max_steps: 2)

      Application.put_env(
        :arbor_orchestrator,
        :_test_probe_refusal_result,
        {:error, {:http_status, 503}}
      )

      assert {:error, :max_steps_exceeded} =
               Arbor.Orchestrator.run(dot, initial_values: initial_values, max_steps: 2)
    end

    test "a post-handler status write failure keeps a verified probe refusal" do
      Application.put_env(:arbor_llm, :llm_dispatcher, RefusalDispatcher)

      Application.put_env(
        :arbor_orchestrator,
        :_test_probe_refusal_result,
        {:error, :probe_session_unavailable}
      )

      dot = """
      digraph ProbeStatusFailure {
        start [shape=Mdiamond]
        llm_call [type="compute", purpose="llm", simulate="false", prompt="hi"]
        done [shape=Msquare]
        start -> llm_call -> done
      }
      """

      root =
        Path.join(System.tmp_dir!(), "probe_status_failure_#{System.unique_integer([:positive])}")

      File.mkdir_p!(root)
      File.write!(Path.join(root, "llm_call"), "occupied")
      on_exit(fn -> File.rm_rf!(root) end)

      initial_values = %{
        "session.llm_provider" => "anthropic",
        "session.llm_model" => "claude-opus-4-6",
        "session.llm_runtime" => :arbor
      }

      assert {:error, {:probe_session_unavailable, {:engine_exception, message}}} =
               Arbor.Orchestrator.run(dot,
                 initial_values: initial_values,
                 logs_root: root,
                 resumable: false
               )

      assert is_binary(message)
    end

    test "a probe marker stays in signed outcome evidence but not public result context" do
      Application.put_env(:arbor_llm, :llm_dispatcher, RefusalDispatcher)

      Application.put_env(
        :arbor_orchestrator,
        :_test_probe_refusal_result,
        {:error, :probe_session_unavailable}
      )

      dot = """
      digraph ProbePrivateContext {
        start [shape=Mdiamond]
        llm_call [type="compute", purpose="llm", simulate="false", prompt="hi", retry_target="done"]
        done [shape=Msquare]
        start -> llm_call -> done
      }
      """

      initial_values = %{
        "session.llm_provider" => "anthropic",
        "session.llm_model" => "claude-opus-4-6",
        "session.llm_runtime" => :arbor
      }

      assert {:ok, result} = Arbor.Orchestrator.run(dot, initial_values: initial_values)
      assert result.probe_control_failure == :probe_session_unavailable
      refute Map.has_key?(result.context, "arbor.probe_failure_code")
    end

    test "non-tools, non-streaming call invokes Dispatcher.dispatch" do
      outcome = LlmHandler.execute(build_node(%{}), build_context(), build_graph(), [])

      assert outcome.status == :success

      assert [{%Arbor.LLM.Request{} = request, opts}] = RecordingDispatcher.calls()
      assert request.provider == "anthropic"
      assert request.model == "claude-opus-4-6"
      assert request.runtime == :arbor

      # Client is threaded through opts so Runtime.Arbor can use it
      assert Keyword.has_key?(opts, :client)

      # No streaming callbacks for the non-streaming path
      refute Keyword.has_key?(opts, :callbacks)
    end

    test "streaming on_stream → Dispatcher receives :callbacks map" do
      pid = self()
      on_stream = fn event -> send(pid, {:stream_event, event}) end

      outcome =
        LlmHandler.execute(
          build_node(%{}),
          build_context(),
          build_graph(),
          on_stream: on_stream
        )

      assert outcome.status == :success

      assert [{_request, opts}] = RecordingDispatcher.calls()
      callbacks = Keyword.fetch!(opts, :callbacks)

      # Bridge produces a callbacks map with all 4 keys so RuntimeArbor
      # can dispatch any stream event back into the legacy on_stream shape.
      assert Map.has_key?(callbacks, :on_text_delta)
      assert Map.has_key?(callbacks, :on_thinking_delta)
      assert Map.has_key?(callbacks, :on_tool_call)
      assert Map.has_key?(callbacks, :on_usage)
    end

    test "on_text_delta callback synthesizes a %StreamEvent{} for legacy on_stream" do
      pid = self()
      on_stream = fn event -> send(pid, {:stream_event, event}) end

      _outcome =
        LlmHandler.execute(
          build_node(%{}),
          build_context(),
          build_graph(),
          on_stream: on_stream
        )

      assert [{_request, opts}] = RecordingDispatcher.calls()
      callbacks = Keyword.fetch!(opts, :callbacks)

      callbacks.on_text_delta.("hello world")

      assert_receive {:stream_event, %Arbor.LLM.StreamEvent{type: :delta, data: data}}, 100
      assert data["text"] == "hello world"
    end
  end

  describe "policy.fallback_chain from session context (Phase 4+ B3)" do
    test "empty session.llm_fallback_chain → policy.fallback_chain is []" do
      _outcome = LlmHandler.execute(build_node(%{}), build_context(), build_graph(), [])

      assert [{_request, opts}] = RecordingDispatcher.calls()
      policy = Keyword.fetch!(opts, :policy)
      assert policy.fallback_chain == []
    end

    test "session.llm_fallback_chain populates policy.fallback_chain" do
      chain = [%{runtime: :acp}, %{model: "claude-sonnet-4-6"}]

      context =
        Arbor.Orchestrator.Engine.Context.new(%{
          "session.llm_provider" => "anthropic",
          "session.llm_model" => "claude-opus-4-6",
          "session.llm_runtime" => :arbor,
          "session.llm_fallback_chain" => chain
        })

      _outcome = LlmHandler.execute(build_node(%{}), context, build_graph(), [])

      assert [{_request, opts}] = RecordingDispatcher.calls()
      policy = Keyword.fetch!(opts, :policy)
      assert policy.fallback_chain == chain
    end

    test "fallback chain flows on the streaming path too" do
      chain = [%{provider: :openai}]

      context =
        Arbor.Orchestrator.Engine.Context.new(%{
          "session.llm_provider" => "anthropic",
          "session.llm_model" => "claude-opus-4-6",
          "session.llm_runtime" => :arbor,
          "session.llm_fallback_chain" => chain
        })

      _outcome =
        LlmHandler.execute(build_node(%{}), context, build_graph(), on_stream: fn _ -> :ok end)

      assert [{_request, opts}] = RecordingDispatcher.calls()
      policy = Keyword.fetch!(opts, :policy)
      assert policy.fallback_chain == chain
    end
  end
end
