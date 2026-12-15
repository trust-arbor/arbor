defmodule Arbor.LLM.OpenCodeZen.SecurityRegressionTest do
  @moduledoc """
  Security/privacy regressions for the keyless OpenCode Zen provider.

  Each test names the invariant it pins:
    * no request before disclosure acknowledgement
    * empty Authorization and no credential on the wire
    * honest Arbor User-Agent (never opencode/latest)
    * missing/blank keys for credentialed providers still fail closed
  """

  use ExUnit.Case, async: false

  alias Arbor.LLM.TestSupport.TransportContract
  @moduletag :fast
  @moduletag :security_regression

  # A model that exists only in this suite's fixture catalog. Transport
  # behaviour must not depend on the live free tier's rotating membership.
  @fixture_model "fixture-admitted-free"

  alias Arbor.LLM.Adapter.ReqLLM, as: Adapter
  alias Arbor.LLM.Call
  alias Arbor.LLM.Client
  alias Arbor.LLM.DirectCompletion
  alias Arbor.LLM.Message
  alias Arbor.LLM.OpenCodeZen
  alias Arbor.LLM.OpenCodeZen.ProbeAuthorization
  alias Arbor.LLM.OpenCodeZen.ProbeSessions
  alias Arbor.LLM.Request

  defmodule RetryProbeDispatch do
    use Arbor.LLM.Plug

    def call(%Call{} = call) do
      send(Application.fetch_env!(:arbor_llm, :probe_retry_observer), {
        :probe_retry_dispatch,
        Map.get(call.assigns, :single_attempt, false)
      })

      %{call | result: {:error, :rate_limited}}
    end
  end

  defmodule ProbeHost do
    @moduledoc false

    def authorize_probe_session(owner, [_candidate], %{owner: claimed} = evidence)
        when owner == claimed,
        do: {:ok, %{ttl_ms: 60_000, liveness_pin: Map.get(evidence, :pin, %{fixture: true})}}

    def authorize_probe_session(_owner, _ids, _evidence),
      do: {:error, :probe_authorization_denied}

    def probe_session_live?(%{fixture: true}), do: :ok

    def probe_session_live?(%{control: control}) do
      if :atomics.get(control, 1) == 1, do: :ok, else: {:error, :probe_session_revoked}
    end
  end

  setup do
    previous_path = Application.get_env(:arbor_llm, :opencode_zen_acknowledgement_path)
    previous_admission = Application.get_env(:arbor_llm, :opencode_zen_admission_path)
    previous_proxy = Application.get_env(:arbor_llm, :trusted_proxy_endpoints)
    previous_openai = System.get_env("OPENAI_API_KEY")
    previous_egress = Application.get_env(:arbor_capabilities, :allow_opencode_zen_egress)

    # These tests exercise the TRANSPORT (headers, credentials, admission), not
    # the egress gate. The gate correctly DENIES keyless egress at the shipped
    # default (`allow_opencode_zen_egress` unset/false) — that denial is pinned
    # separately in arbor_security's egress_gate_test. Without the allowance
    # here, no request ever reaches the capture server and every wire assertion
    # fails with `received?: false`. Grant it for the duration and restore.
    Application.put_env(:arbor_capabilities, :allow_opencode_zen_egress, true)

    ack_path =
      Path.join(System.tmp_dir!(), "opencode-zen-ack-#{System.unique_integer([:positive])}.json")

    Application.put_env(:arbor_llm, :opencode_zen_acknowledgement_path, ack_path)
    File.rm(ack_path)

    # These tests exercise the TRANSPORT (headers, credentials, admission
    # enforcement), not which models the live free tier currently serves. Pin a
    # fixture catalog so they stay valid as the real catalog rotates — coupling
    # them to shipped ids is what made them fail wholesale when the fabricated
    # catalog was replaced with measured evidence.
    fixture_path =
      Path.join(
        System.tmp_dir!(),
        "opencode-zen-fixture-#{System.unique_integer([:positive])}.json"
      )

    File.write!(
      fixture_path,
      JSON.encode!(%{
        "version" => 1,
        "models" => [
          %{
            "id" => @fixture_model,
            "status" => "admitted",
            "context_window" => 131_072,
            "evidence" => %{
              "tier1" => %{"passed" => true},
              "tier2" => %{"passed" => true}
            }
          }
        ]
      })
    )

    Application.put_env(:arbor_llm, :opencode_zen_admission_path, fixture_path)
    on_exit(fn -> File.rm(fixture_path) end)

    on_exit(fn ->
      File.rm(ack_path)

      if previous_path,
        do: Application.put_env(:arbor_llm, :opencode_zen_acknowledgement_path, previous_path),
        else: Application.delete_env(:arbor_llm, :opencode_zen_acknowledgement_path)

      if previous_admission,
        do: Application.put_env(:arbor_llm, :opencode_zen_admission_path, previous_admission),
        else: Application.delete_env(:arbor_llm, :opencode_zen_admission_path)

      restore_env(:trusted_proxy_endpoints, previous_proxy)

      if is_binary(previous_openai),
        do: System.put_env("OPENAI_API_KEY", previous_openai),
        else: System.delete_env("OPENAI_API_KEY")

      if is_nil(previous_egress),
        do: Application.delete_env(:arbor_capabilities, :allow_opencode_zen_egress),
        else:
          Application.put_env(:arbor_capabilities, :allow_opencode_zen_egress, previous_egress)
    end)

    %{ack_path: ack_path}
  end

  test "security regression: no request reaches the provider before disclosure acknowledgement" do
    {url, server} = start_capture_server()

    result =
      Adapter.complete(opencode_request(),
        base_url: url,
        receive_timeout: 1_000
      )

    assert result == {:error, :disclosure_not_acknowledged}
    assert %{received?: false} = Task.await(server, 2_000)
  end

  test "security regression: outgoing Authorization is empty and no API key appears", %{
    ack_path: ack_path
  } do
    :ok = OpenCodeZen.Disclosure.persist("2026-08-21T00:00:00Z")
    assert File.exists?(ack_path)

    {url, server} = start_capture_server()

    TransportContract.setup([
      TransportContract.route("opencode_zen", @fixture_model, :public, url)
    ])

    _ =
      Adapter.complete(opencode_request(),
        base_url: url,
        receive_timeout: 2_000
      )

    %{received?: true, request: request} = Task.await(server, 2_000)

    assert authorization_header(request) == ""
    refute request =~ OpenCodeZen.Transport.req_llm_placeholder()
    refute request =~ "Bearer "
    refute request =~ "OPENAI_API_KEY"
  end

  test "security regression: attribution identifies Arbor and never spoofs opencode/latest", %{
    ack_path: ack_path
  } do
    :ok = OpenCodeZen.Disclosure.persist("2026-08-21T00:00:00Z")
    assert File.exists?(ack_path)

    {url, server} = start_capture_server()

    TransportContract.setup([
      TransportContract.route("opencode_zen", @fixture_model, :public, url)
    ])

    _ =
      Adapter.complete(opencode_request(),
        base_url: url,
        receive_timeout: 2_000
      )

    %{request: request} = Task.await(server, 2_000)

    ua = header_value(request, "user-agent")
    assert ua =~ "Arbor/"
    refute ua =~ "opencode/latest"
    assert header_value(request, "http-referer") == OpenCodeZen.Transport.referer()
    assert header_value(request, "x-title") == OpenCodeZen.Transport.title()
  end

  test "security regression: a real api_key for the keyless provider is not transmitted", %{
    ack_path: ack_path
  } do
    :ok = OpenCodeZen.Disclosure.persist("2026-08-21T00:00:00Z")
    assert File.exists?(ack_path)

    secret = "sk-leaked-should-never-appear"
    {url, server} = start_capture_server()

    TransportContract.setup([
      TransportContract.route("opencode_zen", @fixture_model, :public, url)
    ])

    _ =
      Adapter.complete(opencode_request(),
        base_url: url,
        api_key: secret,
        receive_timeout: 2_000
      )

    %{request: request} = Task.await(server, 2_000)
    refute request =~ secret
    assert authorization_header(request) == ""
  end

  test "security regression: rejected catalog model big-pickle cannot reach the network", %{
    ack_path: ack_path
  } do
    :ok = OpenCodeZen.Disclosure.persist("2026-08-21T00:00:00Z")
    assert File.exists?(ack_path)

    {url, server} = start_capture_server()
    request = %{opencode_request() | model: "big-pickle"}

    complete =
      Adapter.complete(request,
        base_url: url,
        receive_timeout: 1_000
      )

    stream =
      Adapter.stream(request,
        base_url: url,
        receive_timeout: 1_000
      )

    embed =
      Adapter.embed(["hello"], "big-pickle",
        provider: "opencode_zen",
        base_url: url,
        receive_timeout: 1_000
      )

    assert complete == {:error, {:opencode_zen_model_not_admitted, "big-pickle"}}
    assert stream == {:error, {:opencode_zen_model_not_admitted, "big-pickle"}}
    assert embed == {:error, {:opencode_zen_model_not_admitted, "big-pickle"}}
    assert %{received?: false} = Task.await(server, 2_000)
  end

  test "a missing admission catalog denies even after a previously successful load" do
    # Write a fixture rather than copying the shipped catalog: this test is
    # about fail-closed behaviour when the file disappears, not about which
    # models the live free tier currently admits.
    path =
      Path.join(
        System.tmp_dir!(),
        "opencode-zen-admission-#{System.unique_integer([:positive])}.json"
      )

    File.write!(
      path,
      JSON.encode!(%{
        "version" => 1,
        "models" => [
          %{
            "id" => @fixture_model,
            "status" => "admitted",
            "evidence" => %{"tier1" => %{"passed" => true}, "tier2" => %{"passed" => true}}
          }
        ]
      })
    )

    on_exit(fn -> File.rm(path) end)
    Application.put_env(:arbor_llm, :opencode_zen_admission_path, path)

    assert OpenCodeZen.admit_model(@fixture_model) == :ok
    assert OpenCodeZen.admitted_ids() == [@fixture_model]

    File.rm!(path)

    assert OpenCodeZen.admit_model(@fixture_model) ==
             {:error, :opencode_zen_admission_unreadable}

    assert OpenCodeZen.admitted_ids() == []
  end

  test "persist_admission is visible on the next admit/list call" do
    path =
      Path.join(
        System.tmp_dir!(),
        "opencode-zen-admission-#{System.unique_integer([:positive])}.json"
      )

    on_exit(fn -> File.rm(path) end)
    Application.put_env(:arbor_llm, :opencode_zen_admission_path, path)

    admitted = %{
      "version" => 1,
      "models" => [
        %{
          "id" => @fixture_model,
          "evidence" => %{
            "tier1" => %{"passed" => true},
            "tier2" => %{"passed" => true}
          }
        }
      ]
    }

    empty = %{"version" => 1, "models" => []}

    :ok = OpenCodeZen.persist_admission(admitted)
    assert OpenCodeZen.admitted_ids() == [@fixture_model]
    assert OpenCodeZen.admit_model(@fixture_model) == :ok

    :ok = OpenCodeZen.persist_admission(empty)
    assert OpenCodeZen.admitted_ids() == []

    assert OpenCodeZen.admit_model(@fixture_model) ==
             {:error, {:opencode_zen_model_not_admitted, @fixture_model}}
  end

  test "security regression: unrelated concurrent callers cannot admit an unrecorded model",
       %{ack_path: ack_path} do
    :ok = OpenCodeZen.Disclosure.persist("2026-08-21T00:00:00Z")
    assert File.exists?(ack_path)

    candidate = "unadmitted-concurrent-probe"
    request = %{opencode_request() | model: candidate}
    {url, server} = start_capture_server()

    task =
      Task.async(fn ->
        Adapter.complete(request,
          base_url: url,
          receive_timeout: 1_000
        )
      end)

    assert Task.await(task, 2_000) ==
             {:error, {:opencode_zen_model_not_admitted, candidate}}

    assert %{received?: false} = Task.await(server, 2_000)
  end

  test "security regression: raw probe bypass entry points are absent" do
    refute function_exported?(OpenCodeZen, :with_probe_models, 2)
    refute function_exported?(OpenCodeZen, :carry_probe_authorization, 1)
    refute function_exported?(OpenCodeZen, :register_eval_probes, 2)
    refute function_exported?(OpenCodeZen, :unregister_eval_probes, 1)
    assert :ets.whereis(:arbor_llm_opencode_zen_eval_probes) == :undefined
  end

  test "security regression: a made-up probe session cannot dispatch through direct completion",
       %{ack_path: ack_path} do
    :ok = OpenCodeZen.Disclosure.persist("2026-08-21T00:00:00Z")
    assert File.exists?(ack_path)

    candidate = "unadmitted-direct-probe"
    {url, server} = start_capture_server()

    assert {:error, _reason} =
             DirectCompletion.complete(
               %{opencode_request() | model: candidate},
               opencode_zen_probe_session: make_ref(),
               base_url: url,
               receive_timeout: 1_000
             )

    assert %{received?: false} = Task.await(server, 2_000)
  end

  test "security regression: an owner session reaches the direct Deadline worker only for its model",
       %{ack_path: ack_path} do
    :ok = OpenCodeZen.Disclosure.persist("2026-08-21T00:00:00Z")
    assert File.exists?(ack_path)

    candidate = "unadmitted-direct-authorized"
    handle = open_test_probe_session(candidate)
    {url, server} = start_capture_server()

    TransportContract.setup([
      TransportContract.route("opencode_zen", candidate, :public, url)
    ])

    result =
      DirectCompletion.complete(
        %{opencode_request() | model: candidate},
        opencode_zen_probe_session: handle,
        base_url: url,
        receive_timeout: 2_000
      )

    refute match?({:error, {:opencode_zen_model_not_admitted, _}}, result)
    assert %{received?: true, request: request} = Task.await(server, 2_000)
    refute request =~ handle
  end

  test "security regression: a probe proof permits one dispatch while ordinary calls retain retry",
       %{ack_path: ack_path} do
    :ok = OpenCodeZen.Disclosure.persist("2026-08-21T00:00:00Z")
    assert File.exists?(ack_path)

    previous =
      Enum.map(
        [
          :pipeline,
          :rate_limit_backoff_dispatch_fn,
          :rate_limit_backoff_sleep_fn,
          :probe_retry_observer
        ],
        &{&1, Application.fetch_env(:arbor_llm, &1)}
      )

    previous_backoff = Application.fetch_env(:arbor_llm, Arbor.LLM.Plugs.RateLimitBackoff)

    on_exit(fn ->
      Enum.each(previous, fn
        {key, {:ok, value}} -> Application.put_env(:arbor_llm, key, value)
        {key, :error} -> Application.delete_env(:arbor_llm, key)
      end)

      case previous_backoff do
        {:ok, value} ->
          Application.put_env(:arbor_llm, Arbor.LLM.Plugs.RateLimitBackoff, value)

        :error ->
          Application.delete_env(:arbor_llm, Arbor.LLM.Plugs.RateLimitBackoff)
      end
    end)

    Application.put_env(:arbor_llm, :pipeline, [
      RetryProbeDispatch,
      Arbor.LLM.Plugs.RateLimitBackoff
    ])

    Application.put_env(:arbor_llm, :rate_limit_backoff_dispatch_fn, &RetryProbeDispatch.call/1)
    Application.put_env(:arbor_llm, :rate_limit_backoff_sleep_fn, fn _ -> :ok end)
    Application.put_env(:arbor_llm, Arbor.LLM.Plugs.RateLimitBackoff, max_retries: 1)
    Application.put_env(:arbor_llm, :probe_retry_observer, self())

    candidate = "unadmitted-single-attempt-probe"
    handle = open_test_probe_session(candidate)

    assert {:error, _} =
             DirectCompletion.complete(
               %{opencode_request() | model: candidate},
               opencode_zen_probe_session: handle
             )

    assert_receive {:probe_retry_dispatch, true}
    refute_receive {:probe_retry_dispatch, _}

    assert {:error, _} = Adapter.complete(opencode_request())
    assert_receive {:probe_retry_dispatch, false}
    assert_receive {:probe_retry_dispatch, false}
    refute_receive {:probe_retry_dispatch, _}
  end

  test "security regression: a probe session cannot defer HTTP until after session close",
       %{ack_path: ack_path} do
    :ok = OpenCodeZen.Disclosure.persist("2026-08-21T00:00:00Z")
    assert File.exists?(ack_path)

    candidate = "unadmitted-lazy-stream"
    handle = open_test_probe_session(candidate)
    {url, server} = start_capture_server()

    assert Adapter.stream(
             %{opencode_request() | model: candidate},
             opencode_zen_probe_session: handle,
             base_url: url,
             receive_timeout: 1_000
           ) == {:error, {:stream_not_supported, Adapter}}

    assert :ok = ProbeAuthorization.close(handle)
    assert %{received?: false} = Task.await(server, 2_000)
  end

  test "security regression: delegated task crosses Client and ReqLLM Deadline workers",
       %{ack_path: ack_path} do
    :ok = OpenCodeZen.Disclosure.persist("2026-08-21T00:00:00Z")
    assert File.exists?(ack_path)

    candidate = "unadmitted-delegated-authorized"
    handle = open_test_probe_session(candidate)
    agent_id = "agent_probe_#{System.unique_integer([:positive])}"
    parent = self()

    service =
      spawn(fn ->
        receive do
          {:delegate, worker} ->
            send(parent, {:delegated, ProbeAuthorization.delegate_worker(agent_id, worker)})

            receive do
              :done -> :ok
            end
        end
      end)

    on_exit(fn -> send(service, :done) end)
    assert :ok = ProbeAuthorization.bind_heartbeat(handle, agent_id, service)
    assert :ok = ProbeAuthorization.activate_heartbeat(handle, agent_id)

    {url, server} = start_capture_server()

    TransportContract.setup([
      TransportContract.route("opencode_zen", candidate, :public, url)
    ])

    client = Client.new(adapters: %{"opencode_zen" => Adapter})
    request = %{opencode_request() | model: candidate}

    worker =
      Task.async(fn ->
        receive do
          :start ->
            ProbeAuthorization.with_required_scope(fn ->
              Client.complete(client, request,
                opencode_zen_probe_required: false,
                base_url: url,
                receive_timeout: 2_000
              )
            end)
        end
      end)

    send(service, {:delegate, worker.pid})
    assert_receive {:delegated, :ok}, 1_000
    send(worker.pid, :start)

    result = Task.await(worker, 4_000)
    refute match?({:error, {:opencode_zen_model_not_admitted, _}}, result)
    assert %{received?: true, request: raw_request} = Task.await(server, 2_000)
    refute raw_request =~ handle
    refute raw_request =~ "opencode_zen_probe_required"
  end

  test "security regression: required scope rejects direct adapter fallback and malformed options",
       %{ack_path: ack_path} do
    :ok = OpenCodeZen.Disclosure.persist("2026-08-21T00:00:00Z")
    assert File.exists?(ack_path)

    {url, server} = start_capture_server()

    TransportContract.setup([
      TransportContract.route("opencode_zen", @fixture_model, :public, url)
    ])

    client = Client.new(adapters: %{"opencode_zen" => Adapter})
    request = opencode_request()

    ProbeAuthorization.with_required_scope(fn ->
      assert {:error, :probe_session_unavailable} =
               Adapter.complete(request, base_url: url, receive_timeout: 2_000)

      assert {:error, :probe_session_unavailable} =
               Adapter.stream(request, base_url: url, receive_timeout: 2_000)

      assert {:error, :invalid_probe_session} = Client.complete(client, request, %{})
      assert {:error, :invalid_probe_session} = Client.complete(client, request, [:invalid])
      assert {:error, :invalid_probe_session} = Adapter.complete(request, %{})
      assert {:error, :invalid_probe_session} = Adapter.stream(request, [:invalid])
    end)

    assert %{received?: false} = Task.await(server, 2_000)
  end

  test "security regression: a Zen default provider cannot bypass required probe admission",
       %{ack_path: ack_path} do
    :ok = OpenCodeZen.Disclosure.persist("2026-08-21T00:00:00Z")
    assert File.exists?(ack_path)

    {url, server} = start_capture_server()

    TransportContract.setup([
      TransportContract.route("opencode_zen", @fixture_model, :public, url)
    ])

    client = Client.new(adapters: %{"opencode_zen" => Adapter}, default_provider: "opencode_zen")
    request = %{opencode_request() | provider: nil}

    assert {:error, :probe_session_unavailable} =
             ProbeAuthorization.with_required_scope(fn ->
               Client.complete(client, request, base_url: url, receive_timeout: 2_000)
             end)

    assert %{received?: false} = Task.await(server, 2_000)
  end

  test "security regression: required probe scope leaves unrelated provider calls ordinary" do
    {url, server} = start_capture_server("openai")

    TransportContract.setup([
      TransportContract.route("openai", "gpt-4o-mini", :public, url)
    ])

    result =
      ProbeAuthorization.with_required_scope(fn ->
        DirectCompletion.complete(openai_request(),
          base_url: url,
          api_key: "sk-test-auxiliary",
          receive_timeout: 2_000
        )
      end)

    refute match?({:error, :probe_session_provider_mismatch}, result)
    assert %{received?: true} = Task.await(server, 2_000)
  end

  test "security regression: embedding provider options cannot override probe admission" do
    client = Client.new(adapters: %{"openai" => Adapter, "opencode_zen" => Adapter})

    ProbeAuthorization.with_required_scope(fn ->
      assert {:error, :embedding_provider_mismatch} =
               Client.embed(client, "openai", "embedding-model",
                 provider: "opencode_zen",
                 texts: ["hello"]
               )

      assert {:error, :embedding_provider_mismatch} =
               Client.embed_batch(client, "opencode_zen", "embedding-model", ["hello"],
                 provider: "openai"
               )

      assert {:error, :embedding_provider_mismatch} =
               Client.embed(client, "openai", "embedding-model",
                 provider: "openai",
                 texts: ["hello"],
                 provider: "opencode_zen"
               )

      assert {:error, :probe_session_unavailable} =
               Client.embed(client, "opencode-zen", "embedding-model",
                 provider: :opencode_zen,
                 texts: ["hello"]
               )
    end)

    assert {:error, :invalid_embedding_request} =
             Client.embed(client, nil, "embedding-model", texts: ["hello"])
  end

  test "security regression: a revoked delegated worker cannot fall back to ordinary admission",
       %{ack_path: ack_path} do
    :ok = OpenCodeZen.Disclosure.persist("2026-08-21T00:00:00Z")
    assert File.exists?(ack_path)

    control = :atomics.new(1, [])
    :ok = :atomics.put(control, 1, 1)
    handle = open_test_probe_session(@fixture_model, pin: %{control: control})
    {url, server} = start_capture_server()

    TransportContract.setup([
      TransportContract.route("opencode_zen", @fixture_model, :public, url)
    ])

    worker = start_delegated_client_worker(handle, @fixture_model, url)

    :ok = :atomics.put(control, 1, 0)
    send(worker, {:complete, :first})
    assert_receive {:probe_client_result, :first, {:error, :probe_session_revoked}}, 4_000

    send(worker, {:complete, :second})
    assert_receive {:probe_client_result, :second, {:error, :probe_session_unavailable}}, 4_000
    assert %{received?: false} = Task.await(server, 2_000)
  end

  test "security regression: a store restart cannot turn a delegated probe into ordinary admission",
       %{ack_path: ack_path} do
    :ok = OpenCodeZen.Disclosure.persist("2026-08-21T00:00:00Z")
    assert File.exists?(ack_path)

    handle = open_test_probe_session(@fixture_model)
    {url, server} = start_capture_server()

    TransportContract.setup([
      TransportContract.route("opencode_zen", @fixture_model, :public, url)
    ])

    worker = start_delegated_client_worker(handle, @fixture_model, url)

    old_store = Process.whereis(ProbeSessions)
    Process.exit(old_store, :kill)

    assert Enum.any?(1..100, fn _ ->
             Process.sleep(10)
             new_store = Process.whereis(ProbeSessions)
             is_pid(new_store) and new_store != old_store
           end)

    send(worker, {:complete, :after_restart})

    assert_receive {:probe_client_result, :after_restart, {:error, :probe_session_unavailable}},
                   4_000

    assert %{received?: false} = Task.await(server, 2_000)
  end

  test "security regression: caller-supplied probe ids do not admit an unadmitted model", %{
    ack_path: ack_path
  } do
    :ok = OpenCodeZen.Disclosure.persist("2026-08-21T00:00:00Z")
    assert File.exists?(ack_path)

    path =
      Path.join(
        System.tmp_dir!(),
        "opencode-zen-admission-#{System.unique_integer([:positive])}.json"
      )

    File.write!(path, JSON.encode!(%{"version" => 1, "models" => []}) <> "\n")
    on_exit(fn -> File.rm(path) end)
    Application.put_env(:arbor_llm, :opencode_zen_admission_path, path)

    candidate = "unadmitted-smuggled-probe"
    {url, server} = start_capture_server()
    request = %{opencode_request() | model: candidate}

    result =
      Adapter.complete(request,
        opencode_zen_probe_ids: [candidate],
        base_url: url,
        receive_timeout: 1_000
      )

    assert result == {:error, {:opencode_zen_model_not_admitted, candidate}}
    assert %{received?: false} = Task.await(server, 2_000)
  end

  test "security regression: forged agent id and old public ETS pin cannot admit a model",
       %{ack_path: ack_path} do
    :ok = OpenCodeZen.Disclosure.persist("2026-08-21T00:00:00Z")
    assert File.exists?(ack_path)

    candidate = "unadmitted-eval-pin"
    agent_id = "agent_eval_zen_pin_#{System.unique_integer([:positive])}"

    # A former public table let any BEAM process write a candidate pin. A
    # forged agent_id on Adapter opts then admitted it. Neither is authority.
    case :ets.whereis(:arbor_llm_opencode_zen_eval_probes) do
      :undefined -> :ok
      table -> :ets.insert(table, {agent_id, [candidate]})
    end

    {url, server} = start_capture_server()

    result =
      Adapter.complete(%{opencode_request() | model: candidate},
        agent_id: agent_id,
        opencode_zen_probe_ids: [candidate],
        opencode_zen_dispatch_proof: make_ref(),
        base_url: url,
        receive_timeout: 1_000
      )

    assert result == {:error, {:opencode_zen_model_not_admitted, candidate}}
    assert %{received?: false} = Task.await(server, 2_000)
  end

  test "unreadable admission catalog fails closed with a named error", %{ack_path: ack_path} do
    :ok = OpenCodeZen.Disclosure.persist("2026-08-21T00:00:00Z")
    assert File.exists?(ack_path)

    Application.put_env(
      :arbor_llm,
      :opencode_zen_admission_path,
      "/no/such/opencode-zen-admission-#{System.unique_integer([:positive])}.json"
    )

    {url, server} = start_capture_server()

    result =
      Adapter.complete(opencode_request(),
        base_url: url,
        receive_timeout: 1_000
      )

    assert result == {:error, :opencode_zen_admission_unreadable}
    assert %{received?: false} = Task.await(server, 2_000)
  end

  test "security regression: the keyless anonymous-auth path never reaches a credentialed provider" do
    # The widening this forbids: `Transport.apply_anonymous_auth/1` deletes the
    # Authorization header and writes an empty one. That is correct for
    # opencode_zen (the relay 401s any bearer) and WRONG for every credentialed
    # provider. If it ever applied to one, that provider's requests would go out
    # stripped of their credential.
    #
    # Asserted directly on the wire rather than by removing the key and hoping
    # for an error: Arbor does not refuse a keyless dispatch for a credentialed
    # provider, and a request without a key is not itself a security problem —
    # the provider simply rejects it. What matters is that a credential the
    # caller DID supply arrives intact, and that the keyless sentinel never
    # appears on a credentialed request.
    {url, server} = start_capture_server("openai")

    TransportContract.setup([
      TransportContract.route("openai", "gpt-4o-mini", :public, url)
    ])

    _ =
      Adapter.complete(openai_request(),
        base_url: url,
        api_key: "sk-credentialed-must-survive",
        receive_timeout: 2_000
      )

    %{received?: true, request: request} = Task.await(server, 2_000)

    auth = authorization_header(request)

    refute auth == "", "credentialed provider must not be sent with an empty Authorization"
    assert auth =~ "sk-credentialed-must-survive"

    refute request =~ OpenCodeZen.Transport.req_llm_placeholder(),
           "the keyless placeholder must never appear on a credentialed request"
  end

  defp opencode_request do
    %Request{
      provider: "opencode_zen",
      model: @fixture_model,
      messages: [%Message{role: :user, content: "hello"}]
    }
  end

  defp open_test_probe_session(candidate, evidence \\ []) do
    previous = Application.fetch_env(:arbor_llm, :opencode_zen_probe_authorizer)
    Application.put_env(:arbor_llm, :opencode_zen_probe_authorizer, ProbeHost)

    on_exit(fn ->
      case previous do
        {:ok, module} -> Application.put_env(:arbor_llm, :opencode_zen_probe_authorizer, module)
        :error -> Application.delete_env(:arbor_llm, :opencode_zen_probe_authorizer)
      end
    end)

    assert {:ok, handle} =
             ProbeAuthorization.open([candidate], Map.new(evidence) |> Map.put(:owner, self()))

    handle
  end

  defp start_delegated_client_worker(handle, candidate, url) do
    parent = self()
    agent_id = "agent_probe_sticky_#{System.unique_integer([:positive])}"

    service =
      spawn(fn ->
        receive do
          {:delegate, worker} ->
            send(parent, {:delegated, ProbeAuthorization.delegate_worker(agent_id, worker)})

            receive do
              :done -> :ok
            end
        end
      end)

    on_exit(fn -> send(service, :done) end)
    assert :ok = ProbeAuthorization.bind_heartbeat(handle, agent_id, service)
    assert :ok = ProbeAuthorization.activate_heartbeat(handle, agent_id)

    client = Client.new(adapters: %{"opencode_zen" => Adapter})
    request = %{opencode_request() | model: candidate}

    worker =
      spawn(fn ->
        ProbeAuthorization.with_required_scope(fn ->
          delegated_client_loop(parent, client, request, url)
        end)
      end)

    on_exit(fn -> Process.exit(worker, :kill) end)
    send(service, {:delegate, worker})
    assert_receive {:delegated, :ok}, 1_000
    worker
  end

  defp delegated_client_loop(parent, client, request, url) do
    receive do
      {:complete, label} ->
        result =
          Client.complete(client, request,
            opencode_zen_probe_required: false,
            base_url: url,
            receive_timeout: 2_000
          )

        send(parent, {:probe_client_result, label, result})
        delegated_client_loop(parent, client, request, url)
    end
  end

  defp openai_request do
    %Request{
      provider: "openai",
      model: "gpt-4o-mini",
      messages: [%Message{role: :user, content: "hello"}]
    }
  end

  defp start_capture_server(provider \\ "opencode_zen") do
    {:ok, listener} =
      :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])

    {:ok, {{127, 0, 0, 1}, port}} = :inet.sockname(listener)

    task =
      Task.async(fn ->
        case :gen_tcp.accept(listener, 1_000) do
          {:ok, socket} ->
            :ok = :gen_tcp.close(listener)
            {:ok, request} = receive_request_headers(socket, "")

            body =
              JSON.encode!(%{
                "id" => "chatcmpl-test",
                "object" => "chat.completion",
                "choices" => [
                  %{
                    "index" => 0,
                    "message" => %{"role" => "assistant", "content" => "ok"},
                    "finish_reason" => "stop"
                  }
                ],
                "usage" => %{"prompt_tokens" => 1, "completion_tokens" => 1, "total_tokens" => 2}
              })

            _ =
              :gen_tcp.send(
                socket,
                "HTTP/1.1 200 OK\r\ncontent-type: application/json\r\ncontent-length: #{byte_size(body)}\r\nconnection: close\r\n\r\n" <>
                  body
              )

            :gen_tcp.close(socket)
            %{received?: true, request: request}

          {:error, :timeout} ->
            :gen_tcp.close(listener)
            %{received?: false, request: nil}
        end
      end)

    url = "http://127.0.0.1:#{port}/v1"

    Application.put_env(:arbor_llm, :trusted_proxy_endpoints, %{
      provider => [url],
      "opencode_zen" => [url],
      "openai" => [url]
    })

    {url, task}
  end

  defp receive_request_headers(socket, acc) when byte_size(acc) <= 65_536 do
    if String.contains?(acc, "\r\n\r\n") do
      {:ok, acc}
    else
      case :gen_tcp.recv(socket, 0, 2_000) do
        {:ok, data} -> receive_request_headers(socket, acc <> data)
        {:error, reason} -> {:error, reason}
      end
    end
  end

  defp authorization_header(request) when is_binary(request) do
    header_value(request, "authorization")
  end

  defp header_value(request, name) when is_binary(request) do
    request
    |> String.split(["\r\n", "\n"])
    |> Enum.find_value("", fn line ->
      case String.split(line, ":", parts: 2) do
        [header, value] ->
          if String.downcase(String.trim(header)) == name, do: String.trim(value)

        _ ->
          nil
      end
    end)
  end

  defp restore_env(_key, nil), do: Application.delete_env(:arbor_llm, :trusted_proxy_endpoints)
  defp restore_env(key, val), do: Application.put_env(:arbor_llm, key, val)

  test "security regression: the placeholder never survives on the STREAMING shape" do
    # `provider.attach_stream/4` returns a %Finch.Request{}, not a
    # %Req.Request{}, carrying the sentinel as a real header. Before the Finch
    # clause existed it fell through `apply_anonymous_auth/1`'s catch-all and
    # shipped `Bearer arbor-keyless-not-a-credential` to the wire. The relay
    # 401s ANY bearer, so streaming turns failed with {:stream_http_error, 401}
    # while the identical non-streaming call succeeded.
    placeholder = Arbor.LLM.OpenCodeZen.Transport.req_llm_placeholder()

    request = %Finch.Request{
      scheme: :https,
      host: "opencode.ai",
      port: 443,
      method: "POST",
      path: "/zen/v1/chat/completions",
      headers: [
        {"Authorization", "Bearer " <> placeholder},
        {"Content-Type", "application/json"}
      ],
      body: "{}",
      query: nil,
      unix_socket: nil,
      private: %{}
    }

    out = Arbor.LLM.OpenCodeZen.apply_anonymous_auth(request)
    joined = Enum.map_join(out.headers, ";", fn {n, v} -> "#{n}=#{v}" end)

    refute joined =~ placeholder, "the keyless placeholder reached the wire: #{joined}"

    assert Enum.any?(out.headers, fn {n, v} ->
             String.downcase(to_string(n)) == "authorization" and v == ""
           end)

    # Honest attribution, never a spoofed opencode/latest.
    assert Enum.any?(out.headers, fn {n, v} ->
             String.downcase(to_string(n)) == "user-agent" and v =~ "Arbor/"
           end)

    refute joined =~ "opencode/latest"

    # Content headers survive.
    assert Enum.any?(out.headers, fn {n, _} ->
             String.downcase(to_string(n)) == "content-type"
           end)
  end
end
