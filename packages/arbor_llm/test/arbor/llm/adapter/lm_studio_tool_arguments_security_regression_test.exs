defmodule Arbor.LLM.Adapter.LmStudioToolArgumentsSecurityRegressionTest do
  @moduledoc """
  Security regression: a tool runs only on arguments the model gave.

  Before the fix the LM Studio adapter replaced tool-call arguments it could not
  accept (not a JSON object, or over the argument limits) with an empty map.
  ToolLoop refuses such arguments, but it never saw them, and ran the tool on
  whatever its defaults select.
  """
  use ExUnit.Case, async: false

  alias Arbor.LLM.{Client, Message, Request, ToolLoop}
  alias Arbor.LLM.Adapter.LmStudio
  alias Arbor.LLM.TestSupport.TransportContract

  @moduletag :fast
  @moduletag :security_regression

  @base_url "http://127.0.0.1:1/v1"

  @tools [
    %{
      "type" => "function",
      "function" => %{
        "name" => "lookup",
        "parameters" => %{"type" => "object", "properties" => %{}}
      }
    }
  ]

  # The executor runs in the process that called ToolLoop.run/3 (the test).
  defmodule Executor do
    def execute(name, args, _workdir, _opts) do
      send(self(), {:executed, name, args})
      {:ok, "tool ran"}
    end
  end

  setup do
    previous_options = Req.default_options()
    previous_url = Application.fetch_env(:arbor_llm, :lm_studio_base_url)

    on_exit(fn ->
      Req.default_options(previous_options)

      case previous_url do
        {:ok, url} -> Application.put_env(:arbor_llm, :lm_studio_base_url, url)
        :error -> Application.delete_env(:arbor_llm, :lm_studio_base_url)
      end
    end)

    Application.put_env(:arbor_llm, :lm_studio_base_url, @base_url)

    # The client admits the provider, then the adapter admits its endpoint.
    TransportContract.setup(
      for url <- [nil, @base_url] do
        TransportContract.route("lm_studio_owned", "model", :public, url)
      end
    )
  end

  for {label, arguments} <- [
        {"a JSON array", "[1,2]"},
        {"a JSON null", "null"},
        {"a value that is no string", [1, 2]}
      ] do
    @arguments arguments

    test "security regression: #{label} as tool arguments is refused and the tool does not run" do
      assert {{:ok, _response}, [_first, second]} = run(@arguments)

      refute_received {:executed, _name, _args}
      assert tool_result(second) =~ "{:invalid_tool_arguments, :map_required}"
    end
  end

  test "security regression: tool arguments over the size limit are refused and the tool does not run" do
    arguments = Jason.encode!(%{"query" => String.duplicate("x", 1_048_576)})

    assert {{:ok, _response}, [_first, second]} = run(arguments)

    refute_received {:executed, _name, _args}
    assert tool_result(second) =~ "{:invalid_tool_arguments, "
  end

  # Green before the fix as well: the bounded body decoder reads the arguments
  # inside the body and refuses the answer as a whole.
  test "security regression: truncated tool arguments end the run and the tool does not run" do
    assert {{:error, {:invalid_response_body, {:invalid_json, :malformed}}}, [_first]} =
             run(~s({"query": "x))

    refute_received {:executed, _name, _args}
  end

  test "an object runs the tool on its arguments, an empty or absent one on none" do
    for {arguments, expected} <- [
          {~s({"query":"x"}), %{"query" => "x"}},
          {"{}", %{}},
          {nil, %{}}
        ] do
      assert {{:ok, _response}, [_first, second]} = run(arguments)

      assert_received {:executed, "lookup", ^expected}
      assert tool_result(second) =~ "tool ran"
    end
  end

  # Answers the first request with one tool call and every later one with text.
  # Returns the result of the run and the request bodies.
  defp run(arguments) do
    test = self()
    ref = make_ref()
    requests = :counters.new(1, [])

    Req.default_options(
      adapter: fn request ->
        send(test, {ref, request.body |> IO.iodata_to_binary() |> Jason.decode!()})
        :counters.add(requests, 1, 1)
        body = if :counters.get(requests, 1) == 1, do: tool_call(arguments), else: answer()

        {request,
         Req.Response.new(
           status: 200,
           headers: [{"content-type", "application/json"}],
           body: Jason.encode!(%{"choices" => [body]})
         )}
      end
    )

    client =
      Client.new(
        adapters: %{"lm_studio_owned" => LmStudio},
        default_provider: "lm_studio_owned"
      )

    request = %Request{
      provider: "lm_studio_owned",
      model: "model",
      messages: [Message.new(:user, "look it up")]
    }

    result = ToolLoop.run(client, request, tools: @tools, tool_executor: Executor, max_turns: 3)
    {result, bodies(ref)}
  end

  defp tool_call(arguments) do
    %{
      "finish_reason" => "tool_calls",
      "message" => %{
        "content" => nil,
        "tool_calls" => [
          %{
            "id" => "call-1",
            "type" => "function",
            "function" => %{"name" => "lookup", "arguments" => arguments}
          }
        ]
      }
    }
  end

  defp answer, do: %{"finish_reason" => "stop", "message" => %{"content" => "done"}}

  defp bodies(ref) do
    receive do
      {^ref, body} -> [body | bodies(ref)]
    after
      0 -> []
    end
  end

  defp tool_result(body) do
    assert [%{"tool_call_id" => "call-1", "content" => content}] =
             Enum.filter(body["messages"], &(&1["role"] == "tool"))

    content
  end
end
