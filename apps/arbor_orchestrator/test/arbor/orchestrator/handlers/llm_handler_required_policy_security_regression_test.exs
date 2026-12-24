defmodule Arbor.Orchestrator.Handlers.LlmHandlerRequiredPolicySecurityRegressionTest do
  use ExUnit.Case, async: false
  @moduletag :fast
  @moduletag :security_regression

  alias Arbor.LLM.{Client, ContentPart, Response, StreamEvent}
  alias Arbor.Orchestrator.Engine.Context
  alias Arbor.Orchestrator.Handlers.LlmHandler
  alias Arbor.Orchestrator.TestSupport.RecordedRefusals

  defmodule Adapter do
    @behaviour Arbor.LLM.ProviderAdapter
    def provider, do: "sensitivity_local"
    def complete_single_attempt(request, opts), do: complete(request, opts)

    def complete_streaming_single_attempt(request, callback, opts),
      do: complete_streaming(request, callback, opts)

    def complete(request, opts) do
      record(request, opts)

      cond do
        Application.get_env(:arbor_orchestrator, :_policy_retry, false) and
          request.provider == "sensitivity_local" and request.model == "safe" ->
          {:error, :timeout}

        Application.get_env(:arbor_orchestrator, :_policy_tool_call, false) and
            request.tools != [] ->
          {:ok, tool_call()}

        true ->
          {:ok, response()}
      end
    end

    def complete_streaming(request, _callback, opts), do: complete(request, opts)

    def stream(request, opts) do
      record(request, opts)

      if Application.get_env(:arbor_orchestrator, :_policy_retry, false) and
           request.provider == "sensitivity_local" and request.model == "safe" do
        {:error, :timeout}
      else
        {:ok,
         [
           %StreamEvent{type: :delta, data: %{"text" => "fixture reply"}},
           %StreamEvent{type: :finish, data: %{"finish_reason" => "stop"}}
         ]}
      end
    end

    defp record(request, opts) do
      send(
        Application.fetch_env!(:arbor_orchestrator, :_policy_observer),
        {:transport_called, request.provider, request.model, opts}
      )
    end

    defp response do
      %Response{
        text: "fixture reply",
        content_parts: [ContentPart.text("fixture reply")],
        finish_reason: :stop
      }
    end

    defp tool_call do
      %Response{
        text: "",
        content_parts: [ContentPart.tool_call("fixture_call", "fixture.lookup", %{})],
        finish_reason: :tool_calls,
        raw: %{}
      }
    end
  end

  defmodule Tools do
    def execute("fixture.lookup", _args, _workdir, _opts), do: {:ok, "fixture result"}
  end

  defmodule FaultPolicy do
    def sensitivity_routing_decision(_, _, _, _) do
      case Application.fetch_env!(:arbor_orchestrator, :_policy_fault) do
        :raise -> raise "private policy failure"
        :exit -> exit(:private_policy_failure)
        :throw -> throw(:private_policy_failure)
        :malformed -> :invalid_decision
      end
    end
  end

  defmodule NativeDispatcher do
    @behaviour Arbor.LLM.Dispatcher
    def dispatch(_request, opts) do
      provider = Application.fetch_env!(:arbor_orchestrator, :_native_provider)
      route = %{provider: provider, destination: provider, model: "safe", runtime: "acp"}

      admission =
        case Keyword.get(opts, :route_authorizer) do
          nil -> :allow
          callback -> callback.(route)
        end

      with :allow <- admission do
        send(
          Application.fetch_env!(:arbor_orchestrator, :_policy_observer),
          {:native_called, route}
        )

        {:ok, %Response{text: "native reply", finish_reason: :stop}}
      else
        # The dispatcher in use does not say why either.
        _refused -> {:error, {:authorization_failed, :denied}}
      end
    end
  end

  setup do
    settings = [
      {:arbor_orchestrator, :_policy_observer, self()},
      {:arbor_orchestrator, :_policy_retry, false},
      {:arbor_orchestrator, :_policy_tool_call, false},
      {:arbor_orchestrator, :_native_provider, "sensitivity_remote"},
      {:arbor_orchestrator, :sensitivity_routing_module, Arbor.AI},
      {:arbor_llm, :llm_dispatcher, Arbor.AI.Runtime.Dispatch},
      {:arbor_orchestrator, :llm_provider_availability, fn _ -> true end},
      {:arbor_orchestrator, :llm_provider_fallbacks, %{}},
      {:arbor_orchestrator, :llm_fallback_providers, []},
      {:arbor_llm, :sensitivity_guarded_adapters,
       [
         Arbor.LLM.Adapter.ReqLLM,
         Arbor.LLM.Adapter.OAuthResponses,
         Arbor.LLM.Adapter.LmStudio,
         Arbor.Orchestrator.LlmRouting.SensitivityAdapter,
         Adapter
       ]},
      {:arbor_ai, :sensitivity_routing_overrides, %{"agent_sensitivity_probe" => :block}},
      {:arbor_ai, :backend_capabilities,
       %{
         sensitivity_local: %{
           default: [:public],
           models: %{
             "safe" => [:public, :confidential],
             "safe-fallback" => [:public, :confidential]
           }
         },
         sensitivity_remote: [:public]
       }},
      {:arbor_ai, :backend_trust_levels, %{}},
      {:arbor_capabilities, :egress_gate_enforcing, true}
    ]

    previous =
      Enum.map(settings, fn {app, key, _} -> {app, key, Application.fetch_env(app, key)} end)

    Enum.each(settings, fn {app, key, value} -> Application.put_env(app, key, value) end)

    on_exit(fn ->
      for {app, key, value} <- previous do
        case value do
          {:ok, configured} -> Application.put_env(app, key, configured)
          :error -> Application.delete_env(app, key)
        end
      end

      Application.delete_env(:arbor_orchestrator, :_policy_fault)
    end)

    RecordedRefusals.install!()
  end

  test "security regression: failed actual egress classification refuses before transport" do
    Application.put_env(:arbor_ai, :backend_trust_levels, :malformed_policy)
    assert_refused(execute(:ordinary), "arbor://egress")
  end

  test "security regression: failed actual sensitivity policy refuses before transport" do
    Application.put_env(:arbor_ai, :backend_capabilities, :malformed_policy)
    assert_refused(execute(:direct))
  end

  for fault <- [:raise, :exit, :throw, :malformed] do
    @fault fault
    test "security regression: required sensitivity policy #{@fault} refuses before transport" do
      Application.put_env(:arbor_orchestrator, :sensitivity_routing_module, FaultPolicy)
      Application.put_env(:arbor_orchestrator, :_policy_fault, @fault)
      assert_refused(execute(:direct))
    end
  end

  test "security regression: missing required sensitivity facade refuses before transport" do
    Application.put_env(
      :arbor_orchestrator,
      :sensitivity_routing_module,
      __MODULE__.MissingPolicy
    )

    assert_refused(execute(:direct))
  end

  test "security regression: unavailable pinned provider cannot fallback around sensitivity" do
    Application.put_env(:arbor_orchestrator, :llm_provider_fallbacks, %{
      "sensitivity_local" => [{"sensitivity_remote", "safe"}]
    })

    Application.put_env(:arbor_orchestrator, :llm_provider_availability, fn provider ->
      provider == "sensitivity_remote"
    end)

    assert_refused(execute(:direct))
  end

  for mode <- [:direct, :stream, :tools], kind <- [:provider, :model] do
    @mode mode
    @kind kind
    test "security regression: #{@mode} #{@kind} retry fallback rechecks final sensitivity" do
      Application.put_env(:arbor_orchestrator, :_policy_retry, true)

      fallback =
        if @kind == :provider,
          do: %{provider: "sensitivity_remote", model: "safe"},
          else: %{model: "unsafe"}

      outcome = execute(@mode, [fallback])
      assert_received {:transport_called, "sensitivity_local", "safe", _}
      refute_received {:transport_called, "sensitivity_remote", _, _}
      refute_received {:transport_called, _, "unsafe", _}
      assert outcome.status in [:fail, :partial_success], inspect(outcome)

      # Without tools, a chain never reaches another provider: the timeout is the answer.
      if @mode == :tools or @kind == :model, do: assert_stored_once()
    end
  end

  for mode <- [:direct, :stream, :tools] do
    @mode mode
    test "#{@mode} explicitly permitted model fallback reaches actual transport" do
      Application.put_env(:arbor_orchestrator, :_policy_retry, true)
      outcome = execute(@mode, [%{model: "safe-fallback"}])
      assert outcome.status == :success, inspect(outcome)
      assert_received {:transport_called, "sensitivity_local", "safe", _}
      assert_received {:transport_called, "sensitivity_local", "safe-fallback", opts}
      refute Keyword.has_key?(opts, :__orchestrator_sensitivity_scope__)
    end
  end

  test "security regression: the last call at the turn limit keeps the policy and the account" do
    Application.put_env(:arbor_orchestrator, :_policy_tool_call, true)

    outcome =
      execute(:tools, [], :confidential, nil,
        attrs: %{"max_turns" => "1"},
        tool_executor: Tools,
        run_id: "run_last_call"
      )

    assert outcome.status == :success, inspect(outcome)
    assert_received {:transport_called, "sensitivity_local", "safe", first}
    assert_received {:transport_called, "sensitivity_local", "safe", last}
    refute Keyword.has_key?(last, :__orchestrator_sensitivity_scope__)
    assert last[:sensitivity] == :confidential
    assert %{correlation_id: "run_last_call"} = first[:provider_usage_context]
    assert last[:provider_usage_context] == first[:provider_usage_context]
    assert RecordedRefusals.take() == []
  end

  for mode <- [:direct, :stream], field <- [:provider, :model] do
    @mode mode
    @field field
    test "security regression: #{@mode} middleware #{@field} rewrite requires exact transport admission" do
      replacement = if @field == :provider, do: "sensitivity_remote", else: "unsafe"
      middleware = fn request, next -> next.(Map.put(request, @field, replacement)) end
      assert_refused(execute(@mode, [], :confidential, middleware))
    end
  end

  test "security regression: native route also requires final sensitivity permission" do
    Application.put_env(:arbor_llm, :llm_dispatcher, NativeDispatcher)
    assert_refused(execute(:direct))
    refute_received {:native_called, _}
  end

  test "permitted native route preserves the existing Session callback" do
    Application.put_env(:arbor_llm, :llm_dispatcher, NativeDispatcher)
    Application.put_env(:arbor_orchestrator, :_native_provider, "sensitivity_local")
    outcome = execute(:direct)
    assert outcome.status == :success, inspect(outcome)
    assert_received {:native_called, %{provider: "sensitivity_local"}}
    assert_received {:session_admitted, %{provider: "sensitivity_local"}}
  end

  test "security regression: malformed existing route callback cannot become permission" do
    Application.put_env(:arbor_llm, :llm_dispatcher, NativeDispatcher)
    Application.put_env(:arbor_capabilities, :egress_gate_enforcing, false)
    outcome = execute(:ordinary, [], :confidential, nil, route_authorizer: :malformed)
    assert_refused(outcome)
  end

  test "public context preserves ordinary provider fallback" do
    Application.put_env(:arbor_orchestrator, :llm_provider_fallbacks, %{
      "sensitivity_local" => [{"sensitivity_remote", "safe"}]
    })

    Application.put_env(:arbor_orchestrator, :llm_provider_availability, fn provider ->
      provider == "sensitivity_remote"
    end)

    outcome = execute(:direct, [], :public)
    assert outcome.status == :success, inspect(outcome)
    assert_received {:transport_called, "sensitivity_remote", "safe", _}
  end

  test "security regression: a registered sensitivity wrapper cannot clear an unregistered inner local adapter" do
    registered = Application.fetch_env!(:arbor_llm, :sensitivity_guarded_adapters)

    Application.put_env(
      :arbor_llm,
      :sensitivity_guarded_adapters,
      List.delete(registered, Adapter)
    )

    outcome = execute(:direct, [], :restricted, nil, test_provider: "lm_studio")

    assert_refused(outcome)
    refute_received {:transport_called, "lm_studio", _, _}
  end

  test "security regression: a host-registered inner effect owner preserves restricted compute execution" do
    outcome = execute(:direct, [], :restricted, nil, test_provider: "lm_studio")

    assert outcome.status == :success, inspect(outcome)
    assert_received {:transport_called, "lm_studio", "safe", opts}
    assert Keyword.fetch!(opts, :sensitivity) == :restricted
    refute Keyword.has_key?(opts, :__orchestrator_sensitivity_scope__)
  end

  defp assert_refused(outcome, uri \\ "arbor://ai/sensitivity") do
    refute_received {:transport_called, _, _, _}
    assert outcome.status in [:fail, :partial_success], inspect(outcome)
    assert is_binary(outcome.failure_reason) and outcome.failure_reason != ""
    refute outcome.failure_reason =~ "private policy failure"
    assert_stored_once(uri)
  end

  # Before, nothing in the log of security events said that a call was refused because of
  # its content.
  defp assert_stored_once(uri \\ "arbor://ai/sensitivity") do
    assert [{"agent_sensitivity_probe", ^uri, _reason}] = RecordedRefusals.take()
  end

  defp execute(
         mode,
         fallbacks \\ [],
         sensitivity \\ :confidential,
         middleware \\ nil,
         extra_opts \\ []
       ) do
    {provider, extra_opts} = Keyword.pop(extra_opts, :test_provider, "sensitivity_local")
    {extra_attrs, extra_opts} = Keyword.pop(extra_opts, :attrs, %{})

    client =
      Client.new(
        adapters: %{provider => Adapter, "sensitivity_remote" => Adapter},
        default_provider: provider,
        model_catalog: %{},
        middleware: if(middleware, do: [middleware], else: []),
        stream_middleware: if(middleware, do: [middleware], else: [])
      )

    context =
      Context.new(%{
        "session.agent_id" => "agent_sensitivity_probe",
        "session.llm_provider" => provider,
        "session.llm_model" => "safe",
        "session.llm_fallback_chain" => fallbacks,
        "__data_sensitivity__" => sensitivity
      })

    attrs = %{
      "simulate" => "false",
      "prompt" => "private fixture prompt",
      "llm_provider" => provider,
      "llm_model" => "safe"
    }

    attrs = if mode == :tools, do: Map.put(attrs, "use_tools", "true"), else: attrs
    attrs = Map.merge(attrs, extra_attrs)
    parent = self()

    route = %{
      provider: provider,
      destination: provider,
      model: "safe",
      runtime: "arbor"
    }

    opts = [
      llm_client: client,
      frozen_egress_route: route,
      turn_egress_authorizer: fn exact ->
        send(parent, {:session_admitted, exact})
        :allow
      end
    ]

    opts = if mode == :stream, do: Keyword.put(opts, :on_stream, fn _ -> :ok end), else: opts

    opts =
      if mode == :ordinary,
        do: Keyword.drop(opts, [:turn_egress_authorizer, :frozen_egress_route]),
        else: opts

    opts = Keyword.merge(opts, extra_opts)

    LlmHandler.execute(
      %{id: "required-policy", attrs: attrs},
      context,
      %{attrs: %{"goal" => "fixture"}},
      opts
    )
  end
end
