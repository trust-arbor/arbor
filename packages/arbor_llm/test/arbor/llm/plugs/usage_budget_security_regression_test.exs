defmodule Arbor.LLM.Plugs.UsageBudgetSecurityRegressionTest do
  @moduledoc """
  A paid model call waits for a budget and counts against it.

  Nothing here reaches a provider. Req sends every plain call to a stub, and a
  stream, which leaves through Finch, goes to a listener on this machine. Both
  report `{:sent, path}`, so a call that was let through by mistake is seen.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Arbor.AI.LLMError
  alias Arbor.LLM
  alias Arbor.LLM.Adapter.LmStudio
  alias Arbor.LLM.Adapter.ReqLLM, as: Adapter
  alias Arbor.LLM.Adapter.ReqLLM.BoundedStream
  alias Arbor.LLM.{Call, Client, Message, Request, Tool, ToolLoop}
  alias Arbor.LLM.Plugs.{Dispatch, Record, Replay, Usage}
  alias Arbor.LLM.Plugs.Usage.{Budget, CostLedger}
  alias Arbor.LLM.TestSupport.TransportContract

  @moduletag :fast
  @moduletag :security_regression

  defmodule NoTools do
    def execute(_name, _args, _workdir, _opts), do: {:error, "there are no tools"}
  end

  @default "ARBOR_LLM_USAGE_BUDGET_USD"
  @unidentified "ARBOR_LLM_UNIDENTIFIED_USAGE_BUDGET_USD"

  @chat {"openrouter", "openai/gpt-4o-mini"}
  @embedding {"openai", "text-embedding-3-small"}
  @claude {"anthropic", "claude-sonnet-4-5"}

  @origins %{
    "openrouter" => "https://openrouter.ai",
    "openai" => "https://api.openai.com",
    "anthropic" => "https://api.anthropic.com"
  }

  # What the fake provider reports for one answer.
  @input 1000
  @output 500
  @cached 200

  # Room for one call.
  @barely 1.0e-9

  @key_names [:openrouter_api_key, :openai_api_key, :anthropic_api_key]

  @ways [
    :complete,
    :complete_single_attempt,
    :stream,
    :complete_streaming,
    :complete_streaming_single_attempt,
    :generate,
    :generate_object,
    :generate_with_tools,
    :public_stream,
    :stream_object,
    :tool_loop,
    :fresh_client,
    :embed_batch
  ]

  setup do
    llm_keys = [
      Usage,
      :pipeline,
      :recorder,
      :trusted_proxy_endpoints,
      :ollama,
      :lm_studio_base_url
    ]

    saved =
      for(key <- llm_keys, do: {:arbor_llm, key}) ++ for(key <- @key_names, do: {:req_llm, key})

    saved = Enum.map(saved, fn {app, key} -> {app, key, Application.fetch_env(app, key)} end)

    # Without a key of the person who runs this.
    names = [@default, @unidentified | Enum.map(@key_names, &String.upcase(to_string(&1)))]
    variables = Map.new(names, &{&1, System.get_env(&1)})
    client = :persistent_term.get({Client, :default_client}, nil)
    req_options = Req.default_options()

    on_exit(fn ->
      Enum.each(saved, fn
        {app, key, {:ok, value}} -> Application.put_env(app, key, value)
        {app, key, :error} -> Application.delete_env(app, key)
      end)

      Enum.each(variables, fn
        {name, nil} -> System.delete_env(name)
        {name, value} -> System.put_env(name, value)
      end)

      Req.default_options(req_options)

      if client,
        do: :persistent_term.put({Client, :default_client}, client),
        else: Client.clear_default_client()

      restart_ledger()
    end)

    # The state of a new installation: no budget, nothing spent.
    Enum.each([:pipeline, Usage], &Application.delete_env(:arbor_llm, &1))
    Enum.each(names, &System.delete_env/1)
    Enum.each(@key_names, &Application.put_env(:req_llm, &1, "operator-key"))
    restart_ledger()

    TransportContract.setup(routes(&[nil, @origins[&1]]))

    Req.Test.set_req_test_to_shared()
    Req.default_options(plug: {Req.Test, __MODULE__}, retry: false)
    stub(&answer/1)

    Client.set_default_client(client())
    {:ok, url: listen(&events/1)}
  end

  describe "without a budget" do
    for way <- @ways do
      @tag way: way
      test "security regression: #{way} sends nothing", %{way: way, url: url} do
        assert {:error, {:budget_not_configured, message}} = call(way, url)
        assert message =~ @default
        refute_receive {:sent, _}, 50
      end
    end

    test "security regression: the LM Studio adapter at a public address sends nothing" do
      Application.put_env(:arbor_llm, :lm_studio_base_url, "https://models.example.com/v1")
      route("lm_studio_owned", "m", "https://models.example.com")

      for fun <- [:complete, :complete_single_attempt] do
        assert {:error, {:budget_not_configured, message}} =
                 apply(LmStudio, fun, [request({"lm_studio_owned", "m"}), []])

        assert message =~ @default
      end

      refute_receive {:sent, _}, 50
    end

    test "security regression: a pipeline of one's own cannot drop the check", %{url: url} do
      Application.put_env(:arbor_llm, :pipeline, [Dispatch])
      assert {:error, {:budget_not_configured, _}} = call(:complete, url)
      refute_receive {:sent, _}, 50
    end

    test "security regression: a person reads which variable to set, in full", %{url: url} do
      assert {:error, reason} = call(:complete, url)
      assert %{type: :budget, retryable: false, message: message} = LLMError.classify(reason)
      assert message =~ @default
      assert message =~ "openrouter is paid"
      refute message =~ "..."
    end

    test "the log says it once, for a caller that keeps the reason to itself", %{url: url} do
      log = capture_log(fn -> for _ <- 1..3, do: call(:complete, url) end)
      assert [_, _] = String.split(log, "Set #{@default} to an amount")
    end

    test "security regression: zero, a negative amount and a typing error are no budget", %{
      url: url
    } do
      for value <- ["0", "-5", "$5", "5,00", "five"] do
        System.put_env(@default, value)
        assert {:error, {:budget_not_configured, message}} = call(:complete, url)
        assert message =~ @default
      end

      refute_receive {:sent, _}, 50
    end

    test "security regression: a model without a price is not taken for free" do
      free = model_without_a_price()
      assert {:error, {:budget_not_configured, _}} = complete({"openrouter", free}, [])
      refute_receive {:sent, _}, 50
    end
  end

  describe "with a budget" do
    for way <- @ways do
      @tag way: way
      test "security regression: #{way} counts, and the next call is refused", %{
        way: way,
        url: url
      } do
        budget(default_max_cost_usd: price_of(way) * 0.9)

        assert {:ok, _} = way |> call(url) |> finish()
        assert_receive {:sent, _}
        assert_in_delta spent(), price_of(way), 1.0e-12

        assert {:error, :budget_exceeded} = call(way, url)
        refute_receive {:sent, _}, 50
      end
    end

    test "security regression: a stream that the client collects counts too", %{url: url} do
      budget(default_max_cost_usd: price(@chat) * 0.9)
      assert {:ok, stream} = call(:stream, url)
      assert {:ok, %{text: ~s({"ok":true})}} = Client.collect_stream(stream)
      assert {:error, :budget_exceeded} = call(:stream, url)
    end

    test "security regression: a stream that is given up counts what was reported by then", %{
      url: url
    } do
      budget(default_max_cost_usd: price(@claude, @input, 0, 0) * 0.9)
      assert {:ok, stream} = Client.stream(client(), request(@claude), base_url: url)
      assert [_first] = Enum.take(stream, 1)
      assert {:error, :budget_exceeded} = Client.stream(client(), request(@claude), base_url: url)
    end

    test "security regression: the input of a stream counts when the last report omits it", %{
      url: url
    } do
      budget(default_max_cost_usd: price(@claude, @input, @output, @cached) * 0.9)
      assert {:ok, _} = stream_claude(url)
      assert {:error, :budget_exceeded} = stream_claude(url)
    end

    test "security regression: the amounts outlive the process of the first caller", %{url: url} do
      budget(default_max_cost_usd: price(@chat) * 0.9)
      assert {:ok, _} = Task.await(Task.async(fn -> call(:complete, url) end))
      assert {:error, :budget_exceeded} = Task.await(Task.async(fn -> call(:complete, url) end))
    end

    test "a call is counted once, at its price", %{url: url} do
      budget(default_max_cost_usd: price(@claude, @input, @output, @cached) * 1.5)
      assert {:ok, _} = stream_claude(url)
      assert {:ok, _} = stream_claude(url)
      assert {:error, :budget_exceeded} = stream_claude(url)
    end

    test "a model without a price is let through, with one warning" do
      budget(default_max_cost_usd: 0.000001)
      free = model_without_a_price()

      log =
        capture_log(fn ->
          for _ <- 1..3, do: assert({:ok, _} = complete({"openrouter", free}, []))
        end)

      assert length(String.split(log, "openrouter:" <> free)) == 2
    end
  end

  describe "from the moment a call leaves" do
    for way <- [:complete, :embed_batch, :complete_streaming] do
      @tag way: way
      test "security regression: #{way} counts when its time runs out", %{way: way} do
        budget(default_max_cost_usd: @barely)
        stub(fn _conn -> Process.sleep(:infinity) end)
        url = listen(fn _line -> [:wait] end)

        assert {:error, _} = call(way, url, timeout: 1_000)
        assert_receive {:sent, _}
        assert {:error, :budget_exceeded} = call(way, url, timeout: 1_000)
        refute_receive {:sent, _}, 50
      end
    end

    test "security regression: a call counts when its caller is killed", %{url: url} do
      budget(default_max_cost_usd: @barely)
      test = self()

      stub(fn _conn ->
        send(test, {:open, self()})
        Process.sleep(:infinity)
      end)

      caller = spawn(fn -> call(:complete, url) end)
      assert_receive {:open, worker}, 5_000
      monitor = Process.monitor(worker)
      Process.exit(caller, :kill)
      assert_receive {:DOWN, ^monitor, :process, _, _}, 5_000

      assert {:error, :budget_exceeded} = call(:complete, url, timeout: 1_000)
    end

    test "security regression: calls at the same time cannot pass the limit together", %{
      url: url
    } do
      budget(default_max_cost_usd: @barely)

      stub(fn conn ->
        Process.sleep(300)
        answer(conn)
      end)

      results =
        1..10
        |> Enum.map(fn _ -> Task.async(fn -> call(:complete, url) end) end)
        |> Task.await_many(20_000)

      assert [{:ok, _}] = results -- List.duplicate({:error, :budget_exceeded}, 9)
    end

    test "security regression: a stream that is given up counts", %{url: url} do
      budget(default_max_cost_usd: @barely)
      assert {:ok, stream} = call(:stream, url)
      assert [_first] = Enum.take(stream, 1)
      assert {:error, :budget_exceeded} = call(:stream, url)
    end

    test "security regression: what was received counts, whoever stops the stream" do
      budget(default_max_cost_usd: 100)
      test = self()

      # The prompt has 2 tokens, the answer 10,500.
      long = fn _line -> stream_of([delta(String.duplicate("word", 10_500))]) ++ [:wait] end

      assert {:ok, stream} = call(:stream, listen(long))
      assert [_first] = Enum.take(stream, 1)
      assert_in_delta spent(), price(@chat, 2, 11_000), 1.0e-12

      url = listen(long)

      reader =
        spawn(fn ->
          {:ok, stream} = call(:stream, url)

          Enum.each(stream, fn _first ->
            send(test, :received)
            Process.sleep(:infinity)
          end)
        end)

      monitor = Process.monitor(reader)
      assert_receive :received, 5_000
      Process.exit(reader, :kill)
      assert_receive {:DOWN, ^monitor, :process, _, _}, 5_000
      assert_in_delta spent(), 2 * price(@chat, 2, 11_000), 1.0e-12
    end

    test "security regression: a stream that is given up counts its estimate or its report", %{
      url: url
    } do
      budget(default_max_cost_usd: 100)

      # The provider reports the input at the start, with the cached tokens beside it.
      for {prompt, input, cached} <- [
            {"hello", @input, @cached},
            {String.duplicate("word", 50_000), 50_000, 0}
          ] do
        restart_ledger()
        request = %{request(@claude) | messages: [Message.new(:user, prompt)]}
        assert {:ok, stream} = Client.stream(client(), request, base_url: url)
        assert [_first] = Enum.take(stream, 1)
        assert_in_delta spent(), price(@claude, input, 1_000, cached), 1.0e-12
      end
    end

    test "security regression: a call that was not billed counts only while it is open", %{
      url: url
    } do
      budget(default_max_cost_usd: 100)
      test = self()
      alert = {:tls_alert, {:handshake_failure, ~c"no common cipher"}}

      for way <- [:complete, :embed_batch],
          failure <- [401, 500, :econnrefused, :nxdomain, alert] do
        stub(fn conn ->
          send(test, {:open, spent()})
          fail(conn, failure)
        end)

        assert {:error, _} = call(way, url)
        assert_receive {:open, amount}
        assert amount > 0
        assert spent() == 0, inspect({way, failure})
      end
    end

    test "security regression: a stream that was not billed counts only while it is open" do
      budget(default_max_cost_usd: 100)
      test = self()

      for way <- [:stream, :complete_streaming],
          status <- ["401 Unauthorized", "500 Internal Server Error"] do
        url =
          listen(fn _line ->
            send(test, {:open, spent()})
            ["HTTP/1.1 #{status}\r\ncontent-length: 0\r\nconnection: close\r\n\r\n"]
          end)

        _ = way |> call(url) |> finish()
        assert_receive {:open, amount}
        assert amount > 0
        assert spent() == 0, inspect({way, status})
      end

      # Nobody listens here.
      {:ok, socket} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
      {:ok, port} = :inet.port(socket)
      :ok = :gen_tcp.close(socket)

      assert {:error, _} = call(:complete_streaming, trust("http://127.0.0.1:#{port}"))
      assert spent() == 0
    end

    test "a call that fails before it leaves costs nothing", %{url: url} do
      budget(default_max_cost_usd: 100)
      Enum.each(@key_names, &Application.delete_env(:req_llm, &1))

      for way <- [:complete, :embed_batch, :complete_streaming] do
        assert {:error, _} = call(way, url)
        assert spent() == 0, inspect(way)
      end

      refute_receive {:sent, _}, 50
    end

    test "security regression: a gateway that stopped waiting is a timeout", %{url: url} do
      budget(default_max_cost_usd: @barely)
      stub(&fail(&1, 504))
      assert {:error, %{status: 504}} = call(:complete, url)
      assert {:error, :budget_exceeded} = call(:complete, url)
    end

    test "security regression: an answer without a token count counts as estimated", %{url: url} do
      budget(default_max_cost_usd: @barely)
      stub(&Req.Test.json(&1, Map.delete(chat_answer(), "usage")))
      assert {:ok, _} = call(:complete, url)
      assert {:error, :budget_exceeded} = call(:complete, url)
    end

    test "security regression: a request that the library sends again counts again", %{url: url} do
      budget(default_max_cost_usd: 100)
      stub(&fail(&1, :closed))

      assert {:error, _} = call(:complete_single_attempt, url)
      assert sent() == 1
      once = spent()
      assert once > 0

      assert {:error, _} = call(:complete, url)
      assert (again = sent()) > 1
      assert_in_delta spent(), once * (1 + again), 1.0e-12

      restart_ledger()
      budget(default_max_cost_usd: @barely)
      assert {:error, :budget_exceeded} = call(:complete, url)
      assert sent() == 1
    end

    test "security regression: the estimate is the input and 1,000 tokens of output", %{url: url} do
      budget(default_max_cost_usd: 100)
      test = self()

      stub(fn conn ->
        send(test, {:open, spent()})
        answer(conn)
      end)

      text = String.duplicate("word", 100_000)
      request = %{request(@chat) | messages: [Message.new(:user, text)]}
      assert {:ok, _} = Client.complete(client(), request, chat_opts(url, []))

      assert_receive {:open, amount}
      assert_in_delta amount, price(@chat, 100_000, 1_000), 1.0e-12
      assert_in_delta spent(), price(@chat), 1.0e-12
    end

    # With a list, since the answer of a provider cannot be read again.
    test "a stream that is read twice is settled once" do
      budget(default_max_cost_usd: 100)
      {provider, model} = @chat
      input = %{provider: provider, model: model, content: "hello", opts: []}

      call =
        :stream
        |> Call.new({provider <> ":" <> model, "hello", []})
        |> Call.put_metadata(%{sensitivity_input: input})

      last = ReqLLM.StreamChunk.meta(%{finish_reason: :stop, usage: chat_usage()})
      answer = {:ok, %BoundedStream{stream: [last]}}

      assert {:ok, admission} = Budget.admit(call)
      assert {:ok, %{stream: stream}} = Budget.charge(answer, admission)
      for _ <- 1..2, do: assert(Enum.to_list(stream) == [last])
      assert_in_delta spent(), price(@chat), 1.0e-12
    end

    test "an account does not go below zero", %{url: url} do
      budget(default_max_cost_usd: 100)

      stub(fn conn ->
        restart_ledger()
        answer(conn)
      end)

      assert {:ok, _} = call(:complete, url)
      assert spent() == 0
    end
  end

  describe "whose budget" do
    test "security regression: each agent has its own", %{url: url} do
      budget(default_max_cost_usd: price(@chat) * 0.9)
      assert {:ok, _} = as_agent("agent_a", url)
      assert {:error, :budget_exceeded} = as_agent("agent_a", url)
      assert {:ok, _} = as_agent("agent_b", url)
    end

    test "security regression: an agent's own limit comes before the general one", %{url: url} do
      budget(
        default_max_cost_usd: 100,
        agent_max_cost_usd: %{"agent_a" => price(@chat) * 0.9, "agent_b" => 0}
      )

      assert {:ok, _} = as_agent("agent_a", url)
      assert {:error, :budget_exceeded} = as_agent("agent_a", url)

      assert {:error, {:budget_not_configured, message}} = as_agent("agent_b", url)
      assert message =~ "agent_max_cost_usd"
    end

    test "security regression: a key passed with the call has its own", %{url: url} do
      budget(default_max_cost_usd: price(@chat) * 0.9)
      assert {:ok, _} = call(:complete, url, api_key: "key-a")
      assert {:error, :budget_exceeded} = call(:complete, url, api_key: "key-a")

      assert {:error, :budget_exceeded} =
               call(:complete, url,
                 api_key: "key-a",
                 provider_usage_context: %{principal_id: "agent_new"}
               )

      assert {:ok, _} = call(:complete, url, api_key: "key-b")
    end

    test "security regression: a limit on the operator's own key holds for every agent", %{
      url: url
    } do
      fingerprint = Base.encode16(:crypto.hash(:sha256, "operator-key"), case: :lower)

      budget(
        default_max_cost_usd: 100,
        key_max_cost_usd: %{fingerprint => price(@chat) * 0.9}
      )

      assert {:ok, _} = as_agent("agent_a", url)

      log =
        capture_log(fn ->
          assert {:error, :budget_exceeded} = as_agent("agent_b", url)
        end)

      refute log =~ "operator-key"
      refute log =~ fingerprint
    end

    test "security regression: calls without an agent have a limit of their own", %{url: url} do
      System.put_env(@default, "100")
      System.put_env(@unidentified, "0")

      # The operator's own key does not name anybody, also when a host passes it.
      for extra <- [[], [api_key: "operator-key"]] do
        assert {:error, {:budget_not_configured, message}} = call(:complete, url, extra)
        assert message =~ @unidentified
      end

      assert {:ok, _} = as_agent("agent_a", url)
    end

    test "the environment variable comes before the setting", %{url: url} do
      budget(default_max_cost_usd: price(@chat) * 0.9)
      System.put_env(@default, "100")
      assert {:ok, _} = call(:complete, url)
      assert {:ok, _} = call(:complete, url)

      System.put_env(@default, " ")
      assert {:error, :budget_exceeded} = call(:complete, url)
    end
  end

  test "security regression: nothing paid is sent while the amounts are not available", %{
    url: url
  } do
    budget(default_max_cost_usd: 100)
    _ = Supervisor.terminate_child(Arbor.LLM.Supervisor, CostLedger)
    assert {:error, {:budget_unavailable, _}} = call(:complete, url)
    refute_receive {:sent, _}, 50
  end

  describe "free without a budget" do
    test "a local model on this machine or on the own network" do
      for address <- [
            "http://localhost:11434/v1",
            "http://127.0.0.1:11434/v1",
            "http://[::1]:11434/v1",
            "http://10.1.2.3:11434/v1",
            "http://172.31.0.9:11434/v1",
            "http://192.168.1.9:11434/v1",
            "http://169.254.1.9:11434/v1",
            "http://100.64.0.1:11434/v1",
            "http://100.127.255.254:11434/v1",
            "http://[fd00::9]:11434/v1",
            "http://gpu.local:11434/v1",
            "http://gpu.internal:11434/v1",
            "http://gpu.lan:11434/v1",
            "http://gpu.home.arpa:11434/v1",
            "http://ollama:11434/v1"
          ] do
        assert {:ok, _} = ollama_at(address), address
        assert_receive {:sent, _}
      end
    end

    test "security regression: not a local provider at a public address" do
      for address <- [
            "https://ollama.com/v1",
            "http://203.0.113.9:11434/v1",
            "http://172.32.0.1:11434/v1",
            "http://100.63.255.255:11434/v1",
            "http://100.128.0.1:11434/v1",
            "http://[2001:db8::9]:11434/v1",
            "http://localhost.example.com:11434/v1",
            "http://10.example.com:11434/v1",
            "http://gpu.lan.example.com:11434/v1",
            "https://gpu.tail1234.ts.net/v1"
          ] do
        assert {:error, {:budget_not_configured, _}} = ollama_at(address), address
      end

      refute_receive {:sent, _}, 50
    end

    test "a local model that is streamed", %{url: url} do
      Application.put_env(:arbor_llm, :ollama, base_url: url <> "/v1")
      route("ollama", "llama3", url)
      assert {:ok, _} = Client.complete_streaming(client(), request({"ollama", "llama3"}), & &1)
      assert_receive {:sent, _}
    end

    test "a recording", %{url: url} do
      directory =
        Path.join(System.tmp_dir!(), "arbor_budget_#{System.unique_integer([:positive])}")

      File.mkdir_p!(directory)
      on_exit(fn -> File.rm_rf!(directory) end)
      Application.put_env(:arbor_llm, :recorder, fixtures_path: directory)

      budget(default_max_cost_usd: 100)
      Application.put_env(:arbor_llm, :pipeline, [Dispatch, Record])
      assert {:ok, %{embeddings: recorded}} = call(:embed_batch, url)
      assert_receive {:sent, _}

      Application.delete_env(:arbor_llm, Usage)
      Application.put_env(:arbor_llm, :pipeline, [Replay, Dispatch])
      assert {:ok, %{embeddings: ^recorded}} = call(:embed_batch, url)
      refute_receive {:sent, _}, 50
    end
  end

  test "the facade says what a person has to set, for paid providers only", %{url: url} do
    # The client library has one address for the coding plan and for zai_coder.
    for provider <- [:openrouter, "openrouter", "anthropic", "zai_coding_plan"],
        do: assert(LLM.budget_notice(provider) =~ @default)

    for free <- [:ollama, "lmstudio", :opencode_zen, :acp, "openai_oauth", nil],
        do: assert(LLM.budget_notice(free) == nil)

    budget(default_max_cost_usd: price(@chat) * 0.9)
    assert LLM.budget_notice("openrouter", "agent_a") == nil
    assert spent({:agent, "agent_a"}) == 0
    assert {:ok, _} = as_agent("agent_a", url)
    assert LLM.budget_notice("openrouter", "agent_a") =~ "used up"
    assert LLM.budget_notice("openrouter", "agent_b") == nil
  end

  # ── The ways out of the package ─────────────────────────────────────

  defp call(way, url, extra \\ [])

  defp call(way, url, extra) when way in [:complete, :complete_single_attempt, :stream],
    do: apply(Client, way, [client(), request(@chat), chat_opts(url, extra)])

  defp call(way, url, extra)
       when way in [:complete_streaming, :complete_streaming_single_attempt],
       do: apply(Client, way, [client(), request(@chat), fn _ -> :ok end, chat_opts(url, extra)])

  defp call(:generate, url, extra), do: LLM.generate(public_opts(url, extra))
  defp call(:generate_object, url, extra), do: LLM.generate_object(public_opts(url, extra))
  defp call(:public_stream, url, extra), do: LLM.stream(public_opts(url, extra))
  defp call(:stream_object, url, extra), do: LLM.stream_object(public_opts(url, extra))

  defp call(:generate_with_tools, url, extra) do
    tool = %Tool{name: "noop", description: "Does nothing", input_schema: %{"type" => "object"}}
    Client.generate_with_tools(client(), request(@chat), [tool], chat_opts(url, extra))
  end

  defp call(:tool_loop, url, extra),
    do:
      ToolLoop.run(
        client(),
        request(@chat),
        [tools: [], tool_executor: NoTools] ++ chat_opts(url, extra)
      )

  defp call(:fresh_client, _url, _extra),
    do: LLM.complete_with_fresh_client(request(@chat), 5_000)

  defp call(:embed_batch, _url, extra) do
    {provider, model} = @embedding
    LLM.embed_batch(provider, model, ["hello"], extra)
  end

  defp finish({:ok, stream}) when is_function(stream) or is_struct(stream, Stream),
    do: {:ok, Enum.to_list(stream)}

  defp finish({:ok, %{__struct__: module} = result}) do
    if Enumerable.impl_for(result) && module not in [MapSet, Range],
      do: {:ok, Enum.to_list(result)},
      else: {:ok, result}
  end

  defp finish(result), do: result

  defp as_agent(id, url),
    do: call(:complete, url, provider_usage_context: %{principal_id: id})

  defp complete(target, opts), do: Client.complete(client(), request(target), opts)

  defp stream_claude(url),
    do: Client.complete_streaming(client(), request(@claude), fn _ -> :ok end, base_url: url)

  defp ollama_at(address) do
    Application.put_env(:arbor_llm, :ollama, base_url: address, api_key: "operator-key")
    route("ollama", "llama3", address)
    complete({"ollama", "llama3"}, [])
  end

  defp client do
    Client.new(
      adapters: Map.new(~w(openrouter openai anthropic ollama lm_studio), &{&1, Adapter}),
      default_provider: "openrouter"
    )
  end

  defp request({provider, model}),
    do: %Request{provider: provider, model: model, messages: [Message.new(:user, "hello")]}

  defp chat_opts(url, extra), do: Keyword.merge([base_url: url <> "/api/v1"], extra)

  defp public_opts(url, extra) do
    {provider, model} = @chat
    [provider: provider, model: model, prompt: "hello", client_opts: chat_opts(url, extra)]
  end

  # ── Budget and prices ───────────────────────────────────────────────

  defp budget(settings), do: Application.put_env(:arbor_llm, Usage, settings)

  defp spent(account \\ :unidentified) do
    {:ok, usd} = CostLedger.spent(account)
    usd
  end

  # Stopping and starting the owner empties the amounts.
  defp restart_ledger do
    _ = Supervisor.terminate_child(Arbor.LLM.Supervisor, CostLedger)
    _ = Supervisor.restart_child(Arbor.LLM.Supervisor, CostLedger)
    :ok
  end

  # The catalog lists this one by the thousand tokens.
  defp price_of(:embed_batch), do: price(@embedding, @input, 0) * 1_000
  defp price_of(_chat), do: price(@chat)

  defp price({provider, model}, input \\ @input, output \\ @output, cached \\ 0) do
    {:ok, %{cost: cost}} = ReqLLM.model(provider <> ":" <> model)
    cached_rate = if cached > 0, do: cost.cache_read, else: 0
    (input * cost.input + output * cost.output + cached * cached_rate) / 1_000_000
  end

  defp model_without_a_price do
    %{id: id} =
      Enum.find(LLMDB.models(:openrouter), fn model ->
        match?(%{input: input, output: output} when input == 0 and output == 0, model.cost)
      end)

    for origin <- [nil, @origins["openrouter"]], do: route("openrouter", id, origin)
    id
  end

  # ── The fake provider ───────────────────────────────────────────────

  defp route(provider, model, address),
    do: TransportContract.allow([TransportContract.route(provider, model, :public, address)])

  defp routes(origins) do
    for {provider, model} <- [@chat, @embedding, @claude],
        id <- wire_ids(provider, model),
        origin <- origins.(provider),
        do: TransportContract.route(provider, id, :public, origin)
  end

  defp wire_ids(provider, model) do
    {:ok, resolved} = ReqLLM.model(provider <> ":" <> model)
    Enum.uniq([model, resolved.id])
  end

  # Every plain call comes here.
  defp stub(answer) do
    observer = self()

    Req.Test.stub(__MODULE__, fn conn ->
      # A new client first asks the local servers which models they have.
      if conn.method == "POST", do: send(observer, {:sent, conn.request_path})
      answer.(conn)
    end)
  end

  defp answer(conn) do
    if String.ends_with?(conn.request_path, "/embeddings") do
      Req.Test.json(conn, %{
        "data" => [%{"index" => 0, "embedding" => [0.1, 0.2]}],
        "usage" => %{"prompt_tokens" => @input, "total_tokens" => @input}
      })
    else
      Req.Test.json(conn, chat_answer())
    end
  end

  defp chat_answer do
    %{
      "id" => "a",
      "object" => "chat.completion",
      "created" => 1,
      "model" => "fixture",
      "choices" => [
        %{
          "index" => 0,
          "finish_reason" => "stop",
          "message" => %{"role" => "assistant", "content" => ~s({"ok":true})}
        }
      ],
      "usage" => chat_usage()
    }
  end

  defp fail(conn, status) when is_integer(status),
    do: Plug.Conn.send_resp(conn, status, ~s({"error":{"message":"no"}}))

  defp fail(conn, reason), do: Req.Test.transport_error(conn, reason)

  # How many requests came since the last time.
  defp sent do
    receive do
      {:sent, _} -> 1 + sent()
    after
      0 -> 0
    end
  end

  # The provider says that it was free. That must not count.
  defp chat_usage do
    %{
      "prompt_tokens" => @input,
      "completion_tokens" => @output,
      "total_tokens" => @input + @output,
      "total_cost" => 0,
      "cost" => 0
    }
  end

  # Every stream comes here. `answer` gives what to send for a request line.
  # At `:wait` the provider falls silent.
  defp listen(answer) do
    observer = self()

    {:ok, listener} =
      :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])

    {:ok, port} = :inet.port(listener)
    spawn_link(fn -> accept(listener, observer, answer) end)
    trust("http://127.0.0.1:#{port}")
  end

  defp trust(url) do
    trusted = %{"openrouter" => [url <> "/api/v1"], "anthropic" => [url]}
    Application.put_env(:arbor_llm, :trusted_proxy_endpoints, trusted)
    TransportContract.allow(routes(fn _provider -> [url] end))
    url
  end

  defp accept(listener, observer, answer) do
    with {:ok, socket} <- :gen_tcp.accept(listener) do
      [line | _] = socket |> read_request("") |> String.split("\r\n", parts: 2)
      send(observer, {:sent, line})

      Enum.each(answer.(line), fn
        :wait -> Process.sleep(:infinity)
        data -> :gen_tcp.send(socket, data)
      end)

      _ = :gen_tcp.shutdown(socket, :write)
      accept(listener, observer, answer)
    end
  end

  defp read_request(socket, read) do
    with [head, body] <- String.split(read, "\r\n\r\n", parts: 2),
         [_, length] <- Regex.run(~r/content-length: (\d+)/i, head),
         true <- byte_size(body) >= String.to_integer(length) do
      read
    else
      _ ->
        case :gen_tcp.recv(socket, 0, 5_000) do
          {:ok, more} -> read_request(socket, read <> more)
          {:error, _} -> read
        end
    end
  end

  defp events(line) do
    events = if line =~ "/messages", do: claude_events(), else: chat_events()
    stream_of(events) ++ ["0\r\n\r\n"]
  end

  defp stream_of(events) do
    [
      "HTTP/1.1 200 OK\r\ncontent-type: text/event-stream\r\n",
      "transfer-encoding: chunked\r\nconnection: close\r\n\r\n"
      | Enum.map(events, &[Integer.to_string(byte_size(&1), 16), "\r\n", &1, "\r\n"])
    ]
  end

  defp chat_events do
    [
      delta(~s({"ok":true})),
      chat_event([%{"index" => 0, "delta" => %{}, "finish_reason" => "stop"}], %{}),
      chat_event([], %{"usage" => chat_usage()}),
      "data: [DONE]\n\n"
    ]
  end

  defp delta(text),
    do: chat_event([%{"index" => 0, "delta" => %{"role" => "assistant", "content" => text}}], %{})

  defp chat_event(choices, extra) do
    %{"id" => "a", "object" => "chat.completion.chunk", "created" => 1, "model" => "fixture"}
    |> Map.put("choices", choices)
    |> Map.merge(extra)
    |> then(&("data: " <> Jason.encode!(&1) <> "\n\n"))
  end

  defp claude_events do
    [
      %{
        "type" => "message_start",
        "message" => %{
          "id" => "m",
          "type" => "message",
          "role" => "assistant",
          "model" => "claude-sonnet-4-5",
          "content" => [],
          "usage" => %{
            "input_tokens" => @input,
            "output_tokens" => 1,
            "cache_creation_input_tokens" => 0,
            "cache_read_input_tokens" => @cached
          }
        }
      },
      %{
        "type" => "content_block_start",
        "index" => 0,
        "content_block" => %{"type" => "text", "text" => ""}
      },
      %{
        "type" => "content_block_delta",
        "index" => 0,
        "delta" => %{"type" => "text_delta", "text" => "hi"}
      },
      %{"type" => "content_block_stop", "index" => 0},
      %{
        "type" => "message_delta",
        "delta" => %{"stop_reason" => "end_turn"},
        "usage" => %{"output_tokens" => @output}
      },
      %{"type" => "message_stop"}
    ]
    |> Enum.map(&"event: #{&1["type"]}\ndata: #{Jason.encode!(&1)}\n\n")
  end
end
