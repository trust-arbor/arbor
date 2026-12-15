defmodule Arbor.LLM.OpenCodeZen.ProbeSessionsTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  @moduletag :security_regression

  alias Arbor.LLM.OpenCodeZen.ProbeAuthorization
  alias Arbor.LLM.OpenCodeZen.ProbeSessions
  alias Arbor.LLM.Deadline

  defmodule HostAuthorizer do
    def authorize_probe_session(owner_pid, ids, evidence) do
      send(evidence.test_pid, {:host_authorized, owner_pid, ids})
      Process.sleep(Map.get(evidence, :delay_ms, 0))

      result =
        case evidence do
          %{result: result} -> result
          %{ttl_ms: ttl_ms} -> {:ok, %{ttl_ms: ttl_ms}}
          _ -> {:ok, %{ttl_ms: 60_000}}
        end

      case result do
        {:ok, %{ttl_ms: _} = admission} ->
          {:ok,
           Map.put_new(
             admission,
             :liveness_pin,
             Map.get(evidence, :liveness_pin, %{control: :always_live})
           )}

        other ->
          other
      end
    end

    def probe_session_live?(%{control: :always_live}), do: :ok

    def probe_session_live?(%{control: control}) do
      if :atomics.get(control, 1) == 1,
        do: :ok,
        else: {:error, :probe_session_revoked}
    end
  end

  setup do
    previous = Application.get_env(:arbor_llm, :opencode_zen_probe_authorizer)

    on_exit(fn ->
      if is_nil(previous),
        do: Application.delete_env(:arbor_llm, :opencode_zen_probe_authorizer),
        else: Application.put_env(:arbor_llm, :opencode_zen_probe_authorizer, previous)
    end)

    :ok
  end

  test "probe control refusal classification excludes provider and network responses" do
    assert ProbeAuthorization.control_refusal?(:probe_session_revoked)
    assert ProbeAuthorization.control_refusal?(:invalid_probe_dispatch)
    assert ProbeAuthorization.control_refusal?(:probe_heartbeat_service_unavailable)

    refute ProbeAuthorization.control_refusal?({:http_status, 429})
    refute ProbeAuthorization.control_refusal?(%{status: 503})
    refute ProbeAuthorization.control_refusal?(:network_error)
    refute ProbeAuthorization.control_refusal?(":probe_session_unavailable")
  end

  test "required probe scope is nested and restored after failure" do
    refute ProbeSessions.required_scope?()

    assert :outer =
             ProbeAuthorization.with_required_scope(fn ->
               assert ProbeSessions.required_scope?()

               assert :inner =
                        ProbeAuthorization.with_required_scope(fn ->
                          assert ProbeSessions.required_scope?()
                          :inner
                        end)

               assert ProbeSessions.required_scope?()
               :outer
             end)

    refute ProbeSessions.required_scope?()

    assert_raise RuntimeError, fn ->
      ProbeAuthorization.with_required_scope(fn -> raise "scope failure" end)
    end

    refute ProbeSessions.required_scope?()
  end

  test "standalone LLM cannot open a probe session without a host authorizer" do
    Application.delete_env(:arbor_llm, :opencode_zen_probe_authorizer)

    assert ProbeAuthorization.open(["zen/candidate"], %{}) ==
             {:error, :probe_authorizer_unavailable}
  end

  test "host receives actual owner PID and sorted bounded candidate IDs; evidence is not retained" do
    install_authorizer()
    evidence = %{test_pid: self(), signed_request: "sensitive_signature"}
    assert {:ok, handle} = ProbeAuthorization.open(["zen/b", "zen/a", "zen/a"], evidence)
    assert_receive {:host_authorized, owner_pid, ["zen/a", "zen/b"]}
    assert owner_pid == self()
    state = :sys.get_state(ProbeSessions)
    refute inspect(state) =~ "sensitive_signature"
    refute inspect(state) =~ "zen/a"
    refute inspect(state) =~ handle
    assert_raise ArgumentError, fn -> :ets.lookup(state.table, :records) end
    refute inspect(:sys.get_status(ProbeSessions)) =~ "zen/a"
    refute inspect(:sys.get_status(ProbeSessions)) =~ handle
    assert :ok = ProbeAuthorization.validate(handle)
    assert :ok = ProbeAuthorization.close(handle)
    assert {:error, :probe_session_expired} = ProbeAuthorization.validate(handle)
  end

  @tag timeout: 12_000
  test "session opening waits for a bounded host security lookup before storing its handle" do
    install_authorizer()

    assert {:ok, handle} =
             ProbeAuthorization.open(["zen/a"], %{test_pid: self(), delay_ms: 5_100})

    assert_receive {:host_authorized, owner_pid, ["zen/a"]}
    assert owner_pid == self()
    assert :ok = ProbeAuthorization.close(handle)
  end

  test "invalid candidates and host TTL fail closed before a session exists" do
    install_authorizer()

    for ids <- [
          [],
          [""],
          [" bad"],
          ["bad\n"],
          ["bad\u0085id"],
          ["bad\u2028id"],
          ["bad\u2029id"],
          [<<255>>],
          Enum.map(1..33, &"id/#{&1}")
        ] do
      assert {:error, :invalid_probe_candidate_ids} =
               ProbeAuthorization.open(ids, %{test_pid: self()})
    end

    refute_receive {:host_authorized, _, _}

    for ttl <- [0, -1, 2_147_483_648, "60000"] do
      assert {:error, :invalid_probe_authorization} =
               ProbeAuthorization.open(["zen/a"], %{test_pid: self(), ttl_ms: ttl})

      assert_receive {:host_authorized, _, ["zen/a"]}
    end
  end

  test "a host without a usable liveness pin cannot open a session" do
    install_authorizer()

    assert {:error, :invalid_probe_authorization} =
             ProbeAuthorization.open(["zen/a"], %{
               test_pid: self(),
               result: {:ok, %{ttl_ms: 60_000, liveness_pin: nil}}
             })

    assert_receive {:host_authorized, _, _}
  end

  test "a stolen handle cannot bind, validate, mint, or close a session" do
    install_authorizer()
    assert {:ok, handle} = ProbeAuthorization.open(["zen/a"], %{test_pid: self()})
    assert_receive {:host_authorized, _, _}

    other =
      Task.async(fn ->
        {
          ProbeAuthorization.validate(handle),
          ProbeAuthorization.bind_heartbeat(handle, "agent_one", self()),
          ProbeSessions.mint_dispatch("zen/a", handle),
          ProbeAuthorization.close(handle)
        }
      end)

    assert {
             {:error, :probe_owner_not_authorized},
             {:error, :probe_owner_not_authorized},
             {:error, :probe_owner_not_authorized},
             {:error, :probe_owner_not_authorized}
           } = Task.await(other)

    assert :ok = ProbeAuthorization.validate(handle)
    assert :ok = ProbeAuthorization.close(handle)
  end

  test "handoff and dispatch proofs are model-bound and only Deadline descendants can claim" do
    install_authorizer()
    assert {:ok, handle} = ProbeAuthorization.open(["zen/a", "zen/b"], %{test_pid: self()})
    assert_receive {:host_authorized, _, _}
    assert {:ok, ticket} = ProbeSessions.mint_handoff("zen/a", handle)

    assert {:error, :probe_handoff_wrong_worker} =
             Task.async(fn -> ProbeSessions.claim_handoff(ticket, "zen/a") end) |> Task.await()

    assert {:error, :invalid_probe_handoff} = ProbeSessions.claim_handoff(ticket, "zen/b")

    assert {:ok, outer_receipt} = Deadline.receipt(timeout_ms: 2_000)

    assert :ok =
             Deadline.run(
               fn ->
                 with :ok <- ProbeSessions.claim_handoff(ticket, "zen/a"),
                      {:error, :probe_model_not_authorized} <-
                        ProbeSessions.mint_dispatch("zen/b"),
                      {:ok, proof} <- ProbeSessions.mint_dispatch("zen/a"),
                      {:error, :probe_dispatch_wrong_worker} <-
                        Task.async(fn -> ProbeSessions.claim_dispatch(proof, "zen/a") end)
                        |> Task.await(),
                      {:ok, inner_receipt} <- Deadline.receipt(timeout_ms: 500) do
                   Deadline.run(
                     fn ->
                       with :ok <- ProbeSessions.claim_dispatch(proof, "zen/a"),
                            :ok <- ProbeSessions.claim_dispatch(proof, "zen/a"),
                            {:error, :invalid_probe_dispatch} <-
                              ProbeSessions.claim_dispatch(proof, "zen/b") do
                         :ok
                       end
                     end,
                     inner_receipt,
                     :timeout,
                     :enforce_shorter
                   )
                 end
               end,
               outer_receipt,
               :timeout
             )

    assert {:error, :invalid_probe_handoff} = ProbeSessions.claim_handoff(ticket, "zen/a")
    assert :ok = ProbeAuthorization.close(handle)
  end

  test "a revoked session denies a proof minted before revocation and drops every artifact" do
    install_authorizer()
    control = :atomics.new(1, [])
    :ok = :atomics.put(control, 1, 1)

    assert {:ok, handle} =
             ProbeAuthorization.open(["zen/a"], %{
               test_pid: self(),
               liveness_pin: %{control: control}
             })

    assert_receive {:host_authorized, _, _}
    assert {:ok, proof} = ProbeSessions.mint_dispatch("zen/a", handle)
    :ok = :atomics.put(control, 1, 0)
    assert {:ok, receipt} = Deadline.receipt(timeout_ms: 1_000)

    assert {:error, :probe_session_revoked} =
             Deadline.run(
               fn -> ProbeSessions.claim_dispatch(proof, "zen/a") end,
               receipt,
               :timeout
             )

    assert {:error, :probe_session_expired} = ProbeAuthorization.validate(handle)
    assert {:error, :invalid_probe_dispatch} = ProbeSessions.claim_dispatch(proof, "zen/a")
    :ok = :atomics.put(control, 1, 1)
    assert {:error, :probe_session_expired} = ProbeAuthorization.validate(handle)
  end

  test "the first claiming worker cannot reuse a dispatch proof after revocation" do
    install_authorizer()
    control = :atomics.new(1, [])
    :ok = :atomics.put(control, 1, 1)

    assert {:ok, handle} =
             ProbeAuthorization.open(["zen/a"], %{
               test_pid: self(),
               liveness_pin: %{control: control}
             })

    assert_receive {:host_authorized, _, _}
    assert {:ok, proof} = ProbeSessions.mint_dispatch("zen/a", handle)
    assert {:ok, receipt} = Deadline.receipt(timeout_ms: 1_000)

    assert {:error, :probe_session_revoked} =
             Deadline.run(
               fn ->
                 :ok = ProbeSessions.claim_dispatch(proof, "zen/a")
                 :ok = :atomics.put(control, 1, 0)
                 ProbeSessions.claim_dispatch(proof, "zen/a")
               end,
               receipt,
               :timeout
             )

    assert {:error, :probe_session_expired} = ProbeAuthorization.validate(handle)
    :ok = :atomics.put(control, 1, 1)
    assert {:error, :probe_session_expired} = ProbeAuthorization.validate(handle)
  end

  test "only the bound live service delegates a worker and unbind revokes it" do
    install_authorizer()
    assert {:ok, handle} = ProbeAuthorization.open(["zen/a"], %{test_pid: self()})
    assert_receive {:host_authorized, _, _}
    parent = self()

    service =
      spawn(fn ->
        receive do
          {:delegate, worker} ->
            send(parent, {:delegated, ProbeAuthorization.delegate_worker("agent_one", worker)})

            receive do
              :stop -> :ok
            end
        end
      end)

    worker = spawn(fn -> worker_loop(parent) end)

    assert {:error, :probe_service_not_authorized} =
             ProbeAuthorization.delegate_worker("agent_one", worker)

    assert :ok = ProbeAuthorization.bind_heartbeat(handle, "agent_one", service)
    assert :ok = ProbeAuthorization.activate_heartbeat(handle, "agent_one")
    send(service, {:delegate, worker})
    assert_receive {:delegated, :ok}

    # A delegated worker can mint without possessing the owner handle.
    send(worker, :mint)
    assert_receive {:worker_mint, {:ok, _ticket}}

    assert :ok = ProbeAuthorization.unbind_heartbeat(handle, "agent_one")
    send(worker, :mint)
    assert_receive {:worker_mint, {:error, :not_a_probe}}

    assert {:error, :probe_service_not_authorized} =
             ProbeAuthorization.delegate_worker("agent_one", worker)

    send(service, :stop)
    send(worker, :stop)
    assert :ok = ProbeAuthorization.close(handle)
  end

  test "only the owner can activate a bound service; a forged ready message does not" do
    install_authorizer()
    assert {:ok, handle} = ProbeAuthorization.open(["zen/a"], %{test_pid: self()})
    assert_receive {:host_authorized, _, _}
    parent = self()
    service = spawn(fn -> service_ready_loop(parent) end)

    assert :ok = ProbeAuthorization.bind_heartbeat(handle, "agent_one", service)

    assert {:error, :probe_service_not_authorized} =
             ProbeAuthorization.heartbeat_ready?("agent_one")

    send(service, :probe_session_ready)
    assert_receive {:service_ready, :pending}

    assert {:error, :probe_owner_not_authorized} =
             Task.async(fn -> ProbeAuthorization.activate_heartbeat(handle, "agent_one") end)
             |> Task.await()

    assert :ok = ProbeAuthorization.activate_heartbeat(handle, "agent_one")
    assert_receive {:service_ready, :ready}
    assert :ok = ProbeAuthorization.activate_heartbeat(handle, "agent_one")
    refute_receive {:service_ready, _}, 20
    send(service, :stop)
    assert :ok = ProbeAuthorization.close(handle)
  end

  test "owner death revokes the session and outstanding dispatch proof" do
    install_authorizer()
    parent = self()

    owner =
      spawn(fn ->
        {:ok, handle} = ProbeAuthorization.open(["zen/a"], %{test_pid: parent})
        {:ok, proof} = ProbeSessions.mint_dispatch("zen/a", handle)
        send(parent, {:owner_session, handle, proof})

        receive do
          :stop -> :ok
        end
      end)

    assert_receive {:host_authorized, ^owner, ["zen/a"]}
    assert_receive {:owner_session, handle, proof}
    Process.exit(owner, :kill)

    assert_eventually(fn ->
      ProbeAuthorization.validate(handle) == {:error, :probe_session_expired}
    end)

    assert {:error, :probe_session_expired} = ProbeAuthorization.validate(handle)
    assert {:error, :invalid_probe_dispatch} = ProbeSessions.claim_dispatch(proof, "zen/a")
  end

  test "service death revokes delegated workers and their handoffs" do
    install_authorizer()
    assert {:ok, handle} = ProbeAuthorization.open(["zen/a"], %{test_pid: self()})
    assert_receive {:host_authorized, _, _}
    parent = self()

    service =
      spawn(fn ->
        receive do
          {:delegate, worker} ->
            send(parent, {:delegated, ProbeAuthorization.delegate_worker("agent_one", worker)})

            receive do
              :stop -> :ok
            end
        end
      end)

    worker = spawn(fn -> worker_loop(parent) end)
    assert :ok = ProbeAuthorization.bind_heartbeat(handle, "agent_one", service)
    assert :ok = ProbeAuthorization.activate_heartbeat(handle, "agent_one")
    send(service, {:delegate, worker})
    assert_receive {:delegated, :ok}
    send(worker, :mint)
    assert_receive {:worker_mint, {:ok, ticket}}

    Process.exit(service, :kill)

    assert_eventually(fn ->
      send(worker, :mint)

      receive do
        {:worker_mint, {:error, :not_a_probe}} -> true
        {:worker_mint, _} -> false
      after
        100 -> false
      end
    end)

    assert {:error, :invalid_probe_handoff} = ProbeSessions.claim_handoff(ticket, "zen/a")
    send(worker, :stop)
    assert :ok = ProbeAuthorization.close(handle)
  end

  test "delegated worker death revokes its unclaimed handoff" do
    install_authorizer()
    assert {:ok, handle} = ProbeAuthorization.open(["zen/a"], %{test_pid: self()})
    assert_receive {:host_authorized, _, _}
    parent = self()

    service =
      spawn(fn ->
        receive do
          {:delegate, worker} ->
            send(parent, {:delegated, ProbeAuthorization.delegate_worker("agent_one", worker)})

            receive do
              :stop -> :ok
            end
        end
      end)

    worker = spawn(fn -> worker_loop(parent) end)
    assert :ok = ProbeAuthorization.bind_heartbeat(handle, "agent_one", service)
    assert :ok = ProbeAuthorization.activate_heartbeat(handle, "agent_one")
    send(service, {:delegate, worker})
    assert_receive {:delegated, :ok}
    send(worker, :mint)
    assert_receive {:worker_mint, {:ok, ticket}}

    Process.exit(worker, :kill)

    assert_eventually(fn ->
      ProbeSessions.claim_handoff(ticket, "zen/a") == {:error, :invalid_probe_handoff}
    end)

    send(service, :stop)
    assert :ok = ProbeAuthorization.close(handle)
  end

  test "host-supplied monotonic lifetime is enforced without a library default" do
    install_authorizer()

    assert {:ok, handle} =
             ProbeAuthorization.open(["zen/a"], %{test_pid: self(), ttl_ms: 1})

    assert_receive {:host_authorized, _, _}

    assert_eventually(fn ->
      ProbeAuthorization.validate(handle) == {:error, :probe_session_expired}
    end)

    assert {:error, :probe_session_expired} = ProbeSessions.mint_dispatch("zen/a", handle)
  end

  test "lazy stream admission checks the owner and model without minting a proof" do
    install_authorizer()
    assert {:ok, handle} = ProbeAuthorization.open(["zen/a"], %{test_pid: self()})
    assert_receive {:host_authorized, _, _}
    assert :ordinary = ProbeSessions.stream_admission("zen/a")
    assert :probe = ProbeSessions.stream_admission("zen/a", handle)

    assert {:error, :probe_model_not_authorized} =
             ProbeSessions.stream_admission("zen/b", handle)

    assert {:error, :probe_owner_not_authorized} =
             Task.async(fn -> ProbeSessions.stream_admission("zen/a", handle) end)
             |> Task.await()

    assert :ok = ProbeAuthorization.close(handle)
  end

  test "a substituted public ETS table cannot supply authorization records" do
    {:ok, store} = ProbeSessions.start_link(name: nil)
    Process.unlink(store)
    hostile = :ets.new(:hostile_probe_records, [:public, :set])
    true = :ets.insert(hostile, {:records, %{sessions: %{}}})
    :sys.replace_state(store, fn _ -> %{table: hostile} end)

    capture_log(fn ->
      assert {:error, :probe_sessions_unavailable} = ProbeSessions.validate("stolen", store)
    end)

    assert [{:records, %{sessions: %{}}}] = :ets.lookup(hostile, :records)
    assert_eventually(fn -> not Process.alive?(store) end)
  end

  test "sensitive store process hides queued evidence from process_info" do
    {:ok, store} = ProbeSessions.start_link(name: nil)
    Process.unlink(store)
    marker = "queued_probe_authority_secret"
    :ok = :sys.suspend(store)

    try do
      send(store, {:test_probe_evidence, marker})
      assert Process.info(store, :messages) == {:messages, []}
    after
      :ok = :sys.resume(store)
      GenServer.stop(store)
    end
  end

  defp install_authorizer do
    Application.put_env(:arbor_llm, :opencode_zen_probe_authorizer, HostAuthorizer)
  end

  defp worker_loop(parent) do
    receive do
      :mint ->
        send(parent, {:worker_mint, ProbeSessions.mint_handoff("zen/a")})
        worker_loop(parent)

      :stop ->
        :ok
    end
  end

  defp service_ready_loop(parent) do
    receive do
      :probe_session_ready ->
        send(parent, {:service_ready, ProbeAuthorization.heartbeat_ready?("agent_one")})
        service_ready_loop(parent)

      :stop ->
        :ok
    end
  end

  defp assert_eventually(predicate, attempts \\ 100)

  defp assert_eventually(predicate, 0), do: assert(predicate.())

  defp assert_eventually(predicate, attempts) do
    if predicate.() do
      :ok
    else
      Process.sleep(10)
      assert_eventually(predicate, attempts - 1)
    end
  end
end
