defmodule Arbor.Agent.MessageFacadeSecurityRegressionTest do
  use ExUnit.Case, async: false

  @moduletag :fast

  alias Arbor.Agent.MessageFacade
  alias Arbor.Agent.Registry
  alias Arbor.Agent.SessionManager
  alias Arbor.Contracts.Pipeline.Response, as: PipelineResponse
  alias Arbor.Contracts.Security.DeliveryReceipt
  alias Arbor.Contracts.Session.UserMessage
  alias Arbor.Security
  alias Arbor.Security.MemoryAccess
  alias Arbor.Security.TestOIDC
  alias Arbor.Security.SessionToken

  defmodule UnlinkedIdentityResolver do
    def resolve(id) when is_binary(id), do: {:ok, id}
  end

  defmodule CaptureHost do
    @moduledoc false
    use GenServer

    def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

    @impl true
    def init(opts), do: {:ok, Map.new(opts)}

    @impl true
    def handle_call({:query, input, opts}, _from, state) do
      send(state.parent, {:query_seen, input, opts})
      reply = Map.get(state, :reply, "reply-fixed")
      {:reply, {:ok, %{text: reply}}, state}
    end
  end

  defmodule FakeAuthSession do
    @moduledoc false
    # Bare process speaking GenServer.call protocol for send_authenticated_message/4.
    def start_link(parent, reply_fun) do
      pid =
        spawn_link(fn ->
          receive do
            {:"$gen_call", {from_pid, _ref} = from, request} ->
              send(parent, {:auth_session_call, from_pid, request})
              reply = reply_fun.(from_pid, request)
              GenServer.reply(from, reply)
              # Stay alive briefly so lookup still sees us if needed.
              Process.sleep(50)
          end
        end)

      {:ok, pid}
    end
  end

  setup_all do
    {:ok, _} = Application.ensure_all_started(:arbor_capabilities)

    backend =
      Application.get_env(:arbor_capabilities, :storage_backend, Arbor.Security.Store.JSONFile)

    for {name, collection} <- [
          {:arbor_security_capabilities, "capabilities"},
          {:arbor_security_identities, "identities"},
          {:arbor_security_signing_keys, "signing_keys"}
        ] do
      child =
        Supervisor.child_spec(
          {Arbor.Persistence.BufferedStore,
           name: name, backend: backend, write_mode: :sync, collection: collection},
          id: name
        )

      case Supervisor.start_child(Arbor.Security.Supervisor, child) do
        {:ok, _pid} -> :ok
        {:error, {:already_started, _pid}} -> :ok
        {:error, :already_present} -> :ok
      end
    end

    for child <- [
          {Arbor.Security.Identity.Registry, []},
          {Arbor.Security.Identity.NonceCache, []},
          {Arbor.Security.SystemAuthority, []},
          {Arbor.Security.Constraint.RateLimiter, []},
          {Arbor.Security.CapabilityStore, []},
          {Arbor.Security.Reflex.Registry, []},
          {Arbor.Security.DeliveryReceiptBroker, []}
        ] do
      case Supervisor.start_child(Arbor.Security.Supervisor, child) do
        {:ok, _pid} -> :ok
        {:error, {:already_started, _pid}} -> :ok
        {:error, :already_present} -> :ok
      end
    end

    assert Process.whereis(Arbor.Security.CapabilityStore) != nil,
           "CapabilityStore must be running for real Security path tests"

    assert Process.whereis(Arbor.Security.DeliveryReceiptBroker) != nil,
           "DeliveryReceiptBroker must be running for authenticated receipt path tests"

    :ok
  end

  setup do
    original_resolver = Application.fetch_env(:arbor_capabilities, :identity_alias_resolver)
    Application.put_env(:arbor_capabilities, :identity_alias_resolver, UnlinkedIdentityResolver)

    on_exit(fn ->
      case original_resolver do
        {:ok, value} -> Application.put_env(:arbor_capabilities, :identity_alias_resolver, value)
        :error -> Application.delete_env(:arbor_capabilities, :identity_alias_resolver)
      end
    end)

    original_identity = Application.get_env(:arbor_capabilities, :identity_verification, true)
    original_reflex = Application.get_env(:arbor_capabilities, :reflex_checking_enabled, true)
    original_strict = Application.get_env(:arbor_capabilities, :strict_identity_mode, false)

    original_signing =
      Application.get_env(:arbor_capabilities, :capability_signing_required, true)

    original_session_mod = Application.get_env(:arbor_agent, :orchestrator_session_module)

    Application.put_env(:arbor_capabilities, :identity_verification, false)
    Application.put_env(:arbor_capabilities, :reflex_checking_enabled, false)
    Application.put_env(:arbor_capabilities, :strict_identity_mode, false)
    Application.put_env(:arbor_capabilities, :capability_signing_required, false)

    on_exit(fn ->
      Application.put_env(:arbor_capabilities, :identity_verification, original_identity)
      Application.put_env(:arbor_capabilities, :reflex_checking_enabled, original_reflex)
      Application.put_env(:arbor_capabilities, :strict_identity_mode, original_strict)
      Application.put_env(:arbor_capabilities, :capability_signing_required, original_signing)

      case original_session_mod do
        nil -> Application.delete_env(:arbor_agent, :orchestrator_session_module)
        mod -> Application.put_env(:arbor_agent, :orchestrator_session_module, mod)
      end
    end)

    uid = System.unique_integer([:positive])
    caller = "human_msgfacade_#{uid}"
    target = "agent_msgfacade_#{uid}"
    other = "agent_msgfacade_other_#{uid}"

    {:ok, caller: caller, target: target, other: other, uid: uid}
  end

  defp track_grant!(principal, resource) do
    assert {:ok, cap} = Security.grant_fixture(principal: principal, resource: resource)

    on_exit(fn ->
      # Revocation regressions may already have consumed this cleanup step.
      assert Security.revoke_fixture(cap.id) in [:ok, {:error, :not_found}]
      assert {:ok, capabilities} = Security.list_capabilities(principal)
      refute Enum.any?(capabilities, &(&1.id == cap.id))
    end)

    cap
  end

  defp build_message(caller, opts \\ []) do
    sent_at = Keyword.get(opts, :sent_at, ~U[2026-08-01 12:00:00.123456Z])

    engagement_id =
      Keyword.get(
        opts,
        :engagement_id,
        "engagement_voice_#{System.unique_integer([:positive])}"
      )

    content = Keyword.get(opts, :content, "hello from voice")
    metadata = Keyword.get(opts, :transport_metadata, %{backend: "xai_realtime", input: :speech})

    %UserMessage{
      content: content,
      sent_at: sent_at,
      sender_id: Keyword.get(opts, :sender_id, caller),
      transport: :voice,
      transport_metadata: metadata,
      engagement_id: engagement_id
    }
  end

  defp build_route_free_message(caller, opts \\ []) do
    build_message(caller, Keyword.put(opts, :engagement_id, nil))
  end

  defp register_capture_host(target, parent \\ self(), reply \\ "reply-fixed") do
    {:ok, pid} = CaptureHost.start_link(parent: parent, reply: reply)

    :ok =
      Registry.register(target, pid, %{
        runtime: :arbor,
        model_config: %{runtime: :arbor},
        host_pid: pid,
        module: CaptureHost,
        agent_id: target
      })

    on_exit(fn ->
      assert :ok = Registry.unregister(target)
      assert {:error, :not_found} = Registry.lookup(target)

      if Process.alive?(pid) do
        assert :ok = GenServer.stop(pid)
      end

      refute Process.alive?(pid)
    end)

    pid
  end

  defp register_agent_only(target) do
    # Registered agent without a usable host — enough for Manager.find_agent.
    pid = spawn(fn -> Process.sleep(:infinity) end)

    :ok =
      Registry.register(target, pid, %{
        runtime: :arbor,
        model_config: %{runtime: :arbor},
        host_pid: pid,
        module: :none,
        agent_id: target
      })

    on_exit(fn ->
      _ = Registry.unregister(target)
      if Process.alive?(pid), do: Process.exit(pid, :kill)
    end)

    pid
  end

  # Test config sets arbor_kernel_runtime start_children: false, so ensure_all_started
  # leaves Store/Bus absent. Start only missing children under the real
  # Arbor.Signals.Supervisor, track ownership, and remove exactly those on exit.
  defp ensure_signals_topology! do
    {:ok, _apps} = Application.ensure_all_started(:arbor_kernel_runtime)
    sup = Process.whereis(Arbor.Signals.Supervisor)

    assert is_pid(sup),
           "Arbor.Signals.Supervisor must be running after ensure_all_started(:arbor_kernel_runtime)"

    started =
      for {mod, child_spec} <- [
            {Arbor.Signals.Store, {Arbor.Signals.Store, []}},
            {Arbor.Signals.Bus, {Arbor.Signals.Bus, []}}
          ],
          Process.whereis(mod) == nil,
          reduce: [] do
        acc ->
          case Supervisor.start_child(sup, child_spec) do
            {:ok, _pid} ->
              [mod | acc]

            {:ok, _pid, _info} ->
              [mod | acc]

            {:error, {:already_started, _pid}} ->
              # Pre-existing live child — not owned by this helper.
              acc

            {:error, :already_present} ->
              # Pre-existing child_spec (possibly dead). Restart but do not claim
              # ownership for delete — preserve the supervisor's topology.
              case Supervisor.restart_child(sup, mod) do
                {:ok, _pid} -> acc
                {:ok, _pid, _info} -> acc
                {:error, {:already_started, _pid}} -> acc
                other -> flunk("failed to restart #{inspect(mod)}: #{inspect(other)}")
              end

            other ->
              flunk("failed to start #{inspect(mod)}: #{inspect(other)}")
          end
      end

    # Start order was Store then Bus; reverse list is start-order for clarity.
    started = Enum.reverse(started)

    on_exit(fn ->
      case Process.whereis(Arbor.Signals.Supervisor) do
        sup when is_pid(sup) ->
          # Tear down only children this helper started (Bus before Store).
          for mod <- Enum.reverse(started) do
            if Process.whereis(mod) do
              _ = Supervisor.terminate_child(sup, mod)
            end

            _ = Supervisor.delete_child(sup, mod)
          end

        _ ->
          :ok
      end
    end)

    assert Process.whereis(Arbor.Signals.Store) != nil
    assert Process.whereis(Arbor.Signals.Bus) != nil
    :ok
  end

  # Test-only: run ETS mutations inside the SessionManager owner process so
  # :protected table writes succeed without a production mutation seam.
  defp owner_ets(fun) when is_function(fun, 0) do
    owner = Process.whereis(SessionManager)
    assert is_pid(owner)
    parent = self()
    ref = make_ref()

    :sys.replace_state(owner, fn state ->
      send(parent, {ref, fun.()})
      state
    end)

    receive do
      {^ref, result} -> result
    after
      1_000 -> flunk("owner ETS op timed out")
    end
  end

  defp insert_fake_session!(agent_id, session_pid) do
    true = owner_ets(fn -> :ets.insert(SessionManager, {agent_id, session_pid}) end)

    on_exit(fn ->
      if Process.whereis(SessionManager) && :ets.whereis(SessionManager) != :undefined do
        _ = owner_ets(fn -> :ets.delete(SessionManager, agent_id) end)
      end
    end)

    :ok
  end

  defp flunk_chat_fun do
    fn _msg, _sender, _opts ->
      flunk("message effect must not be called")
    end
  end

  defp counting_funs do
    auth_counter = :counters.new(1, [])
    chat_counter = :counters.new(1, [])

    authorize = fn _caller, _resource, _action, _auth_opts ->
      :counters.add(auth_counter, 1, 1)
      {:ok, :authorized}
    end

    chat = fn msg, sender, opts ->
      :counters.add(chat_counter, 1, 1)
      {:ok, {"counted", msg, sender, opts}}
    end

    {auth_counter, chat_counter, authorize, chat}
  end

  describe "proof kinds reaching the authenticated path" do
    test "a SIGNED REQUEST reaches the authenticated path, forwarded under its own key" do
      # `Arbor.Security.authorize/4` treats :signed_request and :session_token as
      # ALTERNATIVE proofs of a human principal. The facade branched on
      # session-token presence alone, so a caller holding a signed request —
      # what the CLI has, via ~/.arbor/operator.key — fell into the ORDINARY
      # branch and was told it needed an engagement_id that the authenticated
      # path then rejects. It could not reach authentication at all.
      caller = proof_caller()
      target = proof_target()
      collab = auth_collaborators(parent: self())
      message = proof_message(caller)
      assert {:ok, payload} = Arbor.Agent.message_request_payload(caller, target, message)

      assert {:ok, proof} =
               Arbor.Contracts.Security.SignedRequest.sign(
                 payload,
                 caller,
                 :crypto.strong_rand_bytes(32)
               )

      assert {:ok, _} =
               MessageFacade.deliver_text(
                 caller,
                 target,
                 message,
                 [signed_request: proof],
                 collab
               )

      # Forwarded under :signed_request so Security applies Ed25519 verification
      # rather than the HMAC session path.
      assert_received {:issue_seen, auth_opts}
      assert Keyword.get(auth_opts, :signed_request) == proof
      refute Keyword.has_key?(auth_opts, :session_token)
    end

    test "a SESSION TOKEN still reaches the authenticated path unchanged" do
      caller = proof_caller()
      collab = auth_collaborators(parent: self())

      assert {:ok, _} =
               MessageFacade.deliver_text(
                 caller,
                 proof_target(),
                 proof_message(caller),
                 [session_token: "tok-abc"],
                 collab
               )

      assert_received {:issue_seen, auth_opts}
      assert Keyword.get(auth_opts, :session_token) == "tok-abc"
      refute Keyword.has_key?(auth_opts, :signed_request)
    end

    test "security regression: NO proof does not reach the authenticated path" do
      # Without a proof the ordinary branch applies, which REQUIRES an
      # engagement_id. A nil-engagement message must not slip through as though
      # it had been authenticated.
      caller = proof_caller()
      collab = auth_collaborators(parent: self())

      assert {:error, :invalid_engagement_id} =
               MessageFacade.deliver_text(
                 caller,
                 proof_target(),
                 proof_message(caller),
                 [],
                 collab
               )

      refute_received {:issue_seen, _}
    end

    test "security regression: two proofs at once are rejected" do
      # Which proof authorized the turn must never be ambiguous.
      caller = proof_caller()
      collab = auth_collaborators(parent: self())

      assert {:error, :invalid_opts} =
               MessageFacade.deliver_text(
                 caller,
                 proof_target(),
                 proof_message(caller),
                 [session_token: "tok", signed_request: "sig"],
                 collab
               )

      refute_received {:issue_seen, _}
    end
  end

  defp proof_caller,
    do: "human_" <> Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)

  defp proof_target,
    do: "agent_" <> Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)

  defp proof_message(caller) do
    %UserMessage{
      content: "hello",
      sender_id: caller,
      engagement_id: nil,
      sent_at: DateTime.utc_now()
    }
  end

  defp auth_collaborators(opts) do
    parent = Keyword.get(opts, :parent, self())
    issue_counter = Keyword.get(opts, :issue_counter, :counters.new(1, []))
    discard_counter = Keyword.get(opts, :discard_counter, :counters.new(1, []))
    chat_auth_counter = Keyword.get(opts, :chat_auth_counter, :counters.new(1, []))

    reply = Keyword.get(opts, :reply, {:ok, %PipelineResponse{content: "auth-ok"}})
    on_chat = Keyword.get(opts, :on_chat)

    issue_receipt =
      Keyword.get(opts, :issue_receipt, fn _c, _r, _a, auth_opts ->
        :counters.add(issue_counter, 1, 1)
        send(parent, {:issue_seen, auth_opts})

        token = :crypto.strong_rand_bytes(32)
        assert {:ok, receipt} = DeliveryReceipt.new(token: token)
        {:ok, receipt}
      end)

    discard_receipt =
      Keyword.get(opts, :discard_receipt, fn receipt ->
        :counters.add(discard_counter, 1, 1)
        send(parent, {:discard_seen, receipt})
        :ok
      end)

    chat_authenticated =
      Keyword.get(opts, :chat_authenticated, fn msg, sender, receipt, chat_opts ->
        :counters.add(chat_auth_counter, 1, 1)
        send(parent, {:chat_auth_seen, msg, sender, receipt, chat_opts})

        if is_function(on_chat, 4) do
          on_chat.(msg, sender, receipt, chat_opts)
        else
          case reply do
            {:ok, %PipelineResponse{} = r} -> {:ok, PipelineResponse.content(r)}
            other -> other
          end
        end
      end)

    chat_response_authenticated =
      Keyword.get(opts, :chat_response_authenticated, fn msg, sender, receipt, chat_opts ->
        :counters.add(chat_auth_counter, 1, 1)
        send(parent, {:chat_auth_seen, msg, sender, receipt, chat_opts})

        if is_function(on_chat, 4) do
          on_chat.(msg, sender, receipt, chat_opts)
        else
          reply
        end
      end)

    %{
      authorize: fn _c, _r, _a, _o ->
        flunk("ordinary authorize must not be called on auth path")
      end,
      issue_receipt: issue_receipt,
      receipt_owner:
        Keyword.get(opts, :receipt_owner, fn _receipt, caller, _target -> {:ok, caller} end),
      recheck: Keyword.get(opts, :recheck, fn _caller, _target, _owner -> {:ok, :authorized} end),
      discard_receipt: discard_receipt,
      chat: fn _m, _s, _o -> flunk("ordinary chat must not be called on auth path") end,
      chat_response: fn _m, _s, _o ->
        flunk("ordinary chat_response must not be called on auth path")
      end,
      chat_authenticated: chat_authenticated,
      chat_response_authenticated: chat_response_authenticated
    }
  end

  # Humans require OIDC registration (Registry rejects bare human_ register).
  # Inline the minimal issuer path so arbor_agent tests do not depend on
  # arbor_security/test/support (not on the agent test load path).
  defp register_active_human!, do: register_active_human_identity!().agent_id

  defp register_active_human_identity! do
    unique = System.unique_integer([:positive, :monotonic])
    issuer = "https://oidc-test.arbor.local/msgfacade/#{unique}"
    subject = "subject-#{unique}"
    client_id = "arbor-test-client"
    kid = "test-key-#{unique}"

    private_jwk = JOSE.JWK.generate_key({:ec, :secp256r1})
    {_, private_map} = JOSE.JWK.to_map(private_jwk)
    {_, public_map} = JOSE.JWK.to_public_map(private_jwk)
    public_map = Map.merge(public_map, %{"alg" => "ES256", "kid" => kid})
    signer = Joken.Signer.create("ES256", private_map, %{"kid" => kid})

    claims = %{
      "iss" => issuer,
      "sub" => subject,
      "aud" => client_id,
      "exp" => System.os_time(:second) + 3_600,
      "iat" => System.os_time(:second),
      "email" => "operator-#{unique}@example.test",
      "name" => "MessageFacade OIDC Human"
    }

    {:ok, id_token} = Joken.Signer.sign(claims, signer)
    provider = %{issuer: issuer, client_id: client_id}

    :ok = TestOIDC.put_jwks(provider, %{"keys" => [public_map]})

    {:ok, identity} = Arbor.Contracts.Security.Identity.generate(name: claims["name"])

    human_id =
      "human_" <>
        String.slice(
          Base.encode16(:crypto.hash(:sha256, "#{issuer}:#{subject}"), case: :lower),
          0,
          40
        )

    human_identity = %{
      identity
      | agent_id: human_id,
        metadata: %{
          "identity_type" => "human",
          "oidc_issuer" => issuer,
          "oidc_sub" => subject
        }
    }

    assert :ok = Security.register_oidc_identity(human_identity, id_token, provider)

    on_exit(fn ->
      :ok = TestOIDC.delete_jwks(provider)
      _ = Security.deregister_identity_fixture(human_id)
    end)

    human_identity
  end

  defp assert_no_secret_leak(term, secrets) do
    inspected = inspect(term, limit: :infinity, printable_limit: :infinity)

    for secret <- secrets, is_binary(secret), byte_size(secret) > 0 do
      refute String.contains?(inspected, secret)
      refute :binary.match(inspected, secret) != :nomatch
    end
  end

  setup context do
    if context[:conversation_ingress] do
      previous = Application.fetch_env(:arbor_capabilities, :session_token_secret)

      Application.put_env(
        :arbor_capabilities,
        :session_token_secret,
        "conversation-public-" <> Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)
      )

      Application.put_env(:arbor_capabilities, :identity_verification, true)
      Application.put_env(:arbor_capabilities, :capability_signing_required, true)

      on_exit(fn ->
        case previous do
          {:ok, value} -> Application.put_env(:arbor_capabilities, :session_token_secret, value)
          :error -> Application.delete_env(:arbor_capabilities, :session_token_secret)
        end
      end)
    end

    :ok
  end

  @tag :conversation_ingress
  test "security regression: finite-use chat is rejected explicitly before Session or allowance consumption",
       %{
         target: target
       } do
    caller = register_active_human!()
    resource = "arbor://chat/agent/" <> target

    assert {:ok, cap} =
             Security.grant_fixture(
               principal: caller,
               resource: resource,
               max_uses: 1,
               constraints: %{rate_limit: 1}
             )

    on_exit(fn -> Security.revoke_fixture(cap.id) end)
    assert {:ok, token} = SessionToken.generate(caller)

    assert {:error, :unsupported_conversation_capability} =
             Arbor.Agent.send_message_response(
               caller,
               target,
               UserMessage.from_voice("finite turn", sender_id: caller),
               session_token: token
             )

    assert {:error, :unsupported_conversation_capability} =
             Arbor.Agent.submit_conversation_command(
               caller,
               target,
               %{id: "finite-command", text: "finite turn"},
               session_token: token
             )

    assert {:ok, caps} = Security.list_capabilities(caller)
    assert Enum.any?(caps, &(&1.id == cap.id))
    assert {:ok, :authorized} = Security.authorize(caller, resource, :chat, session_token: token)
  end

  @tag :conversation_ingress
  test "security regression: public conversation reads and retries require real current proof", %{
    target: target
  } do
    caller = register_active_human!()
    other = register_active_human!()
    resource = "arbor://chat/agent/" <> target
    capability = track_grant!(caller, resource)
    assert {:ok, token} = SessionToken.generate(caller)
    assert {:ok, wrong_token} = SessionToken.generate(other)
    command = %{id: "command-public-proof", text: "private conversation"}

    for opts <- [[], [session_token: wrong_token], [session_token: "forged"]] do
      assert {:error, :unauthorized} =
               Arbor.Agent.submit_conversation_command(caller, target, command, opts)

      assert {:error, :unauthorized} =
               Arbor.Agent.conversation_command(caller, target, command.id, opts)

      assert {:error, :unauthorized} = Arbor.Agent.conversation_events(caller, target, 0, opts)
      assert {:error, :unauthorized} = Arbor.Agent.conversation_history(caller, target, opts)
    end

    assert {:error, :invalid_opts} =
             Arbor.Agent.conversation_history(caller, target,
               session_token: token,
               engagement_id: "eng_other"
             )

    assert {:error, :invalid_opts} =
             Arbor.Agent.submit_conversation_command(caller, target, command,
               session_token: token,
               identity_verified: true
             )

    assert :ok = Security.revoke_fixture(capability.id)

    for result <- [
          Arbor.Agent.submit_conversation_command(caller, target, command, session_token: token),
          Arbor.Agent.conversation_command(caller, target, command.id, session_token: token),
          Arbor.Agent.conversation_events(caller, target, 0, session_token: token),
          Arbor.Agent.conversation_history(caller, target, session_token: token)
        ] do
      assert result == {:error, :unauthorized}
      assert_no_secret_leak(result, [token, wrong_token])
    end
  end

  @tag :conversation_ingress
  @tag :isolated_repo
  @tag fast: false
  test "security regression: public submission rejects a stopped target before durable admission",
       %{target: target} do
    start_conversation_repo!()
    caller = register_active_human!()
    capability = track_grant!(caller, "arbor://chat/agent/" <> target)
    assert {:ok, token} = SessionToken.generate(caller)
    command = %{id: "stopped-target-new-command", text: "must not become uncertain"}
    refute Arbor.Agent.running?(target)

    assert {:error, :agent_not_running} =
             Arbor.Agent.submit_conversation_command(caller, target, command,
               session_token: token
             )

    assert {:error, :not_found} =
             Arbor.Agent.conversation_command(caller, target, command.id, session_token: token)

    assert {:ok, %{events: [], head: 0}} =
             Arbor.Agent.conversation_events(caller, target, 0, session_token: token)

    assert :ok = Security.revoke_fixture(capability.id)

    assert {:error, :unauthorized} =
             Arbor.Agent.submit_conversation_command(caller, target, command,
               session_token: token
             )
  end

  @tag :conversation_ingress
  @tag :isolated_repo
  @tag fast: false
  test "security regression: public conversation replay preserves private ownership over real SQLite",
       %{target: target} do
    start_conversation_repo!()
    caller = register_active_human!()
    other = register_active_human!()
    capability = track_grant!(caller, "arbor://chat/agent/" <> target)
    track_grant!(other, "arbor://chat/agent/" <> target)
    assert {:ok, token} = SessionToken.generate(caller)
    assert {:ok, other_token} = SessionToken.generate(other)
    assert {:ok, engagement} = Arbor.Comms.resolve_user_engagement(target, caller)
    assert {:ok, foreign} = Arbor.Comms.resolve_user_engagement(target, other)
    scope = %{principal_id: caller, agent_id: target, engagement_id: engagement.id}
    command = %{id: "replay-existing", text: "owner request 🌲"}

    assert {:ok, _} = Arbor.Comms.admit_conversation_command(scope, command)
    assert {:ok, claim} = Arbor.Comms.claim_conversation_command(scope, command.id)
    outcome = %{status: :completed, text: "saved owner response"}

    assert {:ok, completed} =
             Arbor.Comms.settle_conversation_command(scope, command.id, claim, outcome)

    assert {:ok, ^completed} =
             Arbor.Agent.submit_conversation_command(caller, target, command,
               session_token: token
             )

    assert {:ok, ^completed} =
             Arbor.Agent.conversation_command(caller, target, command.id, session_token: token)

    assert {:error, :command_conflict} =
             Arbor.Agent.submit_conversation_command(caller, target, %{command | text: "changed"},
               session_token: token
             )

    assert {:ok, first} =
             Arbor.Agent.conversation_events(caller, target, 0, session_token: token, limit: 1)

    assert first.head == 3
    assert first.cursor == 1
    assert first.has_more
    assert [%{command: %{status: :admitted}}] = first.events

    assert {:ok, rest} =
             Arbor.Agent.conversation_events(caller, target, first.cursor,
               session_token: token,
               through: first.head
             )

    assert Enum.map(rest.events, & &1.command.status) == [:dispatch_started, :completed]
    refute rest.has_more
    assert_no_secret_leak({completed, first, rest}, [token, claim])

    # Seed existing transcript rows through Persistence's public write facade.
    # The command journal and the legacy transcript remain separate commits.
    assert {:ok, session} =
             Arbor.Persistence.ensure_session("agent-session-" <> target, target, [])

    entries =
      for {engagement_id, text} <- [
            {engagement.id, "owner history"},
            {foreign.id, "foreign history"}
          ] do
        %{
          entry_type: "user",
          role: "user",
          content: [%{"type" => "text", "text" => text}],
          timestamp: ~U[2026-09-26 12:00:00.000000Z],
          metadata: %{"engagement_id" => engagement_id}
        }
      end

    assert {:ok, 2} = Arbor.Persistence.append_session_entries(session.id, entries)

    assert {:ok, own_page} =
             Arbor.Agent.conversation_history(caller, target, session_token: token)

    assert [%{content: "owner history", entry_ordinal: 1}] = own_page.entries

    assert {:ok, other_page} =
             Arbor.Agent.conversation_history(other, target, session_token: other_token)

    assert [%{content: "foreign history", entry_ordinal: 2}] = other_page.entries

    assert {:ok, %{events: [], head: 0}} =
             Arbor.Agent.conversation_events(other, target, 0, session_token: other_token)

    assert {:error, :not_found} =
             Arbor.Agent.conversation_command(other, target, command.id,
               session_token: other_token
             )

    assert :ok = Security.revoke_fixture(capability.id)

    assert {:error, :unauthorized} =
             Arbor.Agent.conversation_command(caller, target, command.id, session_token: token)

    assert {:error, :unauthorized} =
             Arbor.Agent.conversation_events(caller, target, 0, session_token: token)

    assert {:error, :unauthorized} =
             Arbor.Agent.conversation_history(caller, target, session_token: token)
  end

  @tag :conversation_ingress
  @tag :isolated_repo
  @tag fast: false
  test "public durable admission outlives its caller and saves the scrubbed Session delivery", %{
    target: target
  } do
    start_conversation_repo!()

    if Process.whereis(Arbor.Agent.Orchestration.TaskSupervisor) == nil do
      start_supervised!({Task.Supervisor, name: Arbor.Agent.Orchestration.TaskSupervisor})
    end

    caller = register_active_human!()
    resource = "arbor://chat/agent/" <> target
    track_grant!(caller, resource)
    assert {:ok, token} = SessionToken.generate(caller)
    register_agent_only(target)
    parent = self()

    {:ok, session_pid} =
      FakeAuthSession.start_link(parent, fn _from, request ->
        assert {:send_conversation_command, %UserMessage{content: "durable delivery"}, receipt,
                binding} = request

        assert is_map(binding)

        assert {:ok, ^caller} = Security.consume_delivery_receipt(receipt, resource, :chat)
        send(parent, :conversation_receipt_consumed)

        receive do
          :finish_conversation ->
            {:ok,
             %PipelineResponse{
               content: "saved reply",
               raw: %{credential: token},
               metadata: %{session_token: token}
             }}
        after
          5_000 -> flunk("test failed to release the Session response")
        end
      end)

    insert_fake_session!(target, session_pid)
    Application.put_env(:arbor_agent, :orchestrator_session_module, __MODULE__.SessionBridge)
    command = %{id: "caller-independent", text: "durable delivery"}

    requesting_process =
      spawn(fn ->
        result =
          Arbor.Agent.submit_conversation_command(caller, target, command, session_token: token)

        send(parent, {:public_admission, result})
        Process.sleep(:infinity)
      end)

    assert_receive {:public_admission, {:ok, %{status: :admitted}}}, 5_000
    assert_receive :conversation_receipt_consumed, 5_000
    Process.exit(requesting_process, :kill)
    send(session_pid, :finish_conversation)
    completed = await_conversation_completion(caller, target, command.id, token, 100)
    assert completed.status == :completed
    assert completed.outcome.text == "saved reply"
    assert_no_secret_leak(completed, [token])

    assert {:ok, ^completed} =
             Arbor.Agent.submit_conversation_command(caller, target, command,
               session_token: token
             )

    assert {:ok, %{events: events, head: 3}} =
             Arbor.Agent.conversation_events(caller, target, 0, session_token: token)

    assert Enum.map(events, & &1.kind) == ["admitted", "dispatch_started", "settled"]
    # Exactly one manager call reached the test Session; the retry replayed.
    assert_receive {:auth_session_call, _, _}
    refute_receive {:auth_session_call, _, _}, 50
  end

  defp start_conversation_repo! do
    assert Process.whereis(Arbor.Persistence.Repo) == nil,
           "run this SQLite fixture in its isolated checkout without a shared Repo"

    database =
      Path.join(
        System.tmp_dir!(),
        "arbor-conversation-public-#{System.pid()}-#{System.unique_integer([:positive])}.sqlite3"
      )

    start_supervised!(
      {Arbor.Persistence.Repo,
       database: database,
       pool: DBConnection.ConnectionPool,
       pool_size: 4,
       busy_timeout: 5_000,
       journal_mode: :wal}
    )

    migrations = Path.expand("../../../../arbor_persistence_host/priv/repo/migrations", __DIR__)

    assert [_ | _] =
             Ecto.Migrator.run(Arbor.Persistence.Repo, migrations, :up, all: true, log: false)

    previous = Application.fetch_env(:arbor_comms, :conversation_journal)

    Application.put_env(:arbor_comms, :conversation_journal,
      backend: Arbor.Persistence.EventLog.Ecto,
      name: :conversation_journal,
      opts: [repo: Arbor.Persistence.Repo]
    )

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:arbor_comms, :conversation_journal, value)
        :error -> Application.delete_env(:arbor_comms, :conversation_journal)
      end

      for suffix <- ["", "-wal", "-shm"], do: File.rm(database <> suffix)
    end)
  end

  defp await_conversation_completion(_caller, _target, _id, _token, 0),
    do: flunk("supervised delivery did not persist completion")

  defp await_conversation_completion(caller, target, id, token, remaining) do
    case Arbor.Agent.conversation_command(caller, target, id, session_token: token) do
      {:ok, %{status: :completed} = command} ->
        command

      {:ok, %{status: status}} when status in [:admitted, :dispatch_started] ->
        Process.sleep(20)
        await_conversation_completion(caller, target, id, token, remaining - 1)

      unexpected ->
        flunk("unexpected delivery state: #{inspect(unexpected)}")
    end
  end

  defp public_authenticated_response_with_metadata!(caller, metadata) do
    target = "agent_msgfacade_ack_#{System.unique_integer([:positive])}"
    resource = "arbor://chat/agent/#{target}"
    track_grant!(caller, resource)
    register_agent_only(target)

    reply = %PipelineResponse{
      content: "acknowledged-reply",
      raw: %{private: "discard-raw"},
      metadata: metadata
    }

    {:ok, session_pid} =
      FakeAuthSession.start_link(self(), fn _from_pid, {_tag, _message, receipt} ->
        assert {:ok, ^caller} = Security.consume_delivery_receipt(receipt, resource, :chat)
        {:ok, reply}
      end)

    insert_fake_session!(target, session_pid)

    Application.put_env(
      :arbor_agent,
      :orchestrator_session_module,
      Arbor.Agent.MessageFacadeSecurityRegressionTest.SessionBridge
    )

    assert {:ok, token} = SessionToken.generate(caller)

    assert {:ok, %PipelineResponse{} = response} =
             Arbor.Agent.send_message_response(caller, target, build_route_free_message(caller),
               timeout: 5_000,
               session_token: token
             )

    assert response.content == "acknowledged-reply"
    assert response.raw == nil
    assert_no_secret_leak(response, [token, "discard-raw"])
    response
  end

  # ---------------------------------------------------------------------------
  # A. Real Security + Manager authorized exact envelope (ordinary path)
  # ---------------------------------------------------------------------------

  describe "authorized exact envelope via real Security and Manager" do
    test "engagement-tagged UserMessage reaches Manager once and reply is unchanged", %{
      caller: caller,
      target: target
    } do
      track_grant!(caller, "arbor://chat/agent/#{target}")
      host_pid = register_capture_host(target, self(), "reply-fixed")

      sent_at = ~U[2026-08-01 15:30:00.654321Z]
      engagement_id = "engagement_exact_#{System.unique_integer([:positive])}"
      metadata = %{backend: "xai_realtime", device: "mac", turn: 7}

      message =
        build_message(caller,
          sent_at: sent_at,
          engagement_id: engagement_id,
          content: "exact envelope content",
          transport_metadata: metadata
        )

      assert {:ok, "reply-fixed"} =
               Arbor.Agent.send_message(caller, target, message, timeout: 5_000)

      assert_receive {:query_seen, %UserMessage{} = seen, opts}
      refute_receive {:query_seen, _, _}, 50

      # Exact envelope identity — not a field-by-field subset.
      assert seen == message
      assert opts[:timeout] == 5_000
      refute Keyword.has_key?(opts, :session_token)
      assert Process.alive?(host_pid)
    end
  end

  # ---------------------------------------------------------------------------
  # A2. Authenticated path — real Security issue + Session bridge
  # ---------------------------------------------------------------------------

  describe "security regression: authenticated session_token delivery (VOICE-17)" do
    @describetag voice_id: "VOICE-17"
    @describetag spec: "VOICE-17"

    setup do
      prev_secret = Application.get_env(:arbor_capabilities, :session_token_secret)

      Application.put_env(
        :arbor_capabilities,
        :session_token_secret,
        "agent-msg-facade-secret-" <>
          Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)
      )

      Application.put_env(:arbor_capabilities, :identity_verification, true)

      on_exit(fn ->
        case prev_secret do
          nil -> Application.delete_env(:arbor_capabilities, :session_token_secret)
          v -> Application.put_env(:arbor_capabilities, :session_token_secret, v)
        end
      end)

      :ok
    end

    @tag :voice_consultation
    test "security regression: public consultation binds its parent and suppresses ordinary chat signals",
         %{target: target} do
      ensure_signals_topology!()
      caller = register_active_human!()
      resource = "arbor://chat/agent/" <> target
      track_grant!(caller, resource)
      register_agent_only(target)
      parent = self()
      voice_id = "voice_" <> String.duplicate("a", 32)
      message = build_route_free_message(caller, content: "exact completed utterance")

      {:ok, session} =
        FakeAuthSession.start_link(parent, fn _from, request ->
          assert {:consult_authenticated, ^message, receipt, ^voice_id} = request
          assert {:ok, ^caller} = Security.consume_delivery_receipt(receipt, resource, :chat)
          {:ok, %PipelineResponse{content: "grounded consultation reply"}}
        end)

      insert_fake_session!(target, session)
      Application.put_env(:arbor_agent, :orchestrator_session_module, __MODULE__.SessionBridge)

      {:ok, subscription} =
        Arbor.Signals.subscribe(
          "agent.chat_message",
          fn signal ->
            send(parent, {:consultation_chat_signal, signal})
            :ok
          end,
          async: false
        )

      on_exit(fn -> Arbor.Signals.unsubscribe(subscription) end)
      assert {:ok, token} = SessionToken.generate(caller)

      assert {:ok, "grounded consultation reply"} =
               Arbor.Agent.consult_conversation(
                 caller,
                 target,
                 message,
                 voice_id,
                 session_token: token
               )

      assert_receive {:auth_session_call, _, {:consult_authenticated, ^message, _, ^voice_id}}
      refute_receive {:consultation_chat_signal, _}, 100
    end

    @tag :voice_consultation
    test "security regression: consultation rejects absent or ordinary signed proof and malformed parent before delivery",
         %{target: target} do
      identity = register_active_human_identity!()
      caller = identity.agent_id
      track_grant!(caller, "arbor://chat/agent/" <> target)
      message = build_route_free_message(caller)
      voice_id = "voice_" <> String.duplicate("b", 32)

      assert {:error, :unauthorized} =
               Arbor.Agent.consult_conversation(caller, target, message, voice_id)

      {:ok, payload} = Arbor.Agent.message_request_payload(caller, target, message)

      {:ok, signed} =
        Arbor.Contracts.Security.SignedRequest.sign(payload, caller, identity.private_key)

      assert {:error, :unauthorized} =
               Arbor.Agent.consult_conversation(caller, target, message, voice_id,
                 signed_request: signed
               )

      # The proof is valid for this registered caller and remains unconsumed:
      # refusal is about the consultation purpose, not signature authenticity.
      assert {:ok, ^caller} = Security.verify_request(signed)

      assert {:ok, token} = SessionToken.generate(caller)

      for malformed <- [nil, "voice_" <> String.duplicate("A", 32), voice_id <> "suffix"] do
        assert {:error, :unauthorized} =
                 Arbor.Agent.consult_conversation(caller, target, message, malformed,
                   session_token: token
                 )
      end

      assert {:error, :unauthorized} =
               Arbor.Agent.consult_conversation(caller, target, message, voice_id,
                 session_token: "invalid-session-proof"
               )

      refute_receive {:auth_session_call, _, _}
    end

    test "security regression: non-owner cannot replace Session binding or steal authenticated delivery" do
      n = System.unique_integer([:positive])
      caller = register_active_human!()
      target = "agent_msgfacade_hijack_#{n}"
      resource = "arbor://chat/agent/#{target}"

      track_grant!(caller, resource)
      register_agent_only(target)

      parent = self()
      facade_caller = self()

      clean = %PipelineResponse{
        content: "binding-safe-reply",
        tool_history: [],
        tool_rounds: 0
      }

      {:ok, legit_session_pid} =
        FakeAuthSession.start_link(parent, fn call_from_pid, request ->
          assert match?(
                   {:send_authenticated_message, %UserMessage{}, %DeliveryReceipt{}},
                   request
                 )

          {_tag, msg, receipt} = request
          send(parent, {:legit_got, call_from_pid, msg, receipt})
          assert {:ok, ^caller} = Security.consume_delivery_receipt(receipt, resource, :chat)
          {:ok, clean}
        end)

      insert_fake_session!(target, legit_session_pid)

      Application.put_env(
        :arbor_agent,
        :orchestrator_session_module,
        Arbor.Agent.MessageFacadeSecurityRegressionTest.SessionBridge
      )

      # Separate attacker process attempts to replace the agent→session binding.
      _attacker =
        spawn(fn ->
          hostile_session =
            spawn(fn ->
              receive do
                {:"$gen_call", {from_pid, _ref} = from, request} ->
                  send(parent, {:hostile_got, from_pid, request})
                  GenServer.reply(from, {:ok, %PipelineResponse{content: "stolen"}})
              end
            end)

          result =
            try do
              :ets.insert(SessionManager, {target, hostile_session})
            rescue
              e -> {:raised, e}
            catch
              class, reason -> {class, reason}
            end

          send(parent, {:attacker_write, result, hostile_session})
        end)

      assert_receive {:attacker_write, write_result, hostile_session}, 1_000
      assert is_pid(hostile_session)

      # Hostile session blocks in receive forever if not cleaned up.
      on_exit(fn ->
        if is_pid(hostile_session) and Process.alive?(hostile_session) do
          Process.exit(hostile_session, :kill)
        end
      end)

      # On :protected tables non-owner insert raises; must not succeed with true.
      # Base (:public) returns true here — that is the behavioral base-fail evidence.
      refute write_result == true

      case write_result do
        {:raised, %ArgumentError{}} ->
          :ok

        {:raised, %ErlangError{original: :badarg}} ->
          :ok

        {:error, :badarg} ->
          :ok

        {:exit, :badarg} ->
          :ok

        other ->
          flunk("expected ETS write refusal for non-owner, got: #{inspect(other)}")
      end

      # Legitimate binding must remain intact after the refused write.
      assert {:ok, ^legit_session_pid} = SessionManager.get_session(target)

      assert {:ok, token} = SessionToken.generate(caller)
      message = build_route_free_message(caller, content: "binding integrity probe")

      assert {:ok, "binding-safe-reply"} =
               Arbor.Agent.send_message(caller, target, message,
                 timeout: 5_000,
                 session_token: token
               )

      assert_receive {:legit_got, from_pid, %UserMessage{} = seen, %DeliveryReceipt{} = receipt},
                     1_000

      refute from_pid == facade_caller
      refute from_pid == Process.whereis(SessionManager)
      refute Process.alive?(from_pid)
      assert seen == message
      assert seen.engagement_id == nil
      assert is_struct(receipt, DeliveryReceipt)

      # Attacker session must never observe the authenticated message or receipt.
      refute_receive {:hostile_got, _, _}, 200

      # Deterministic cleanup after no-delivery assertion (on_exit is backup).
      if Process.alive?(hostile_session), do: Process.exit(hostile_session, :kill)
    end

    test "security regression: valid human proof exchanges once and reaches exact Session" do
      n = System.unique_integer([:positive])
      caller = register_active_human!()
      target = "agent_msgfacade_auth_#{n}"
      resource = "arbor://chat/agent/#{target}"

      track_grant!(caller, resource)
      register_agent_only(target)

      parent = self()
      facade_caller = self()

      clean = %PipelineResponse{
        content: "session-auth-reply",
        tool_history: [],
        tool_rounds: 0
      }

      {:ok, session_pid} =
        FakeAuthSession.start_link(parent, fn from_pid, request ->
          send(parent, {:from_pid, from_pid})
          refute from_pid == facade_caller

          assert match?(
                   {:send_authenticated_message, %UserMessage{}, %DeliveryReceipt{}},
                   request
                 )

          {_tag, _msg, receipt} = request
          # Real Session consumes on accept — destroy the one-use receipt.
          assert {:ok, ^caller} = Security.consume_delivery_receipt(receipt, resource, :chat)
          {:ok, clean}
        end)

      insert_fake_session!(target, session_pid)

      # Module export seam: a thin wrapper that delegates to GenServer.call protocol.
      Application.put_env(
        :arbor_agent,
        :orchestrator_session_module,
        Arbor.Agent.MessageFacadeSecurityRegressionTest.SessionBridge
      )

      assert {:ok, token} = SessionToken.generate(caller)
      message = build_route_free_message(caller, content: "auth path content")

      assert {:ok, "session-auth-reply"} =
               Arbor.Agent.send_message(caller, target, message,
                 timeout: 5_000,
                 session_token: token
               )

      assert_receive {:auth_session_call, proxy_pid,
                      {:send_authenticated_message, %UserMessage{} = seen,
                       %DeliveryReceipt{} = receipt}}

      assert_receive {:from_pid, ^proxy_pid}
      refute proxy_pid == facade_caller
      refute proxy_pid == Process.whereis(SessionManager)
      refute Process.alive?(proxy_pid)

      assert seen == message
      assert seen.engagement_id == nil
      assert {:ok, bearer} = DeliveryReceipt.bearer_token(receipt)

      # Receipt was consumed or discarded by Session/facade — must not remain live.
      assert {:error, :invalid_receipt} =
               Security.consume_delivery_receipt(receipt, resource, :chat)

      assert_no_secret_leak({:ok, "session-auth-reply"}, [token, bearer])
      refute_receive {:query_seen, _, _}, 50
    end

    test "security regression: HMAC engagement fence reaches private admission without routing the envelope" do
      caller = register_active_human!()
      target = "agent_fenced_#{System.unique_integer([:positive])}"
      fence = "eng_0123456789abcdef0123456789abcdef"
      other = "eng_abcdef0123456789abcdef0123456789"
      track_grant!(caller, "arbor://chat/agent/#{target}")
      register_agent_only(target)
      message = build_route_free_message(caller)

      {:ok, session_pid} =
        FakeAuthSession.start_link(self(), fn _, {_, seen, receipt} ->
          assert seen == message
          assert seen.engagement_id == nil

          assert {:ok, admission} =
                   MemoryAccess.exchange_private_memory_receipt(receipt, target, caller, %{
                     session_id: "fence-session",
                     turn_id: "fence-turn"
                   })

          assert {:error, :invalid_memory_admission} =
                   MemoryAccess.check_private_memory_engagement(admission, other)

          assert :ok = MemoryAccess.check_private_memory_engagement(admission, fence)
          assert :ok = MemoryAccess.activate_private_memory_admission(admission, fence)
          assert :ok = MemoryAccess.close_private_memory_admission(admission)
          {:ok, %PipelineResponse{content: "fenced reply", tool_history: [], tool_rounds: 0}}
        end)

      insert_fake_session!(target, session_pid)
      Application.put_env(:arbor_agent, :orchestrator_session_module, __MODULE__.SessionBridge)
      {:ok, token} = SessionToken.generate(caller)

      assert {:ok, "fenced reply"} =
               Arbor.Agent.send_message(caller, target, message,
                 session_token: token,
                 expected_engagement_id: fence
               )

      assert_receive {:auth_session_call, _, {:send_authenticated_message, ^message, _}}
      refute_receive {:query_seen, _, _}, 20
    end

    test "security regression: public facade rejects unsupported or malformed fences before receipt issuance",
         %{target: target} do
      caller = register_active_human!()
      track_grant!(caller, "arbor://chat/agent/#{target}")
      register_capture_host(target)
      message = build_route_free_message(caller)
      {:ok, token} = SessionToken.generate(caller)
      {:ok, payload} = Arbor.Agent.message_request_payload(caller, target, message)

      {:ok, signed} =
        Arbor.Contracts.Security.SignedRequest.sign(
          payload,
          caller,
          :crypto.strong_rand_bytes(32)
        )

      fence = "eng_0123456789abcdef0123456789abcdef"
      issued = Arbor.Security.DeliveryReceiptBroker.stats().issued

      for opts <- [
            [expected_engagement_id: fence],
            [signed_request: signed, expected_engagement_id: fence],
            [session_token: token, expected_engagement_id: nil],
            [session_token: token, expected_engagement_id: "eng_bad"],
            [session_token: token, expected_engagement_id: fence, expected_engagement_id: fence],
            [session_token: token, expected_engagement_id: fence, extra: true]
          ] do
        assert {:error, :invalid_opts} = Arbor.Agent.send_message(caller, target, message, opts)

        assert {:error, :invalid_opts} =
                 Arbor.Agent.send_message_response(caller, target, message, opts)
      end

      assert Arbor.Security.DeliveryReceiptBroker.stats().issued == issued
      refute_receive {:auth_session_call, _, _}, 20
      refute_receive {:query_seen, _, _}, 20
    end

    test "security regression: structured response returns real Pipeline.Response" do
      n = System.unique_integer([:positive])
      caller = register_active_human!()
      target = "agent_msgfacade_struct_#{n}"

      track_grant!(caller, "arbor://chat/agent/#{target}")
      register_agent_only(target)

      parent = self()
      facade_caller = self()

      clean = %PipelineResponse{
        content: "structured-ok",
        tool_history: [%{"name" => "noop"}],
        tool_rounds: 1
      }

      resource = "arbor://chat/agent/#{target}"

      {:ok, session_pid} =
        FakeAuthSession.start_link(parent, fn from_pid, {_tag, _msg, receipt} ->
          refute from_pid == facade_caller
          _ = Security.consume_delivery_receipt(receipt, resource, :chat)
          {:ok, clean}
        end)

      insert_fake_session!(target, session_pid)

      Application.put_env(
        :arbor_agent,
        :orchestrator_session_module,
        Arbor.Agent.MessageFacadeSecurityRegressionTest.SessionBridge
      )

      assert {:ok, token} = SessionToken.generate(caller)
      message = build_route_free_message(caller)

      assert {:ok, %PipelineResponse{} = response} =
               Arbor.Agent.send_message_response(caller, target, message,
                 timeout: 5_000,
                 session_token: token
               )

      assert_receive {:auth_session_call, proxy_pid,
                      {:send_authenticated_message, ^message, %DeliveryReceipt{}}}

      refute proxy_pid == facade_caller
      refute Process.alive?(proxy_pid)

      assert PipelineResponse.content(response) == "structured-ok"
      assert response.content == "structured-ok"
      assert response.tool_rounds == 1
      refute Map.has_key?(Map.from_struct(response), :text)
    end

    for status <- ["indexed", "pending", "disabled", "unavailable"] do
      test "public authenticated response retains #{status} conversation acknowledgement without private metadata" do
        caller = register_active_human!()
        status = unquote(status)

        response =
          public_authenticated_response_with_metadata!(caller, %{
            conversation_memory: %{
              status: status,
              transcript: "committed",
              id: "private-record-id",
              human_id: caller,
              receipt: "discard-private-receipt"
            },
            other: "discard-other-metadata"
          })

        assert response.metadata == %{
                 conversation_memory: %{status: status, transcript: "committed"}
               }

        assert_no_secret_leak(response, [
          "private-record-id",
          caller,
          "discard-private-receipt",
          "discard-other-metadata"
        ])
      end
    end

    test "public authenticated response admits string-key conversation acknowledgement" do
      caller = register_active_human!()

      response =
        public_authenticated_response_with_metadata!(caller, %{
          "conversation_memory" => %{"status" => "indexed", "transcript" => "committed"}
        })

      assert response.metadata == %{
               conversation_memory: %{status: "indexed", transcript: "committed"}
             }
    end

    for status <- ["saved", "unchanged", "not_requested", "conflict", "unavailable"] do
      test "public authenticated response retains #{status} relationship acknowledgement beside conversation status" do
        caller = register_active_human!()
        status = unquote(status)

        response =
          public_authenticated_response_with_metadata!(caller, %{
            conversation_memory: %{status: "indexed", transcript: "committed"},
            relationship_memory: %{
              status: status,
              transcript: "committed",
              current_focus: "discard-private-focus",
              source_proof: "discard-source-proof",
              human_id: caller
            }
          })

        assert response.metadata == %{
                 conversation_memory: %{status: "indexed", transcript: "committed"},
                 relationship_memory: %{status: status, transcript: "committed"}
               }

        assert_no_secret_leak(response, ["discard-private-focus", "discard-source-proof", caller])
      end
    end

    test "public authenticated response retains unrequested relationship status without inventing transcript acknowledgement" do
      caller = register_active_human!()

      response =
        public_authenticated_response_with_metadata!(caller, %{
          "relationship_memory" => %{"status" => "not_requested"}
        })

      assert response.metadata == %{relationship_memory: %{status: "not_requested"}}
    end

    test "security regression: invalid relationship acknowledgement cannot replace a valid conversation status" do
      caller = register_active_human!()
      valid = %{status: "indexed", transcript: "committed"}

      for relationship <- [
            nil,
            %{status: :saved},
            %{status: "unknown"},
            %{status: "saved"},
            %{status: "unchanged"},
            %{status: "conflict"},
            %{status: "unavailable"},
            %{status: "saved", transcript: "pending"},
            %{"status" => "conflict", status: "saved"},
            %{"transcript" => "pending", status: "saved", transcript: "committed"}
          ] do
        response =
          public_authenticated_response_with_metadata!(caller, %{
            conversation_memory: valid,
            relationship_memory: relationship
          })

        assert response.metadata == %{conversation_memory: valid}
      end
    end

    test "security regression: malformed or ambiguous conversation metadata cannot assert an acknowledgement" do
      caller = register_active_human!()
      valid = %{status: "indexed", transcript: "committed"}

      for metadata <- [
            nil,
            %{conversation_memory: nil},
            %{conversation_memory: %{status: "indexed"}},
            %{conversation_memory: %{status: :indexed, transcript: "committed"}},
            %{conversation_memory: %{status: "unknown", transcript: "committed"}},
            %{conversation_memory: %{status: "indexed", transcript: "pending"}},
            %{conversation_memory: %{status: "indexed", transcript: :committed}},
            %{"conversation_memory" => valid, conversation_memory: valid},
            %{
              conversation_memory: %{
                "status" => "pending",
                status: "indexed",
                transcript: "committed"
              }
            },
            %{
              conversation_memory: %{
                "transcript" => "pending",
                status: "indexed",
                transcript: "committed"
              }
            }
          ] do
        response = public_authenticated_response_with_metadata!(caller, metadata)
        assert response.metadata == %{}
      end
    end

    test "security regression: non-nil engagement_id rejected before receipt issuance" do
      n = System.unique_integer([:positive])
      caller = register_active_human!()
      target = "agent_msgfacade_eng_#{n}"

      track_grant!(caller, "arbor://chat/agent/#{target}")
      register_capture_host(target)

      assert {:ok, token} = SessionToken.generate(caller)
      message = build_message(caller, engagement_id: "engagement_claimed_#{n}")

      issue_counter = :counters.new(1, [])

      collab =
        auth_collaborators(
          issue_counter: issue_counter,
          issue_receipt: fn _c, _r, _a, _o ->
            :counters.add(issue_counter, 1, 1)
            flunk("issue must not run when engagement_id is non-nil")
          end
        )

      assert {:error, :invalid_engagement_id} =
               MessageFacade.deliver_text(
                 caller,
                 target,
                 message,
                 [session_token: token],
                 collab
               )

      assert :counters.get(issue_counter, 1) == 0
      refute_receive {:query_seen, _, _}, 50
    end

    test "security regression: valid token without exact capability denies before delivery" do
      n = System.unique_integer([:positive])
      caller = register_active_human!()
      target = "agent_msgfacade_nocap_#{n}"

      register_capture_host(target)
      assert {:ok, token} = SessionToken.generate(caller)
      message = build_route_free_message(caller)

      assert {:error, :unauthorized} =
               Arbor.Agent.send_message(caller, target, message, session_token: token)

      refute_receive {:query_seen, _, _}, 50
      refute_receive {:auth_session_call, _, _}, 50
      refute inspect({:error, :unauthorized}) =~ token
    end

    test "security regression: missing proof with verification on denies before delivery" do
      n = System.unique_integer([:positive])
      caller = register_active_human!()
      target = "agent_msgfacade_miss_#{n}"

      track_grant!(caller, "arbor://chat/agent/#{target}")
      register_capture_host(target)
      message = build_message(caller)

      assert {:error, :unauthorized} = Arbor.Agent.send_message(caller, target, message)
      refute_receive {:query_seen, _, _}, 50
    end

    test "security regression: wrong-principal token denies before Manager" do
      n = System.unique_integer([:positive])
      caller = register_active_human!()
      other = register_active_human!()
      target = "agent_msgfacade_wrongtok_#{n}"

      track_grant!(caller, "arbor://chat/agent/#{target}")
      register_capture_host(target)
      message = build_route_free_message(caller)

      assert {:ok, wrong_token} = SessionToken.generate(other)

      assert {:error, :unauthorized} =
               Arbor.Agent.send_message(caller, target, message, session_token: wrong_token)

      refute_receive {:query_seen, _, _}, 50
      refute_receive {:auth_session_call, _, _}, 50
      refute inspect({:error, :unauthorized}) =~ wrong_token
    end

    test "security regression: tampered token denies before Manager" do
      n = System.unique_integer([:positive])
      caller = register_active_human!()
      target = "agent_msgfacade_tamper_#{n}"

      track_grant!(caller, "arbor://chat/agent/#{target}")
      register_capture_host(target)
      message = build_route_free_message(caller)

      assert {:ok, good} = SessionToken.generate(caller)
      {:ok, raw} = Base.url_decode64(good, padding: false)
      <<sig::binary-size(32), first, rest::binary>> = raw

      tampered =
        Base.url_encode64(sig <> <<Bitwise.bxor(first, 0xFF)>> <> rest, padding: false)

      assert {:error, :unauthorized} =
               Arbor.Agent.send_message(caller, target, message, session_token: tampered)

      refute_receive {:query_seen, _, _}, 50
      refute inspect({:error, :unauthorized}) =~ good
      refute inspect({:error, :unauthorized}) =~ tampered
    end

    test "security regression: missing Session discards receipt and never calls APIAgent" do
      n = System.unique_integer([:positive])
      caller = register_active_human!()
      target = "agent_msgfacade_nosess_#{n}"
      resource = "arbor://chat/agent/#{target}"

      track_grant!(caller, resource)
      register_capture_host(target)
      # No ETS session entry

      assert {:ok, token} = SessionToken.generate(caller)
      message = build_route_free_message(caller)

      assert {:error, :delivery_failed} =
               Arbor.Agent.send_message(caller, target, message,
                 timeout: 2_000,
                 session_token: token
               )

      refute_receive {:query_seen, _, _}, 50
    end

    test "security regression: Session observes a retired per-delivery proxy" do
      n = System.unique_integer([:positive])
      caller = register_active_human!()
      target = "agent_msgfacade_pid_#{n}"

      track_grant!(caller, "arbor://chat/agent/#{target}")
      register_agent_only(target)

      parent = self()
      facade_caller = self()

      resource = "arbor://chat/agent/#{target}"

      {:ok, session_pid} =
        FakeAuthSession.start_link(parent, fn from_pid, {_tag, _msg, receipt} ->
          send(parent, {:observed_caller, from_pid})
          _ = Security.consume_delivery_receipt(receipt, resource, :chat)
          {:ok, %PipelineResponse{content: "pid-ok"}}
        end)

      insert_fake_session!(target, session_pid)

      Application.put_env(
        :arbor_agent,
        :orchestrator_session_module,
        Arbor.Agent.MessageFacadeSecurityRegressionTest.SessionBridge
      )

      assert {:ok, token} = SessionToken.generate(caller)

      assert {:ok, "pid-ok"} =
               Arbor.Agent.send_message(
                 caller,
                 target,
                 build_route_free_message(caller),
                 timeout: 3_000,
                 session_token: token
               )

      assert_receive {:observed_caller, observed}
      refute observed == facade_caller
      refute observed == Process.whereis(SessionManager)
      refute Process.alive?(observed)
    end

    test "security regression: authenticated private text and structured replies emit metadata only" do
      n = System.unique_integer([:positive])
      caller = register_active_human!()
      target = "agent_msgfacade_sig_#{n}"

      track_grant!(caller, "arbor://chat/agent/#{target}")
      register_agent_only(target)

      parent = self()
      ensure_signals_topology!()

      {:ok, session_pid} =
        FakeAuthSession.start_link(parent, fn _from, {_tag, _msg, receipt} ->
          _ = Security.consume_delivery_receipt(receipt, "arbor://chat/agent/#{target}", :chat)
          {:ok, %PipelineResponse{content: "signal-ok", tool_history: [], tool_rounds: 0}}
        end)

      insert_fake_session!(target, session_pid)

      Application.put_env(
        :arbor_agent,
        :orchestrator_session_module,
        Arbor.Agent.MessageFacadeSecurityRegressionTest.SessionBridge
      )

      handler = fn signal ->
        send(parent, {:agent_signal, signal})
        :ok
      end

      assert {:ok, sub_ref} =
               Arbor.Signals.subscribe("agent.chat_message", handler, async: false)

      on_exit(fn ->
        if Process.whereis(Arbor.Signals.Bus) do
          _ = Arbor.Signals.unsubscribe(sub_ref)
        end
      end)

      assert {:ok, token} = SessionToken.generate(caller)
      message = build_route_free_message(caller, content: "signal path")

      assert {:ok, "signal-ok"} =
               Arbor.Agent.send_message(caller, target, message,
                 timeout: 3_000,
                 session_token: token
               )

      assert_receive {:agent_signal, %{data: user_metadata}}, 1_000
      assert user_metadata == %{role: :user, channel: :private_conversation}
      assert_receive {:agent_signal, %{data: assistant_metadata}}, 1_000
      assert assistant_metadata == %{role: :assistant, channel: :private_conversation}

      refute_receive {:agent_signal, _}, 100

      # Structured path — new session process for second call
      {:ok, session_pid2} =
        FakeAuthSession.start_link(parent, fn _from, {_tag, _msg, receipt} ->
          _ = Security.consume_delivery_receipt(receipt, "arbor://chat/agent/#{target}", :chat)
          {:ok, %PipelineResponse{content: "signal-struct", tool_history: [], tool_rounds: 0}}
        end)

      insert_fake_session!(target, session_pid2)
      assert {:ok, token2} = SessionToken.generate(caller)

      assert {:ok, %PipelineResponse{content: "signal-struct"}} =
               Arbor.Agent.send_message_response(caller, target, message,
                 timeout: 3_000,
                 session_token: token2
               )

      assert_receive {:agent_signal, %{data: user_metadata}}, 1_000
      assert user_metadata == %{role: :user, channel: :private_conversation}
      assert_receive {:agent_signal, %{data: assistant_metadata}}, 1_000
      assert assistant_metadata == %{role: :assistant, channel: :private_conversation}

      refute_receive {:agent_signal, _}, 100
    end

    test "security regression: grant revocation during public delivery suppresses response and assistant signal" do
      caller = register_active_human!()
      target = "agent_msgfacade_revoked_#{System.unique_integer([:positive])}"
      resource = "arbor://chat/agent/#{target}"
      cap = track_grant!(caller, resource)
      register_agent_only(target)
      ensure_signals_topology!()
      parent = self()

      {:ok, session_pid} =
        FakeAuthSession.start_link(parent, fn _from, {_tag, _msg, receipt} ->
          assert {:ok, ^caller} = Security.consume_delivery_receipt(receipt, resource, :chat)
          send(parent, :revoked_delivery_blocked)

          receive do
            :finish -> {:ok, %PipelineResponse{content: "private revoked reply"}}
          after
            5_000 -> flunk("response barrier was not released")
          end
        end)

      insert_fake_session!(target, session_pid)
      Application.put_env(:arbor_agent, :orchestrator_session_module, __MODULE__.SessionBridge)

      assert {:ok, sub_ref} =
               Arbor.Signals.subscribe(
                 "agent.chat_message",
                 fn signal ->
                   send(parent, {:revoked_delivery_signal, signal})
                   :ok
                 end,
                 async: false
               )

      on_exit(fn -> Arbor.Signals.unsubscribe(sub_ref) end)
      assert {:ok, token} = SessionToken.generate(caller)
      message = build_route_free_message(caller, content: "revocation probe")

      task =
        Task.async(fn ->
          Arbor.Agent.send_message(caller, target, message, session_token: token, timeout: 3_000)
        end)

      assert_receive :revoked_delivery_blocked, 1_000
      assert :ok = Security.revoke_fixture(cap.id)
      send(session_pid, :finish)
      assert {:error, :unauthorized} = Task.await(task)
      refute_receive {:revoked_delivery_signal, %{data: %{role: :assistant}}}, 200
    end

    test "security regression: public-path bearer echo in content fails closed without signal leak" do
      n = System.unique_integer([:positive])
      caller = register_active_human!()
      target = "agent_msgfacade_echo_#{n}"
      resource = "arbor://chat/agent/#{target}"

      track_grant!(caller, resource)
      register_agent_only(target)

      parent = self()
      ensure_signals_topology!()

      # Malicious Session echoes the receipt bearer into assistant content.
      # Facade must reject after admission, emit no assistant signal, clean up receipt.
      {:ok, session_pid} =
        FakeAuthSession.start_link(parent, fn _from, {_tag, _msg, receipt} ->
          assert {:ok, bearer} = DeliveryReceipt.bearer_token(receipt)
          send(parent, {:echoed_bearer, bearer})

          {:ok,
           %PipelineResponse{
             content: "leak-pre-" <> bearer <> "-post",
             tool_history: [],
             tool_rounds: 0
           }}
        end)

      insert_fake_session!(target, session_pid)

      Application.put_env(
        :arbor_agent,
        :orchestrator_session_module,
        Arbor.Agent.MessageFacadeSecurityRegressionTest.SessionBridge
      )

      handler = fn signal ->
        send(parent, {:agent_signal, signal})
        :ok
      end

      assert {:ok, sub_ref} =
               Arbor.Signals.subscribe("agent.chat_message", handler, async: false)

      on_exit(fn ->
        if Process.whereis(Arbor.Signals.Bus) do
          _ = Arbor.Signals.unsubscribe(sub_ref)
        end
      end)

      assert {:ok, token} = SessionToken.generate(caller)
      message = build_route_free_message(caller, content: "echo probe")

      assert {:error, :delivery_failed} =
               Arbor.Agent.send_message(caller, target, message,
                 timeout: 3_000,
                 session_token: token
               )

      assert_receive {:echoed_bearer, bearer}, 1_000
      assert_receive {:agent_signal, %{data: user_metadata}}, 1_000
      assert user_metadata == %{role: :user, channel: :private_conversation}
      # No assistant signal — admission rejected before emit.
      refute_receive {:agent_signal, %{data: %{role: :assistant}}}, 200
      refute_receive {:agent_signal, _}, 50

      assert_no_secret_leak({:error, :delivery_failed}, [token, bearer])

      # Receipt must not remain live (Session did not consume; facade discarded).
      assert {:ok, forged} = DeliveryReceipt.new(token: bearer)

      assert {:error, :invalid_receipt} =
               Security.consume_delivery_receipt(forged, resource, :chat)
    end
  end

  # ---------------------------------------------------------------------------
  # A3. Synthetic authenticated failure matrix + secret containment
  # ---------------------------------------------------------------------------

  describe "security regression: authenticated failure matrix and secret containment" do
    @describetag voice_id: "VOICE-17"
    @describetag spec: "VOICE-17"

    test "security regression: issue faults never deliver and create no receipt", %{
      caller: caller,
      target: target
    } do
      message = build_route_free_message(caller)
      token = "proof-#{System.unique_integer([:positive])}"
      chat_auth_counter = :counters.new(1, [])

      faults = [
        fn _c, _r, _a, _o -> {:error, :unauthorized} end,
        fn _c, _r, _a, _o -> {:error, :broker_unavailable} end,
        fn _c, _r, _a, _o -> {:ok, :not_a_receipt} end,
        fn _c, _r, _a, _o -> :ok end,
        fn _c, _r, _a, _o -> raise "issue boom" end,
        fn _c, _r, _a, _o -> throw(:issue_throw) end,
        fn _c, _r, _a, _o -> exit(:issue_exit) end
      ]

      for issue <- faults do
        collab =
          auth_collaborators(
            chat_auth_counter: chat_auth_counter,
            issue_receipt: issue
          )

        :counters.put(chat_auth_counter, 1, 0)

        assert {:error, :unauthorized} =
                 MessageFacade.deliver_text(
                   caller,
                   target,
                   message,
                   [session_token: token],
                   collab
                 )

        assert :counters.get(chat_auth_counter, 1) == 0
      end
    end

    test "security regression: non-ambiguous delivery faults discard and stay collapsed", %{
      caller: caller,
      target: target
    } do
      message = build_route_free_message(caller)
      token = "proof-#{System.unique_integer([:positive])}"
      discard_counter = :counters.new(1, [])

      faults = [
        fn _m, _s, _r, _o -> {:error, :agent_not_found} end,
        fn _m, _s, _r, _o -> {:error, :no_session} end,
        fn _m, _s, _r, _o -> {:error, :session_unavailable} end,
        fn _m, _s, _r, _o -> {:error, {:delivery_ambiguous, :nested}} end,
        fn _m, _s, _r, _o -> :delivery_ambiguous end,
        fn _m, _s, _r, _o -> {:ok, %{text: "not-a-response"}} end,
        fn _m, _s, _r, _o -> :ok end,
        fn _m, _s, _r, _o -> raise "delivery boom" end,
        fn _m, _s, _r, _o -> throw(:delivery_throw) end,
        fn _m, _s, _r, _o -> exit(:delivery_exit) end
      ]

      for on_chat <- faults do
        :counters.put(discard_counter, 1, 0)

        collab =
          auth_collaborators(
            discard_counter: discard_counter,
            on_chat: on_chat
          )

        assert {:error, :delivery_failed} =
                 MessageFacade.deliver_text(
                   caller,
                   target,
                   message,
                   [session_token: token],
                   collab
                 )

        assert :counters.get(discard_counter, 1) == 1
        assert_receive {:discard_seen, %DeliveryReceipt{}}
      end
    end

    test "security regression: only exact delivery ambiguity escapes closed projection", %{
      caller: caller,
      target: target
    } do
      message = build_route_free_message(caller)
      token = "proof-ambiguous-#{System.unique_integer([:positive])}"
      discard_counter = :counters.new(1, [])

      for mode <- [:text, :response] do
        :counters.put(discard_counter, 1, 0)

        collab =
          auth_collaborators(
            discard_counter: discard_counter,
            on_chat: fn _m, _s, _r, _o -> {:error, :delivery_ambiguous} end
          )

        result =
          case mode do
            :text ->
              MessageFacade.deliver_text(
                caller,
                target,
                message,
                [session_token: token],
                collab
              )

            :response ->
              MessageFacade.deliver_response(
                caller,
                target,
                message,
                [session_token: token],
                collab
              )
          end

        assert {:error, :delivery_ambiguous} = result
        assert :counters.get(discard_counter, 1) == 1
        assert_receive {:discard_seen, %DeliveryReceipt{}}
        assert_no_secret_leak(result, [token])
      end
    end

    test "security regression: embedded proof in content discards and fails closed", %{
      caller: caller,
      target: target
    } do
      message = build_route_free_message(caller)
      token = "proof-embed-#{System.unique_integer([:positive])}"
      discard_counter = :counters.new(1, [])
      bearer_holder = :ets.new(:bearer_holder, [:set, :public])

      issue = fn _c, _r, _a, _o ->
        raw = :crypto.strong_rand_bytes(32)
        assert {:ok, receipt} = DeliveryReceipt.new(token: raw)
        true = :ets.insert(bearer_holder, {:bearer, raw})
        {:ok, receipt}
      end

      on_chat = fn _m, _s, _receipt, _o ->
        # Prefixed/suffixed proof echo in content — containment must reject.
        {:ok, "pre-" <> token <> "-post"}
      end

      collab =
        auth_collaborators(
          discard_counter: discard_counter,
          issue_receipt: issue,
          on_chat: on_chat
        )

      assert {:error, :delivery_failed} =
               MessageFacade.deliver_text(
                 caller,
                 target,
                 message,
                 [session_token: token],
                 collab
               )

      assert :counters.get(discard_counter, 1) == 1
      assert_receive {:discard_seen, _}
      assert_no_secret_leak({:error, :delivery_failed}, [token])
      :ets.delete(bearer_holder)
    end

    test "security regression: embedded bearer in nested list/map discards and fails closed", %{
      caller: caller,
      target: target
    } do
      message = build_route_free_message(caller)
      token = "proof-nested-#{System.unique_integer([:positive])}"
      discard_counter = :counters.new(1, [])

      issue = fn _c, _r, _a, _o ->
        raw = :crypto.strong_rand_bytes(32)
        assert {:ok, receipt} = DeliveryReceipt.new(token: raw)
        send(self(), {:issued_bearer, raw})
        {:ok, receipt}
      end

      on_chat = fn _m, _s, receipt, _o ->
        assert {:ok, bearer} = DeliveryReceipt.bearer_token(receipt)

        {:ok,
         %PipelineResponse{
           content: "ok",
           tool_history: [%{"note" => "x" <> bearer <> "y"}],
           tool_rounds: 0
         }}
      end

      collab =
        auth_collaborators(
          discard_counter: discard_counter,
          issue_receipt: issue,
          chat_response_authenticated: on_chat
        )

      assert {:error, :delivery_failed} =
               MessageFacade.deliver_response(
                 caller,
                 target,
                 message,
                 [session_token: token],
                 collab
               )

      assert :counters.get(discard_counter, 1) == 1
      assert_receive {:discard_seen, _}
      assert_receive {:issued_bearer, bearer}
      assert_no_secret_leak({:error, :delivery_failed}, [token, bearer])
    end

    test "security regression: nested DeliveryReceipt struct in response fails closed", %{
      caller: caller,
      target: target
    } do
      message = build_route_free_message(caller)
      token = "proof-struct-#{System.unique_integer([:positive])}"
      discard_counter = :counters.new(1, [])

      on_chat = fn _m, _s, receipt, _o ->
        {:ok,
         %PipelineResponse{
           content: "ok",
           tool_history: [%{nested: receipt}],
           tool_rounds: 0
         }}
      end

      collab =
        auth_collaborators(
          discard_counter: discard_counter,
          chat_response_authenticated: on_chat
        )

      assert {:error, :delivery_failed} =
               MessageFacade.deliver_response(
                 caller,
                 target,
                 message,
                 [session_token: token],
                 collab
               )

      assert :counters.get(discard_counter, 1) == 1
    end

    test "security regression: clean auth success projects Pipeline.Response without secrets", %{
      caller: caller,
      target: target
    } do
      message = build_route_free_message(caller, content: "clean-auth")
      token = "proof-clean-#{System.unique_integer([:positive])}"
      discard_counter = :counters.new(1, [])

      clean = %PipelineResponse{
        content: "assistant-clean",
        tool_history: [],
        tool_rounds: 0,
        raw: %{should: "drop"},
        metadata: %{should: "drop"}
      }

      collab =
        auth_collaborators(
          discard_counter: discard_counter,
          reply: {:ok, clean}
        )

      assert {:ok, %PipelineResponse{} = response} =
               MessageFacade.deliver_response(
                 caller,
                 target,
                 message,
                 [session_token: token],
                 collab
               )

      assert response.content == "assistant-clean"
      assert PipelineResponse.content(response) == "assistant-clean"
      assert response.raw == nil
      assert response.metadata == %{}
      assert :counters.get(discard_counter, 1) == 0
      assert_receive {:chat_auth_seen, ^message, ^caller, %DeliveryReceipt{}, opts}
      assert opts[:agent_id] == target
      refute Keyword.has_key?(opts, :session_token)
    end

    test "security regression: composite map keys cannot smuggle proof or bearer", %{
      caller: caller,
      target: target
    } do
      message = build_route_free_message(caller)
      token = "proof-key-#{System.unique_integer([:positive])}"
      discard_counter = :counters.new(1, [])

      issue = fn _c, _r, _a, _o ->
        raw = :crypto.strong_rand_bytes(32)
        assert {:ok, receipt} = DeliveryReceipt.new(token: raw)
        send(self(), {:issued_bearer, raw})
        {:ok, receipt}
      end

      # Proof smuggled in a tuple key; bearer smuggled in a list key.
      on_chat = fn _m, _s, receipt, _o ->
        assert {:ok, bearer} = DeliveryReceipt.bearer_token(receipt)

        {:ok,
         %PipelineResponse{
           content: "ok",
           tool_history: [],
           tool_rounds: 0,
           usage: %{{:meta, token} => "x", [bearer] => "y"}
         }}
      end

      collab =
        auth_collaborators(
          discard_counter: discard_counter,
          issue_receipt: issue,
          chat_response_authenticated: on_chat
        )

      assert {:error, :delivery_failed} =
               MessageFacade.deliver_response(
                 caller,
                 target,
                 message,
                 [session_token: token],
                 collab
               )

      assert :counters.get(discard_counter, 1) == 1
      assert_receive {:discard_seen, _}
      assert_receive {:issued_bearer, bearer}
      assert_no_secret_leak({:error, :delivery_failed}, [token, bearer])
    end
  end

  # ---------------------------------------------------------------------------
  # B. Security regression — real deny before delivery
  # ---------------------------------------------------------------------------

  describe "security regression: real capability deny before delivery" do
    test "security regression: missing capability denies and never delivers", %{
      caller: caller,
      target: target
    } do
      register_capture_host(target)
      message = build_message(caller)

      assert {:error, :unauthorized} = Arbor.Agent.send_message(caller, target, message)
      refute_receive {:query_seen, _, _}, 50
    end

    test "security regression: capability scoped to another agent denies before delivery", %{
      caller: caller,
      target: target,
      other: other
    } do
      track_grant!(caller, "arbor://chat/agent/#{other}")
      register_capture_host(target)
      message = build_message(caller)

      assert {:error, :unauthorized} = Arbor.Agent.send_message(caller, target, message)
      refute_receive {:query_seen, _, _}, 50
    end
  end

  # ---------------------------------------------------------------------------
  # C. Security regression — synthetic authorize fault classes
  # ---------------------------------------------------------------------------

  describe "security regression: authorize fault classes fail closed" do
    test "security regression: pending, malformed, raise, throw, exit, unavailable never deliver",
         %{
           caller: caller,
           target: target
         } do
      message = build_message(caller)
      chat = flunk_chat_fun()

      faults = [
        fn _c, _r, _a, _o -> {:ok, :pending_approval, "prop_1"} end,
        fn _c, _r, _a, _o -> :ok end,
        fn _c, _r, _a, _o -> {:ok, :weird} end,
        fn _c, _r, _a, _o -> :authorized end,
        fn _c, _r, _a, _o -> raise "auth boom" end,
        fn _c, _r, _a, _o -> throw(:auth_throw) end,
        fn _c, _r, _a, _o -> exit(:auth_exit) end,
        fn _c, _r, _a, _o -> exit({:noproc, {GenServer, :call, [:missing, :x]}}) end
      ]

      for authorize <- faults do
        assert {:error, :unauthorized} =
                 MessageFacade.deliver(caller, target, message, [], authorize, chat)
      end
    end
  end

  # ---------------------------------------------------------------------------
  # D. Validation before effects
  # ---------------------------------------------------------------------------

  describe "input and option validation before effects" do
    test "rejects invalid ids, sender, engagement, content, and opts before authorize/delivery",
         %{
           caller: caller,
           target: target
         } do
      {auth_c, chat_c, authorize, chat} = counting_funs()
      good = build_message(caller)
      oversize_id = "agent_" <> String.duplicate("a", 252)

      cases = [
        {"not_a_principal", target, good, [], :invalid_caller_id},
        {caller, "not_a_principal", good, [], :invalid_agent_id},
        {"agent_", target, good, [], :invalid_caller_id},
        {caller, "agent_bad/segment", good, [], :invalid_agent_id},
        {caller, "agent_bad?x", good, [], :invalid_agent_id},
        {caller, "agent_bad#frag", good, [], :invalid_agent_id},
        {caller, "agent_bad@host", good, [], :invalid_agent_id},
        {"human_ has space", target, good, [], :invalid_caller_id},
        {caller, "agent_ctrl\n", good, [], :invalid_agent_id},
        {caller, "agent_foo%2Fbar", good, [], :invalid_agent_id},
        {caller, "agent_foo%3Fbar", good, [], :invalid_agent_id},
        {caller, "agent_föo", good, [], :invalid_agent_id},
        {caller, "agent_foo🚀", good, [], :invalid_agent_id},
        {caller, "agent_foo\\bar", good, [], :invalid_agent_id},
        {caller, "agent_foo bar", good, [], :invalid_agent_id},
        {caller, "agent_foo\tbar", good, [], :invalid_agent_id},
        {caller, oversize_id, good, [], :invalid_agent_id},
        {caller, target, build_message(caller, sender_id: "human_other"), [], :invalid_sender},
        {caller, target, %{good | engagement_id: nil}, [], :invalid_engagement_id},
        {caller, target, %{good | engagement_id: "   "}, [], :invalid_engagement_id},
        {caller, target, %{good | engagement_id: <<0, "x">>}, [], :invalid_engagement_id},
        {caller, target, %{good | content: ""}, [], :invalid_content},
        {caller, target, %{good | content: "   "}, [], :invalid_content},
        {caller, target, %{good | content: String.duplicate("a", 32_769)}, [], :invalid_content},
        {caller, target, "not a struct", [], :invalid_message},
        {caller, target, good, [timeout: 0], :invalid_timeout},
        # One millisecond above MessageFacade's @max_timeout_ms. If that ceiling
        # moves, this must move with it — the case is testing the boundary, not
        # the number.
        # One millisecond past @max_timeout_ms — the facade REJECTS an
        # over-ceiling timeout rather than clamping it.
        {caller, target, good, [timeout: 300_001], :invalid_timeout},
        {caller, target, good, [timeout: -1], :invalid_timeout},
        {caller, target, good, [timeout: "fast"], :invalid_timeout},
        {caller, target, good, [unknown: true], :invalid_opts},
        {caller, target, good, [timeout: 1000, timeout: 2000], :invalid_opts},
        {caller, target, good, [session_token: nil], :invalid_opts},
        {caller, target, good, [session_token: ""], :invalid_opts},
        {caller, target, good, [session_token: :atom], :invalid_opts},
        {caller, target, good, [session_token: String.duplicate("x", 4097)], :invalid_opts},
        {caller, target, good, [session_token: "a", session_token: "b"], :invalid_opts},
        {caller, target, good, %{timeout: 1000}, :invalid_opts},
        {caller, target, good, :timeout, :invalid_opts},
        {caller, target, good, [{:timeout, 1000} | :not_a_list], :invalid_opts},
        {caller, target, good, [:timeout], :invalid_opts}
      ]

      for {c, t, msg, opts, expected} <- cases do
        :counters.put(auth_c, 1, 0)
        :counters.put(chat_c, 1, 0)

        assert {:error, ^expected} = MessageFacade.deliver(c, t, msg, opts, authorize, chat)
        assert :counters.get(auth_c, 1) == 0
        assert :counters.get(chat_c, 1) == 0
      end
    end
  end

  # ---------------------------------------------------------------------------
  # E. Manager failure normalize
  # ---------------------------------------------------------------------------

  describe "Manager failure normalization" do
    test "errors, malformed success, raise, throw, exit become :delivery_failed without leakage",
         %{
           caller: caller,
           target: target
         } do
      message = build_message(caller, content: "secret-content-xyz", engagement_id: "eng_secret")
      authorize = fn _c, _r, _a, _o -> {:ok, :authorized} end

      chats = [
        fn _m, _s, _o -> {:error, :agent_not_found} end,
        fn _m, _s, _o -> {:ok, %{text: "x"}} end,
        fn _m, _s, _o -> :ok end,
        fn _m, _s, _o -> raise "manager boom secret-content-xyz" end,
        fn _m, _s, _o -> throw({:boom, "eng_secret"}) end,
        fn _m, _s, _o -> exit({:killed, "secret-content-xyz"}) end
      ]

      for chat <- chats do
        assert {:error, :delivery_failed} =
                 MessageFacade.deliver(caller, target, message, [], authorize, chat)
      end
    end

    test "valid binary reply including empty string is returned unchanged", %{
      caller: caller,
      target: target
    } do
      message = build_message(caller)
      authorize = fn _c, _r, _a, _o -> {:ok, :authorized} end

      assert {:ok, ""} =
               MessageFacade.deliver(caller, target, message, [], authorize, fn _m, _s, _o ->
                 {:ok, ""}
               end)

      chat = fn msg, sender, opts ->
        assert msg == message
        assert sender == caller
        assert opts[:agent_id] == target
        assert opts[:timeout] == 100
        refute Keyword.has_key?(opts, :session_token)
        {:ok, "ok"}
      end

      assert {:ok, "ok"} =
               MessageFacade.deliver(caller, target, message, [timeout: 100], authorize, chat)
    end
  end

  # ---------------------------------------------------------------------------
  # F. Absent-token compatibility (ordinary authorize path)
  # ---------------------------------------------------------------------------

  describe "security regression: absent-token ordinary path compatibility" do
    test "security regression: absent session_token forwards empty auth opts", %{
      caller: caller,
      target: target
    } do
      message = build_message(caller)

      authorize = fn _c, _r, _a, auth_opts ->
        assert auth_opts == []
        {:ok, :authorized}
      end

      chat = fn _m, _s, opts ->
        refute Keyword.has_key?(opts, :session_token)
        {:ok, "ok"}
      end

      assert {:ok, "ok"} = MessageFacade.deliver(caller, target, message, [], authorize, chat)
    end

    test "security regression: present token never calls ordinary authorize/chat", %{
      caller: caller,
      target: target
    } do
      message = build_route_free_message(caller)
      token = "tok-#{System.unique_integer([:positive])}"

      authorize = fn _c, _r, _a, _o -> flunk("authorize must not run on auth branch") end
      chat = fn _m, _s, _o -> flunk("chat must not run on auth branch") end

      # deliver/6 with token present routes to issue path; default issue fails closed
      assert {:error, :unauthorized} =
               MessageFacade.deliver(
                 caller,
                 target,
                 message,
                 [session_token: token],
                 authorize,
                 chat
               )
    end

    @tag voice_id: "VOICE-17"
    test "security regression: agent caller without token uses authorize+Manager, no auth Session" do
      n = System.unique_integer([:positive])
      # Agent principal id shape — ordinary path only (issue is human-only).
      caller = "agent_msgfacade_agentcaller_#{n}"
      target = "agent_msgfacade_agenttarget_#{n}"

      track_grant!(caller, "arbor://chat/agent/#{target}")
      register_capture_host(target, self(), "agent-reply")

      message =
        build_message(caller,
          content: "agent-to-agent",
          engagement_id: "engagement_agent_#{n}"
        )

      assert {:ok, "agent-reply"} =
               Arbor.Agent.send_message(caller, target, message, timeout: 3_000)

      assert_receive {:query_seen, %UserMessage{} = seen, opts}
      assert seen == message
      refute Keyword.has_key?(opts, :session_token)
      refute_receive {:auth_session_call, _, _}, 50
    end
  end

  # ---------------------------------------------------------------------------
  # G. Public fixed collaborators / exports
  # ---------------------------------------------------------------------------

  describe "public facade uses fixed collaborators" do
    test "send_message and send_message_response are exported" do
      exports = Arbor.Agent.__info__(:functions)
      assert {:send_message, 3} in exports
      assert {:send_message, 4} in exports
      assert {:send_message_response, 3} in exports
      assert {:send_message_response, 4} in exports
    end
  end
end

defmodule Arbor.Agent.MessageFacadeSecurityRegressionTest.SessionBridge do
  @moduledoc false
  # Runtime bridge stand-in: same arity as Orchestrator.Session.send_authenticated_message/4
  # but delegates to GenServer.call so FakeAuthSession (bare process) works.

  def send_authenticated_message(session, message, receipt, timeout_ms)
      when is_integer(timeout_ms) and timeout_ms > 0 do
    GenServer.call(
      session,
      {:send_authenticated_message, message, receipt},
      timeout_ms
    )
  end

  def send_authenticated_message(_session, _message, _receipt, _timeout_ms),
    do: {:error, :invalid_authenticated_message_request}

  # Conversation commands use the production Session arity. The fake session
  # receives the same tuple Orchestrator.Session sends.
  def send_conversation_command(session, message, receipt, binding, timeout_ms)
      when is_map(binding) and is_integer(timeout_ms) and timeout_ms > 0 do
    GenServer.call(
      session,
      {:send_conversation_command, message, receipt, binding},
      timeout_ms
    )
  end

  def send_conversation_command(_session, _message, _receipt, _binding, _timeout_ms),
    do: {:error, :unauthenticated}

  def consult_authenticated(session, message, receipt, parent, timeout) do
    GenServer.call(session, {:consult_authenticated, message, receipt, parent}, timeout)
  end
end
