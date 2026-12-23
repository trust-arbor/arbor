defmodule Arbor.LLM.ToolLoopDiagnosticLeakSecurityRegressionTest do
  @moduledoc """
  Security regression: ToolLoop diagnostics carry no model output and no
  tool-result content.

  Before the fix `ToolLoop.run/3` wrote up to 1,200 characters of model
  reasoning and a 200-character preview of every successful tool result into
  the log at `:info`, inspected failed tool results and malformed provider
  responses into the log at `:warning`, and published argument, result and
  response-text previews on the agent signal bus with no sensitivity label.

  Roadmap item: llm-tool-loop-and-stream-logs-leak-model-output-and-tool-results.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Arbor.Contracts.Security.Taint
  alias Arbor.Contracts.Tool.CallFailure
  alias Arbor.LLM.{Client, ContentPart, Message, Request, Response, ToolLoop}
  alias Arbor.LLM.TestSupport.SensitivityFixture

  @moduletag :fast
  @moduletag :security_regression

  @probe :tool_loop_diagnostic_leak_probe
  @result_key :tool_loop_diagnostic_leak_result

  @secret "sk-live-SECRET-0123456789abcdef"
  @reasoning_marker "REASONING-MARKER-7f3a"
  @text_marker "TEXT-MARKER-55aa"
  @args_marker "ARGS-MARKER-91bc"
  @result_marker "RESULT-MARKER-c0de"
  @raw_marker "RAW-MARKER-0b7e"

  @tools [
    %{
      "type" => "function",
      "function" => %{
        "name" => "lookup",
        "parameters" => %{"type" => "object", "properties" => %{}}
      }
    }
  ]

  defmodule Adapter do
    @behaviour Arbor.LLM.ProviderAdapter

    def provider, do: "tool_loop_diagnostic_leak_test"

    def complete(%Request{} = request, _opts) do
      controls = SensitivityFixture.get_controls(request.provider_options)
      {:ok, controls.respond.(request)}
    end
  end

  # The executor runs in the process that called ToolLoop.run/3 (the test).
  defmodule Executor do
    def execute(_name, _args, _workdir, _opts),
      do: Process.get(:tool_loop_diagnostic_leak_result)
  end

  # Stands in for the host signal bus: every emitted signal goes to the test.
  defmodule SignalProbe do
    def healthy?, do: true

    def emit(category, event, data, opts) do
      case Process.whereis(:tool_loop_diagnostic_leak_probe) do
        nil -> :ok
        pid -> send(pid, {:tool_loop_signal, category, event, data, opts})
      end

      :ok
    end
  end

  setup do
    SensitivityFixture.setup([Adapter])
    Process.register(self(), @probe)

    previous_signal_module = Application.fetch_env(:arbor_llm, :signal_module)
    previous_level = Logger.level()
    Application.put_env(:arbor_llm, :signal_module, SignalProbe)
    Logger.configure(level: :debug)

    on_exit(fn ->
      Logger.configure(level: previous_level)

      case previous_signal_module do
        {:ok, value} -> Application.put_env(:arbor_llm, :signal_module, value)
        :error -> Application.delete_env(:arbor_llm, :signal_module)
      end
    end)

    :ok
  end

  describe "security regression: logs at :info and above" do
    test "security regression: model reasoning and tool results are not logged at :info or above" do
      Process.put(@result_key, {:ok, "#{@result_marker} token #{@secret} end"})

      log =
        capture_log([level: :info], fn ->
          assert {:ok, _response} = run(one_tool_round(), sensitivity: :confidential)
        end)

      refute log =~ @reasoning_marker
      refute log =~ @secret
      refute log =~ @result_marker
      refute log =~ @args_marker
      refute log =~ @text_marker

      # The round is still attributable: sizes, counts, names and outcomes stay.
      assert log =~ "[ToolLoop] agent=system turn=0 tool_calls=1 reasoning_bytes="
      assert log =~ "[ToolLoop] tool=lookup result_bytes="
      assert log =~ "outcome=ok"
    end

    test "security regression: a failed tool call logs the shape of its reason, not the reason" do
      failures = [
        {:error, "upstream rejected the request carrying #{@secret}"},
        {:error, {:upstream_rejected, 502, "#{@result_marker} #{@secret}"}},
        {:error,
         CallFailure.new!(
           outcome: :failed,
           message: "#{@result_marker} upstream said #{@secret}",
           tool: "lookup"
         )}
      ]

      for failure <- failures do
        Process.put(@result_key, failure)

        log =
          capture_log([level: :info], fn ->
            assert {:ok, _response} = run(one_tool_round(), sensitivity: :confidential)
          end)

        refute log =~ @secret
        refute log =~ @result_marker
        assert log =~ "[ToolLoop] tool=lookup ERROR: "
      end

      # What remains is what code defines: atoms, struct names, kinds and sizes.
      Process.put(@result_key, {:error, {:upstream_rejected, 502, "#{@secret}"}})

      log =
        capture_log([level: :warning], fn ->
          assert {:ok, _response} = run(one_tool_round(), sensitivity: :confidential)
        end)

      assert log =~ "ERROR: {:upstream_rejected, integer, binary(#{byte_size(@secret)})}"
    end

    test "security regression: a tool name that is not a name is neither logged nor published" do
      Process.put(@result_key, {:ok, "done"})

      # A local model whose tool-call syntax was misparsed puts its output here.
      name = "lookup\n#{@text_marker} #{@secret}"
      args = %{"query" => "x", "#{@args_marker} #{@secret}" => "y"}

      log =
        capture_log([level: :info], fn ->
          run(one_tool_round(text: "", reasoning: nil, name: name, args: args))
        end)

      signals = drain_signals()
      payloads = inspect(signals, limit: :infinity, printable_limit: :infinity)

      for output <- [log, payloads], content <- [@secret, @text_marker, @args_marker] do
        refute output =~ content
      end

      assert log =~ "[ToolLoop] tool=<invalid-tool-name> "
      assert [%{tool: "<invalid-tool-name>"}] = for({:tool_call_completed, d} <- signals, do: d)
      assert [%{arg_keys: arg_keys}] = for({:tool_call_started, d} <- signals, do: d)
      assert "query" in arg_keys
    end

    test "security regression: a tool_calls finish with no tool-call parts logs counts, not content" do
      respond = fn request ->
        if request.tools == [] do
          %Response{text: "done", finish_reason: :stop, raw: %{}}
        else
          %Response{
            text: "",
            finish_reason: :tool_calls,
            content_parts: [ContentPart.text("#{@text_marker} half of a tool call #{@secret}")],
            raw: %{"content" => "#{@raw_marker} #{@secret}"}
          }
        end
      end

      log =
        capture_log([level: :info], fn ->
          assert {:ok, %{content: "done"}} = run(respond, sensitivity: :confidential)
        end)

      refute log =~ @text_marker
      refute log =~ @raw_marker
      refute log =~ @secret
      assert log =~ "finish_reason=tool_calls but no tool_call parts!"
    end

    test "security regression: the :debug preview passes through the secret redactor" do
      Process.put(@result_key, {:ok, "#{@result_marker} token #{@secret} end"})

      respond =
        one_tool_round(reasoning: "#{@reasoning_marker} the key is #{@secret}, use it carefully")

      log =
        capture_log(fn ->
          assert {:ok, _response} = run(respond, sensitivity: :confidential)
        end)

      refute log =~ @secret
      assert log =~ "[REDACTED]"

      # Raising the level is how an operator reads what a tool said when it
      # failed, whatever form its reason takes.
      for reason <- [
            "#{@result_marker} #{@secret}",
            {:upstream_rejected, 502, %{"note" => @result_marker, "password" => "hunter2"}},
            CallFailure.new!(outcome: :failed, message: "#{@result_marker} #{@secret}")
          ] do
        Process.put(@result_key, {:error, reason})

        log =
          capture_log(fn ->
            assert {:ok, _response} = run(one_tool_round(), sensitivity: :confidential)
          end)

        assert log =~ @result_marker
        assert log =~ "[REDACTED]"
        refute log =~ @secret
        refute log =~ "hunter2"
      end
    end

    test "security regression: a secret on the edge of a preview is redacted, not cut in half" do
      # Half a credential matches no pattern, so the redactor must see it whole:
      # both at the preview's own length and where the redactor stops reading.
      at_preview_edge = String.duplicate("x", 190) <> " " <> @secret
      at_scan_edge = "sk-" <> String.duplicate("a", 16_384 - 3 - 12) <> " " <> @secret

      for result <- [at_preview_edge, at_scan_edge] do
        Process.put(@result_key, {:ok, result})

        log =
          capture_log(fn ->
            assert {:ok, _response} = run(one_tool_round(), sensitivity: :confidential)
          end)

        refute log =~ "sk-live"
        assert log =~ "result_preview="
      end
    end
  end

  describe "security regression: agent signal payloads" do
    test "security regression: a non-public turn publishes a sensitivity label and no content previews" do
      Process.put(@result_key, {:ok, "#{@result_marker} token #{@secret} end"})

      assert {:ok, _response} = run(one_tool_round(), sensitivity: :confidential)

      signals = drain_signals()
      assert [completed] = for({:tool_call_completed, data} <- signals, do: data)

      refute Map.has_key?(completed, :args_preview)
      refute Map.has_key?(completed, :result_preview)
      assert completed.sensitivity in [:confidential, :restricted]

      # Everything a consumer needs to follow the call without its content.
      assert %{agent_id: "system", tool: "lookup", success: true, outcome: :ok} = completed
      assert is_integer(completed.duration_ms)

      responses = for {:tool_loop_response, data} <- signals, do: data
      assert [_first_round, _final_round] = responses

      for response <- responses do
        refute Map.has_key?(response, :text_preview)
        assert response.sensitivity in [:confidential, :restricted]
        assert is_integer(response.text_length)
      end

      assert_no_content(signals)
    end

    test "security regression: a credential in a tool result withholds the previews with no label declared" do
      Process.put(@result_key, {:ok, "#{@result_marker} token #{@secret} end"})

      # Nothing marks this turn sensitive: the scan of the call itself must.
      assert {:ok, _response} = run(one_tool_round(text: "", reasoning: nil, args: %{}))

      signals = drain_signals()
      assert [completed] = for({:tool_call_completed, data} <- signals, do: data)

      refute Map.has_key?(completed, :args_preview)
      refute Map.has_key?(completed, :result_preview)
      assert completed.sensitivity in [:confidential, :restricted]

      payloads = inspect(signals, limit: :infinity, printable_limit: :infinity)
      refute payloads =~ @secret
      refute payloads =~ @result_marker
    end

    test "security regression: the tool taint's label withholds the previews of an ordinary turn" do
      Process.put(@result_key, {:ok, "#{@result_marker} an ordinary result"})

      # The orchestrator's default taint for model output: sensitivity :internal.
      taint = %Taint{
        level: :derived,
        sensitivity: :internal,
        sanitizations: 0,
        confidence: :plausible,
        source: "llm_output",
        chain: ["llm_output"]
      }

      assert {:ok, _response} = run(one_tool_round(), tool_taint: taint)

      signals = drain_signals()
      assert [completed] = for({:tool_call_completed, data} <- signals, do: data)

      refute Map.has_key?(completed, :args_preview)
      refute Map.has_key?(completed, :result_preview)
      assert completed.sensitivity == :internal

      assert_no_content(signals)
    end

    test "security regression: what the model was sent labels the calls it makes" do
      # The call itself looks harmless: only the request says otherwise, by a
      # label on a message or by a credential the model may restate unrecognizably.
      for message <- [
            Message.new(:user, "look it up", %{sensitivity: :confidential}),
            Message.new(:user, "look it up with #{@secret}")
          ] do
        Process.put(@result_key, {:ok, "#{@result_marker} an ordinary result"})

        assert {:ok, _response} = run(one_tool_round(), messages: [message])

        signals = drain_signals()
        assert [completed] = for({:tool_call_completed, data} <- signals, do: data)

        refute Map.has_key?(completed, :args_preview)
        refute Map.has_key?(completed, :result_preview)
        assert completed.sensitivity in [:confidential, :restricted]

        assert_no_content(signals)
      end
    end

    test "security regression: an unclassifiable tool result is published as restricted, without previews" do
      marker = "UNCLASSIFIABLE-MARKER-3a9d"
      Process.put(@result_key, {:error, {:upstream_failed, self(), marker}})

      _result = run(one_tool_round(text: "", reasoning: nil, args: %{}))

      signals = drain_signals()
      assert [completed] = for({:tool_call_completed, data} <- signals, do: data)

      refute Map.has_key?(completed, :args_preview)
      refute Map.has_key?(completed, :result_preview)
      assert completed.sensitivity == :restricted

      refute inspect(signals, limit: :infinity, printable_limit: :infinity) =~ marker
    end

    test "security regression: a public turn keeps the preview keys consumers read and is labelled public" do
      Process.put(@result_key, {:ok, "the weather in Lisbon is mild"})

      respond =
        one_tool_round(
          text: "checking the forecast",
          reasoning: nil,
          args: %{"url" => "https://forecast.example/lisbon"}
        )

      assert {:ok, _response} = run(respond)

      signals = drain_signals()
      assert [completed] = for({:tool_call_completed, data} <- signals, do: data)

      assert Map.get(completed, :sensitivity) == :public
      assert completed.args_preview =~ "https://forecast.example/lisbon"
      assert completed.result_preview == "the weather in Lisbon is mild"
      assert %{tool: "lookup", success: true, outcome: :ok} = completed

      assert [first_round | _] = for({:tool_loop_response, data} <- signals, do: data)
      assert Map.get(first_round, :sensitivity) == :public
      assert first_round.text_preview == "checking the forecast"
    end

    test "security regression: a public preview still passes through the secret redactor" do
      # An unquoted assignment is not a classifier finding, so the turn stays
      # public; the redactor is the second line that keeps the value in.
      Process.put(@result_key, {:ok, "connect with password=hunter2-plain-value then retry"})

      assert {:ok, _response} =
               run(one_tool_round(text: "", reasoning: nil, args: %{"password" => "hunter2"}))

      signals = drain_signals()
      assert [completed] = for({:tool_call_completed, data} <- signals, do: data)

      assert Map.get(completed, :sensitivity) == :public
      assert completed.result_preview =~ "password=[REDACTED]"
      refute completed.result_preview =~ "hunter2"
      assert completed.args_preview =~ "[REDACTED]"
      refute completed.args_preview =~ "hunter2"
    end
  end

  defp one_tool_round(overrides \\ []) do
    text = Keyword.get(overrides, :text, "#{@text_marker} calling the lookup tool")

    reasoning =
      Keyword.get(
        overrides,
        :reasoning,
        "#{@reasoning_marker} I should look the record up before answering."
      )

    args = Keyword.get(overrides, :args, %{"query" => @args_marker})
    name = Keyword.get(overrides, :name, "lookup")

    fn request ->
      if Enum.any?(request.messages, &(&1.role == :tool)) do
        %Response{text: "final answer", finish_reason: :stop, raw: %{}}
      else
        %Response{
          text: text,
          reasoning_content: reasoning,
          finish_reason: :tool_calls,
          content_parts: [ContentPart.tool_call("call-1", name, args)],
          raw: %{}
        }
      end
    end
  end

  defp run(respond, opts \\ []) do
    {messages, opts} = Keyword.pop(opts, :messages, [Message.new(:user, "look it up")])

    client =
      Client.new(default_provider: Adapter.provider())
      |> Client.register_adapter(Adapter)

    request = %Request{
      provider: Adapter.provider(),
      model: "test",
      messages: messages,
      provider_options: SensitivityFixture.put_controls(%{respond: respond})
    }

    ToolLoop.run(
      client,
      request,
      [
        tools: @tools,
        tool_executor: Executor,
        max_turns: 3,
        prompt_sanitizer_nonce: "abcdefabcdefabcd"
      ] ++ opts
    )
  end

  defp drain_signals(acc \\ []) do
    receive do
      {:tool_loop_signal, :agent, event, data, _opts} -> drain_signals([{event, data} | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp assert_no_content(signals) do
    payloads = inspect(signals, limit: :infinity, printable_limit: :infinity)

    for content <- [@secret, @result_marker, @args_marker, @text_marker, @reasoning_marker] do
      refute payloads =~ content
    end
  end
end
