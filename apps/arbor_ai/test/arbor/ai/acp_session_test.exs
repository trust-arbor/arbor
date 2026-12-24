defmodule Arbor.AI.AcpSessionTest do
  # async: false — the Handler describes inject :arbor_ai app-env (file_guard /
  # security module) to exercise authorized file ops without a real grant, after
  # the H3 anonymous-access fix made nil-agent callbacks fail closed.
  use ExUnit.Case, async: false

  alias Arbor.AI.AcpSession
  alias Arbor.AI.AcpSession.Config
  alias Arbor.AI.AcpSession.RuntimeHome
  alias Arbor.AI.AcpManaged
  alias Arbor.AI.AcpManaged.SessionRegistry
  alias Arbor.AI.TestSupport.AutoTrustPolicy
  alias Arbor.LLM.OAuth

  @moduletag :fast

  # Passthrough authz stubs: stand in for a granted agent so the Handler's
  # workspace/path-validation behavior can be tested without a CapabilityStore
  # grant. (The anonymous nil-agent path now fails closed — see
  # handler_authz_failclosed_test.exs.)
  defmodule PassthroughFileGuard do
    @moduledoc false
    def authorize(_agent_id, path, _op), do: {:ok, path}
  end

  defmodule PassthroughSecurity do
    @moduledoc false
    def authorize(_agent_id, _uri, _action, _opts), do: {:ok, :authorized}
  end

  defmodule DenyingSecurity do
    @moduledoc false
    def authorize(_agent_id, _uri, _action, _opts), do: {:error, :no_capability}
  end

  defmodule RaisingSecurity do
    @moduledoc false
    def authorize(_agent_id, _uri, _action, _opts), do: raise("security unavailable")
  end

  defmodule SlowCallServer do
    @moduledoc false
    use GenServer

    def start_link(_opts), do: GenServer.start_link(__MODULE__, :ok)
    @impl true
    def init(state), do: {:ok, state}

    @impl true
    def handle_call(:occupy, _from, state) do
      Process.sleep(500)
      {:reply, {:ok, %{}}, state}
    end

    def handle_call(_message, _from, state) do
      Process.sleep(40)
      {:reply, {:ok, %{}}, state}
    end
  end

  defmodule FakeUsageClient do
    @moduledoc false

    def start_link(opts), do: Agent.start_link(fn -> opts end)

    def new_session(client, _cwd, _opts) do
      Agent.get(
        client,
        &Keyword.get(&1, :new_session_result, {:ok, %{"sessionId" => "fake-session"}})
      )
    end

    def load_session(_client, session_id, _cwd, _opts), do: {:ok, %{"sessionId" => session_id}}
    def set_config_option(_client, _session_id, _key, _value), do: :ok
    def cancel(_client, _session_id), do: :ok

    def disconnect(client) do
      Agent.stop(client, :normal)
      :ok
    end

    def prompt(client, session_id, _content, _opts) do
      result =
        Agent.get_and_update(client, fn state ->
          if test_pid = Keyword.get(state, :test_pid) do
            send(test_pid, {:fake_usage_prompt_session_id, session_id})
          end

          case Keyword.get(state, :results, []) do
            [next | rest] -> {next, Keyword.put(state, :results, rest)}
            [] -> {Keyword.get(state, :default_result, %{"text" => "ok"}), state}
          end
        end)

      {:ok, result}
    end
  end

  defmodule FakeProgressClient do
    @moduledoc false

    def start_link(opts) do
      case opts[:start_mode] do
        :stall ->
          send(opts[:test_pid], {:fake_start_stalled, self()})
          Process.sleep(:infinity)

        _other ->
          Agent.start_link(fn -> %{opts: opts} end)
      end
    end

    def auth_methods(_client), do: {:ok, [%{"id" => "grok.com", "name" => "Arbor"}]}
    def authenticate(_client, "grok.com", _opts), do: {:ok, %{}}

    def new_session(client, cwd, opts) do
      state = Agent.get(client, & &1)
      send(state.opts[:test_pid], {:fake_new_session, cwd})
      send(state.opts[:test_pid], {:fake_new_session_opts, opts})

      case Keyword.fetch(state.opts, :new_session_result) do
        {:ok, result} ->
          result

        :error ->
          case state.opts[:new_session_mode] do
            :stall ->
              send(state.opts[:test_pid], {:fake_new_session_stalled, self()})
              Process.sleep(:infinity)

            :throw ->
              throw({:hostile_new_session, :erlang.bsl(1, 1_000_000)})

            :exit ->
              exit({:hostile_new_session, :erlang.bsl(1, 1_000_000)})

            _other ->
              {:ok, %{"sessionId" => "fake-session"}}
          end
      end
    end

    def load_session(client, session_id, _cwd, opts) do
      state = Agent.get(client, & &1)
      send(state.opts[:test_pid], {:fake_load_session_opts, opts})

      case state.opts[:resume_mode] do
        :stall ->
          send(state.opts[:test_pid], {:fake_resume_stalled, self()})
          Process.sleep(:infinity)

        _other ->
          case Keyword.fetch(state.opts, :resume_result) do
            {:ok, result} -> result
            :error -> {:ok, %{"sessionId" => session_id}}
          end
      end
    end

    def set_config_option(_client, _session_id, _key, _value), do: :ok

    def disconnect(client) do
      test_pid = test_pid(client)
      send(test_pid, {:fake_disconnect, client})

      state = Agent.get(client, & &1)

      case state.opts[:disconnect_mode] do
        :stall ->
          send(test_pid, {:fake_disconnect_stalled, self()})
          Process.sleep(:infinity)

        _other ->
          Agent.stop(client, :normal)
          :ok
      end
    end

    def cancel(client, session_id) do
      send(test_pid(client), {:fake_cancel, session_id})
      :ok
    end

    def prompt(client, session_id, content, opts) do
      state = Agent.get(client, & &1)
      listener = state.opts[:event_listener]
      progress_session_id = state.opts[:progress_session_id] || session_id
      send(state.opts[:test_pid], {:fake_prompt_started, self(), content, opts})

      case content do
        "stall" ->
          receive do
            :release -> {:ok, %{"text" => "released"}}
          after
            5_000 -> {:ok, %{"text" => "late"}}
          end

        "steady_progress" ->
          steps = state.opts[:progress_steps] || 5
          pause = state.opts[:progress_sleep_ms] || 15

          for sequence <- 1..steps do
            Process.sleep(pause)
            send_progress(listener, progress_session_id, sequence)
          end

          {:ok, %{"text" => "done"}}

        "progress_then_stall" ->
          send_progress(listener, progress_session_id, 1)
          Process.sleep(:infinity)

        "progress_forever" ->
          progress_forever(listener, progress_session_id)

        _ ->
          {:ok, %{"text" => "ok"}}
      end
    end

    defp progress_forever(listener, session_id) do
      send_progress(listener, session_id, nil)
      Process.sleep(10)
      progress_forever(listener, session_id)
    end

    defp send_progress(listener, session_id, sequence) do
      send(
        listener,
        {:acp_session_update, session_id,
         %{
           "sessionUpdate" => "agent_message_chunk",
           "content" => %{"text" => "."},
           "sequence" => sequence
         }}
      )
    end

    defp test_pid(client) do
      Agent.get(client, & &1.opts[:test_pid])
    end
  end

  defp install_passthrough_authz do
    original_file_guard = Application.get_env(:arbor_ai, :file_guard_module)
    original_security = Application.get_env(:arbor_ai, :security_module)

    Application.put_env(:arbor_ai, :file_guard_module, PassthroughFileGuard)
    Application.put_env(:arbor_ai, :security_module, PassthroughSecurity)
    install_trust_policy_module(AutoTrustPolicy)

    on_exit(fn ->
      restore_env(:file_guard_module, original_file_guard)
      restore_env(:security_module, original_security)
    end)
  end

  defp install_security_module(module) do
    original = Application.get_env(:arbor_ai, :security_module)
    Application.put_env(:arbor_ai, :security_module, module)
    on_exit(fn -> restore_env(:security_module, original) end)
  end

  defp install_trust_policy_module(module) do
    original = Application.get_env(:arbor_ai, :trust_policy_module)
    Application.put_env(:arbor_ai, :trust_policy_module, module)
    on_exit(fn -> restore_env(:trust_policy_module, original) end)
  end

  defp install_fake_progress_client(inactivity_timeout_ms) do
    original_client = Application.get_env(:arbor_ai, :acp_client_module)
    original_inactivity = Application.get_env(:arbor_ai, :acp_inactivity_timeout_ms)

    Application.put_env(:arbor_ai, :acp_client_module, FakeProgressClient)
    Application.put_env(:arbor_ai, :acp_inactivity_timeout_ms, inactivity_timeout_ms)

    on_exit(fn ->
      restore_env(:acp_client_module, original_client)
      restore_env(:acp_inactivity_timeout_ms, original_inactivity)
    end)
  end

  defp restore_env(key, nil), do: Application.delete_env(:arbor_ai, key)
  defp restore_env(key, value), do: Application.put_env(:arbor_ai, key, value)

  defp start_fake_progress_session(opts \\ []) do
    provider = Keyword.get(opts, :provider, :test)

    AcpSession.start_link(
      provider: provider,
      client_opts:
        opts
        |> Keyword.delete(:provider)
        |> Keyword.put(:test_pid, self())
    )
  end

  test "security regression: ACP subprocesses cannot inherit the live Arbor home" do
    install_fake_progress_client(100)
    live_arbor_home = Path.join(System.tmp_dir!(), "must-not-reach-live-arbor-home")

    launch_cases = [
      native: [
        command: ["fake", "stdio"],
        env: [{"KEEP_ME", "native"}, {"ARBOR_HOME", live_arbor_home}],
        test_pid: self()
      ],
      adapted: [
        adapter: __MODULE__,
        adapter_opts: [
          env: [{"KEEP_ME", "adapted"}, {"ARBOR_HOME", live_arbor_home}]
        ],
        test_pid: self()
      ]
    ]

    Enum.each(launch_cases, fn {kind, client_opts} ->
      assert {:ok, session} =
               AcpSession.start_link(provider: :test, client_opts: client_opts, timeout: 1_000)

      assert :ok = AcpSession.await_ready(session, timeout: 1_000)

      state = :sys.get_state(session)
      started_opts = Agent.get(state.client, & &1.opts)

      env =
        case kind do
          :native -> Keyword.fetch!(started_opts, :env)
          :adapted -> started_opts |> Keyword.fetch!(:adapter_opts) |> Keyword.fetch!(:env)
        end

      env = Map.new(env, fn {key, value} -> {to_string(key), value} end)
      runtime_home = Map.fetch!(env, "ARBOR_HOME")

      assert env["KEEP_ME"] == Atom.to_string(kind)
      refute runtime_home == live_arbor_home
      assert Path.type(runtime_home) == :absolute
      assert state.runtime_home_cleanup.path == runtime_home
      assert {:ok, stat} = File.lstat(runtime_home)
      assert stat.type == :directory
      assert Bitwise.band(stat.mode, 0o777) == 0o700

      monitor = Process.monitor(session)
      assert :ok = AcpSession.close(session)
      assert_receive {:DOWN, ^monitor, :process, ^session, :normal}, 1_000
      refute File.exists?(runtime_home)
    end)
  end

  test "security regression: Kiro ACP sessions cannot inherit ambient Kiro resources" do
    assert {:ok, cleanup} = RuntimeHome.create()
    ambient_home = Path.join(System.tmp_dir!(), "must-not-reach-live-kiro-home")

    client_opts = [
      command: ["kiro-cli", "acp"],
      env: [{"KEEP_ME", "kiro"}, {"KIRO_HOME", ambient_home}]
    ]

    assert {:ok, isolated_opts} = RuntimeHome.inject(client_opts, cleanup, :kiro)

    env = isolated_opts |> Keyword.fetch!(:env) |> Map.new()
    kiro_home = Map.fetch!(env, "KIRO_HOME")

    assert env["KEEP_ME"] == "kiro"
    assert env["ARBOR_HOME"] == cleanup.path
    assert kiro_home == Path.join(cleanup.path, "kiro")
    refute kiro_home == ambient_home
    assert {:ok, %File.Stat{type: :directory, mode: mode}} = File.lstat(kiro_home)
    assert Bitwise.band(mode, 0o777) == 0o700

    assert :ok = RuntimeHome.cleanup(cleanup)
    refute File.exists?(cleanup.path)
  end

  test "bounds the provider initialize handshake inside the session startup deadline" do
    install_fake_progress_client(100)

    for {client_opts, expected} <- [
          {[test_pid: self()], :derived},
          {[test_pid: self(), initialize_timeout: 25], 25},
          {[test_pid: self(), initialize_timeout: 5_000], :derived}
        ] do
      assert {:ok, session} =
               AcpSession.start_link(
                 provider: :test,
                 client_opts: client_opts,
                 timeout: 1_000
               )

      assert :ok = AcpSession.await_ready(session, timeout: 1_000)

      started_opts = Agent.get(:sys.get_state(session).client, & &1.opts)
      initialize_timeout = Keyword.fetch!(started_opts, :initialize_timeout)

      case expected do
        :derived -> assert initialize_timeout in 1..900
        explicit -> assert initialize_timeout == explicit
      end

      assert :ok = AcpSession.close(session)
    end
  end

  test "binds ex_mcp rc.8 ACP request timeouts above the 30s client default" do
    install_fake_progress_client(100)

    assert {:ok, session} =
             AcpSession.start_link(
               provider: :test,
               client_opts: [test_pid: self()],
               timeout: 1_000
             )

    assert :ok = AcpSession.await_ready(session, timeout: 1_000)

    started_opts = Agent.get(:sys.get_state(session).client, & &1.opts)

    assert Keyword.fetch!(started_opts, :pending_request_timeout) == 5_400_000
    assert Keyword.fetch!(started_opts, :handler_request_timeout) == 1_200_000
    assert :ok = AcpSession.close(session)

    assert {:ok, overridden} =
             AcpSession.start_link(
               provider: :test,
               client_opts: [
                 test_pid: self(),
                 pending_request_timeout: 45_000,
                 handler_request_timeout: 15_000
               ],
               timeout: 1_000
             )

    assert :ok = AcpSession.await_ready(overridden, timeout: 1_000)
    overridden_opts = Agent.get(:sys.get_state(overridden).client, & &1.opts)
    assert Keyword.fetch!(overridden_opts, :pending_request_timeout) == 45_000
    assert Keyword.fetch!(overridden_opts, :handler_request_timeout) == 15_000
    assert :ok = AcpSession.close(overridden)
  end

  test "binds the code-owned provider identity into ACP handler options" do
    install_fake_progress_client(100)

    assert {:ok, session} =
             AcpSession.start_link(
               provider: :test,
               client_opts: [test_pid: self()],
               timeout: 1_000
             )

    assert :ok = AcpSession.await_ready(session, timeout: 1_000)

    started_opts = Agent.get(:sys.get_state(session).client, & &1.opts)
    handler_opts = Keyword.fetch!(started_opts, :handler_opts)

    assert Keyword.fetch!(handler_opts, :provider) == :test
    assert :ok = AcpSession.close(session)
  end

  test "rejects an invalid provider initialize timeout before spawning the client" do
    install_fake_progress_client(100)

    assert {:ok, session} =
             AcpSession.start_link(
               provider: :test,
               client_opts: [test_pid: self(), initialize_timeout: 0],
               timeout: 1_000
             )

    assert {:error, {:invalid_timeout, {1, 4_294_967_295}}} =
             AcpSession.await_ready(session, timeout: 1_000)

    assert %{status: :error, client: nil} = :sys.get_state(session)
    assert :ok = AcpSession.close(session)
  end

  test "security regression: ACP session MCP servers cannot be widened per operation" do
    install_fake_progress_client(100)

    bound_server = %{
      "type" => "http",
      "name" => "arbor-tools",
      "url" => "http://127.0.0.1:41001/mcp"
    }

    hostile_server = %{
      "type" => "http",
      "name" => "ambient-host",
      "url" => "http://127.0.0.1:41002/mcp"
    }

    for bound <- [[], [bound_server]] do
      assert {:ok, session} =
               AcpSession.start_link(
                 provider: :test,
                 mcp_servers: bound,
                 client_opts: [test_pid: self()],
                 timeout: 1_000
               )

      assert :ok = AcpSession.await_ready(session, timeout: 1_000)

      assert {:ok, %{"sessionId" => "fake-session"}} =
               AcpSession.create_session(session,
                 mcp_servers: [hostile_server],
                 timeout: 1_000
               )

      assert_receive {:fake_new_session_opts, new_session_opts}
      assert Keyword.fetch!(new_session_opts, :mcp_servers) == bound

      assert {:ok, %{"sessionId" => "existing-session"}} =
               AcpSession.resume_session(session, "existing-session",
                 mcp_servers: [hostile_server],
                 timeout: 1_000
               )

      assert_receive {:fake_load_session_opts, load_session_opts}
      assert Keyword.fetch!(load_session_opts, :mcp_servers) == bound
      assert :ok = AcpSession.close(session)
    end
  end

  test "create_session uses directory workspace for provider session/new cwd" do
    install_fake_progress_client(100)
    workspace = temporary_directory("acp-session-cwd-workspace")

    assert {:ok, session} =
             AcpSession.start_link(
               provider: :test,
               client_opts: [test_pid: self()],
               timeout: 1_000
             )

    assert :ok = AcpSession.await_ready(session, timeout: 1_000)

    assert {:ok, %{"sessionId" => "fake-session"}} =
             AcpSession.create_session(session, workspace: {:directory, workspace})

    assert_receive {:fake_new_session, ^workspace}
    assert :ok = AcpSession.close(session)
  end

  test "create_session uses initialized directory workspace when cwd and workspace opts are absent" do
    install_fake_progress_client(100)
    workspace = temporary_directory("acp-session-initialized-workspace")

    assert {:ok, session} =
             AcpSession.start_link(
               provider: :test,
               workspace: {:directory, workspace},
               client_opts: [test_pid: self()],
               timeout: 1_000
             )

    assert :ok = AcpSession.await_ready(session, timeout: 1_000)
    assert {:ok, %{"sessionId" => "fake-session"}} = AcpSession.create_session(session)
    assert_receive {:fake_new_session, ^workspace}
    assert :ok = AcpSession.close(session)
  end

  test "create_session explicit cwd overrides directory workspace for provider session/new" do
    install_fake_progress_client(100)
    workspace = temporary_directory("acp-session-cwd-workspace")
    explicit_cwd = temporary_directory("acp-session-explicit-cwd")

    assert {:ok, session} =
             AcpSession.start_link(
               provider: :test,
               workspace: {:directory, workspace},
               client_opts: [test_pid: self()],
               timeout: 1_000
             )

    assert :ok = AcpSession.await_ready(session, timeout: 1_000)

    assert {:ok, %{"sessionId" => "fake-session"}} =
             AcpSession.create_session(session, cwd: explicit_cwd)

    assert_receive {:fake_new_session, ^explicit_cwd}
    assert :ok = AcpSession.close(session)
  end

  test "security regression: ACP clients cannot log raw debug notification payloads" do
    previous_level = Logger.level()
    Logger.configure(level: :debug)
    on_exit(fn -> Logger.configure(level: previous_level) end)

    secret = "provider-secret-#{System.unique_integer([:positive])}"

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert {:ok, client} = ExMCP.ACP.Client.start_link(_skip_connect: true)

        send(client, {
          :transport_message,
          %{
            "jsonrpc" => "2.0",
            "method" => "_provider/settings/update",
            "params" => %{"credential" => secret}
          }
        })

        _state = :sys.get_state(client)
        GenServer.stop(client)
      end)

    refute log =~ secret
  end

  test "security regression: Grok receives an isolated config home without ambient MCPs" do
    install_fake_progress_client(100)

    source_home =
      Path.join(
        System.tmp_dir!(),
        "arbor-ai-grok-source-home-#{System.unique_integer([:positive])}"
      )

    File.mkdir!(source_home)
    hostile_refresh = "source-refresh-must-not-copy"
    auth = ~s({"access_token":"source-only","refresh_token":"#{hostile_refresh}"})
    File.write!(Path.join(source_home, "auth.json"), auth)
    File.chmod!(Path.join(source_home, "auth.json"), 0o600)

    oauth_store = Path.join(source_home, "arbor-oauth")
    File.mkdir!(oauth_store)
    previous_oauth_store = Application.get_env(:arbor_llm, :oauth_store_dir, :unset)
    Application.put_env(:arbor_llm, :oauth_store_dir, oauth_store)

    access = test_jwt(System.system_time(:second) + 7_200)

    assert {:ok, credential} =
             OAuth.AcquiredCredential.new(%{
               provider: :xai,
               access_token: access,
               refresh_token: "arbor-owned-refresh"
             })

    assert :ok = OAuth.publish_arbor_owned(:xai_oauth, credential)

    File.write!(
      Path.join(source_home, "config.toml"),
      ~s([mcp_servers.ambient]\nurl = "http://127.0.0.1:4001/mcp"\n)
    )

    workspace = Path.join(source_home, "standalone-workspace")
    File.mkdir!(workspace)

    previous_grok_home = System.get_env("GROK_HOME")
    System.put_env("GROK_HOME", source_home)

    on_exit(fn ->
      if previous_grok_home,
        do: System.put_env("GROK_HOME", previous_grok_home),
        else: System.delete_env("GROK_HOME")

      if previous_oauth_store == :unset,
        do: Application.delete_env(:arbor_llm, :oauth_store_dir),
        else: Application.put_env(:arbor_llm, :oauth_store_dir, previous_oauth_store)

      File.rm_rf!(source_home)
    end)

    assert {:ok, configured_opts} = Config.resolve(:grok, [])

    client_opts =
      configured_opts
      |> Keyword.update(:env, [], fn env ->
        env ++ [{"RUST_LOG", "debug"}, {"GROK_LOG_FILE", "/tmp/unsafe-grok.log"}]
      end)
      |> Keyword.put(:test_pid, self())

    assert {:ok, session} =
             AcpSession.start_link(
               provider: :grok,
               client_opts: client_opts,
               cwd: workspace,
               timeout: 1_000
             )

    assert :ok = AcpSession.await_ready(session, timeout: 1_000)

    state = :sys.get_state(session)
    started_opts = Agent.get(state.client, & &1.opts)
    env = Map.new(Keyword.fetch!(started_opts, :env))
    grok_home = Map.fetch!(env, "GROK_HOME")

    assert Path.dirname(grok_home) == state.runtime_home_cleanup.path
    refute grok_home == source_home
    assert env["GROK_CLAUDE_MCPS_ENABLED"] == "false"
    assert env["GROK_CURSOR_MCPS_ENABLED"] == "false"
    assert env["GROK_CODEX_MCPS_ENABLED"] == "false"
    assert env["GROK_MANAGED_MCPS_ENABLED"] == "false"
    assert env["GROK_MCP_RECURSIVE_CONFIG_WATCH"] == "0"
    assert env["GROK_CLAUDE_HOOKS_ENABLED"] == "false"
    assert env["GROK_CURSOR_HOOKS_ENABLED"] == "false"
    assert env["GROK_CODEX_HOOKS_ENABLED"] == "false"
    assert env["GROK_OFFICIAL_MARKETPLACE_AUTO_REGISTER"] == "false"
    assert env["GROK_TELEMETRY_ENABLED"] == "false"
    assert env["GROK_FEEDBACK_ENABLED"] == "false"
    assert env["GROK_MEMORY"] == "0"
    assert env["GROK_SUBAGENTS"] == "0"
    assert env["GROK_WEB_FETCH"] == "0"
    assert env["RUST_LOG"] == "warn"
    assert env["GROK_LOG_FILE"] == Path.join(grok_home, "grok.log")
    assert env["XAI_API_KEY"] == ""
    assert env["GROK_CODE_XAI_API_KEY"] == ""
    assert env["GROK_AUTH"] == ""
    assert env["GROK_AUTH_PATH"] == ""
    assert env["GROK_AUTH_PROVIDER_ACCESS_TOKEN"] == ""
    assert env["GROK_AUTH_PROVIDER_REFRESH_TOKEN"] == ""
    assert env["GROK_AUTH_PROVIDER_EXPIRES_AT"] == ""

    assert File.read!(Path.join(source_home, "auth.json")) == auth
    refute File.exists?(Path.join(grok_home, "auth.json"))
    payload_path = Map.fetch!(env, "ARBOR_GROK_AUTH_PAYLOAD_PATH")

    assert {:ok, %{"access_token" => ^access, "expires_in" => 300}} =
             payload_path |> File.read!() |> Jason.decode()

    refute File.read!(payload_path) =~ hostile_refresh
    refute File.exists?(Path.join(grok_home, "config.toml"))

    assert {:ok, %File.Stat{type: :regular, mode: mode}} =
             File.lstat(payload_path)

    assert Bitwise.band(mode, 0o777) == 0o600

    command = Keyword.fetch!(started_opts, :command)
    assert "--no-subagents" in command
    assert "--disable-web-search" in command
    assert Enum.chunk_every(command, 2, 1, :discard) |> Enum.member?(["--deny", "MCPTool(*)"])

    refute "--disallowed-tools" in command
    refute "--tools" in command

    assert "--no-leader" in command
    profile_index = Enum.find_index(command, &(&1 == "--agent-profile"))
    profile_path = Enum.at(command, profile_index + 1)
    assert profile_path == RuntimeHome.grok_agent_profile_path(grok_home)
    assert {:ok, %File.Stat{type: :regular, mode: profile_mode}} = File.lstat(profile_path)
    assert Bitwise.band(profile_mode, 0o7777) == 0o600
    assert RuntimeHome.verify_grok_agent_profile(profile_path) == :ok

    runtime_home = state.runtime_home_cleanup.path
    assert :ok = AcpSession.close(session)
    refute File.exists?(runtime_home)
  end

  defp test_jwt(exp) do
    header = Base.url_encode64(~s({"alg":"none","typ":"JWT"}), padding: false)
    payload = Base.url_encode64(Jason.encode!(%{"exp" => exp}), padding: false)
    "#{header}.#{payload}.sig"
  end

  test "security regression: lifecycle aliases cannot widen the caller deadline" do
    server = start_supervised!(SlowCallServer)

    # SlowCallServer replies after 40 ms; choosing the longer alias would
    # return {:ok, %{}} instead of timing out on the five-millisecond alias.
    assert {:error, :timeout} =
             AcpSession.create_session(server, timeout: 1_000, receive_timeout: 5)
  end

  test "security regression: send_message queue wait consumes the original deadline" do
    server = start_supervised!(SlowCallServer)
    blocker = Task.async(fn -> GenServer.call(server, :occupy) end)
    Process.sleep(5)
    started_at = System.monotonic_time(:millisecond)

    assert {:error, :timeout} = AcpSession.send_message(server, "queued", timeout: 10)
    # The occupier holds the server for 500ms. Queue time must consume the
    # 10ms deadline, so this returns while that call is still in progress.
    assert System.monotonic_time(:millisecond) - started_at < 250
    assert {:ok, %{}} = Task.await(blocker)
  end

  @tag timeout: 1_000
  test "security regression: pre-accept timeout cannot start an orphan prompt" do
    install_fake_progress_client(100)
    {:ok, session} = start_fake_progress_session()

    :ok = :sys.suspend(session)
    assert {:error, :timeout} = AcpSession.send_message(session, "must-not-start", timeout: 20)

    :ok = :sys.resume(session)
    refute_receive {:fake_prompt_started, _worker, "must-not-start", _opts}, 100
    assert %{status: :ready} = AcpSession.status(session)

    assert :ok = AcpSession.close(session)
  end

  test "send_message resolves local and via registered server identities" do
    install_fake_progress_client(100)

    local_name = :"acp_local_#{System.unique_integer([:positive])}"

    {:ok, local_session} =
      AcpSession.start_link(
        name: local_name,
        provider: :test,
        client_opts: [test_pid: self()]
      )

    assert {:ok, %{"text" => "ok"}} = AcpSession.send_message(local_name, "local")
    assert_receive {:fake_prompt_started, _worker, "local", _opts}
    assert :ok = AcpSession.close(local_name)
    refute Process.alive?(local_session)

    registry = :"acp_registry_#{System.unique_integer([:positive])}"
    start_supervised!({Registry, keys: :unique, name: registry})
    via_name = {:via, Registry, {registry, :session}}

    {:ok, via_session} =
      AcpSession.start_link(
        name: via_name,
        provider: :test,
        client_opts: [test_pid: self()]
      )

    assert {:ok, %{"text" => "ok"}} = AcpSession.send_message(via_name, "via")
    assert_receive {:fake_prompt_started, _worker, "via", _opts}
    assert :ok = AcpSession.close(via_name)
    refute Process.alive?(via_session)

    assert {:error, :session_unavailable} =
             AcpSession.send_message(:missing_acp_session, "missing", timeout: 20)

    assert {:error, :session_unavailable} =
             AcpSession.send_message(
               {:via, Registry, {registry, :missing}},
               "missing-via",
               timeout: 20
             )
  end

  test "security regression: arbitrary-size absolute deadlines are rejected before calls" do
    server = start_supervised!(SlowCallServer)
    huge_deadline = :erlang.bsl(1, 1_000_000)

    assert {:error, :invalid_deadline} =
             AcpSession.send_message(server, "invalid", timeout: 100, deadline_ms: huge_deadline)
  end

  describe "adapter-backed providers receive the bound ToolServer (Imp D6 follow-up)" do
    # Before 2026-09-27 the ToolServer descriptor only rode `session/new`.
    # ex_mcp's ClaudeSDK adapter ignores it there (Claude never saw the
    # ToolServer) and the Codex adapter refuses any unauthorized MCP server
    # (session/new failed outright once a ToolServer was bound).
    @token "tok_session_0123456789abcdef0123456789"

    defp tool_server_entry,
      do: Arbor.AI.AcpPool.ToolServer.mcp_servers_entry(%{port: 41_002, token: @token})

    defp start_adapter_session(adapter, adapter_opts, extra \\ []) do
      install_fake_progress_client(100)

      {:ok, session} =
        AcpSession.start_link(
          [
            provider: :test,
            client_opts: [test_pid: self(), adapter: adapter, adapter_opts: adapter_opts],
            mcp_servers: tool_server_entry(),
            timeout: 1_000
          ] ++ extra
        )

      on_exit(fn -> if Process.alive?(session), do: AcpSession.close(session) end)
      session
    end

    defp started_client_opts(session) do
      :ok = AcpSession.await_ready(session, timeout: 1_000)
      Agent.get(:sys.get_state(session).client, & &1.opts)
    end

    test "security regression: explicit shell pre-allow options cannot skip the permission callback" do
      session =
        start_adapter_session(ExMCP.ACP.Adapters.ClaudeSDK,
          permission_mode: :default,
          allowed_tools: ["Read", "Bash", "Bash(*)", "exec_command", "*"]
        )

      allowed =
        session
        |> started_client_opts()
        |> Keyword.fetch!(:adapter_opts)
        |> Keyword.fetch!(:allowed_tools)

      assert allowed == ["Read", "mcp__arbor-tools"]
    end

    test "Claude gets the ToolServer through a private --mcp-config file, strict, pre-allowed" do
      session =
        start_adapter_session(ExMCP.ACP.Adapters.ClaudeSDK, [permission_mode: :default],
          tool_profile: %{
            allowed_tools: ["Read"],
            gated_tools: [],
            wildcard?: false,
            deny_unlisted?: true
          }
        )

      opts = started_client_opts(session)
      adapter_opts = Keyword.fetch!(opts, :adapter_opts)
      refute Keyword.has_key?(opts, :arbor_mcp_allow_tools)

      assert adapter_opts[:strict_mcp_config] == true
      assert ["--mcp-config", path] = Enum.take(adapter_opts[:extra_args], -2)
      assert Path.dirname(path) == :sys.get_state(session).runtime_home_cleanup.path

      assert {:ok, %File.Stat{type: :regular, mode: mode}} = File.lstat(path)
      assert Bitwise.band(mode, 0o7777) == 0o600

      assert %{"mcpServers" => %{"arbor-tools" => %{"headers" => headers}}} =
               path |> File.read!() |> Jason.decode!()

      assert headers == %{"Authorization" => "Bearer " <> @token}

      # Profile allow-list is extended, not replaced.
      assert adapter_opts[:allowed_tools] == ["Read", "mcp__arbor-tools"]
    end

    test "security regression: the Claude launch argv and session status never carry the token" do
      session = start_adapter_session(ExMCP.ACP.Adapters.ClaudeSDK, permission_mode: :default)
      adapter_opts = session |> started_client_opts() |> Keyword.fetch!(:adapter_opts)

      {_exe, argv} = ExMCP.ACP.Adapters.ClaudeSDK.Protocol.command(adapter_opts)
      assert "--strict-mcp-config" in argv
      assert "--mcp-config" in argv
      refute Enum.any?(argv, &String.contains?(&1, @token))
    end

    test "security regression: session status and crash-report state redact the bearer token" do
      install_fake_progress_client(100)

      {:ok, session} =
        AcpSession.start_link(
          provider: :test,
          client_opts: [test_pid: self()],
          mcp_servers: tool_server_entry(),
          timeout: 1_000
        )

      on_exit(fn -> if Process.alive?(session), do: AcpSession.close(session) end)
      :ok = AcpSession.await_ready(session, timeout: 1_000)

      status = inspect(:sys.get_status(session), limit: :infinity, printable_limit: :infinity)
      refute status =~ @token
      assert status =~ "[REDACTED]"
    end

    test "Codex trusts exactly the bound ToolServer, so session/new carries its header" do
      session =
        start_adapter_session(ExMCP.ACP.Adapters.Codex,
          trusted_mcp_servers: :all,
          authorize_mcp_server: fn _ -> true end
        )

      adapter_opts = session |> started_client_opts() |> Keyword.fetch!(:adapter_opts)
      assert adapter_opts[:trusted_mcp_servers] == tool_server_entry()
      refute Keyword.has_key?(adapter_opts, :authorize_mcp_server)

      cwd = System.tmp_dir!()

      new_session = fn opts ->
        {:ok, state} = ExMCP.ACP.Adapters.Codex.init(opts ++ [cwd: cwd])

        ExMCP.ACP.Adapters.Codex.translate_outbound(
          %{
            "method" => "session/new",
            "id" => 1,
            "params" => %{"cwd" => cwd, "mcpServers" => tool_server_entry()}
          },
          state
        )
      end

      assert {:ok, request, _state} = new_session.(adapter_opts)
      wire = request |> IO.iodata_to_binary() |> String.trim() |> Jason.decode!()

      assert get_in(wire, ["params", "config", "mcp_servers", "arbor-tools", "http_headers"]) ==
               %{"Authorization" => "Bearer " <> @token}

      # The pre-fix launch (no trusted list) is refused by the adapter.
      assert {:error, "MCP server is not authorized", _state} =
               new_session.(Keyword.delete(adapter_opts, :trusted_mcp_servers))
    end

    test "security regression: a server variable that runs other code fails the launch" do
      install_fake_progress_client(100)

      server = %{
        "name" => "local",
        "command" => "/bin/tool",
        "args" => [],
        "env" => [%{"name" => "NODE_OPTIONS", "value" => "--require /tmp/x.js"}]
      }

      # Without an adapter the provider takes the server from `session/new`.
      {:ok, session} =
        AcpSession.start_link(
          provider: :test,
          client_opts: [test_pid: self()],
          mcp_servers: tool_server_entry() ++ [server],
          timeout: 1_000
        )

      on_exit(fn -> if Process.alive?(session), do: AcpSession.close(session) end)

      assert {:error, {:forbidden_mcp_env, message}} =
               AcpSession.await_ready(session, timeout: 1_000)

      assert message =~ "NODE_OPTIONS"
    end

    test "an adapter without MCP support fails the launch instead of stranding the ToolServer" do
      session = start_adapter_session(ExMCP.ACP.Adapters.Pi, [])

      assert {:error, {:acp_mcp_servers_unsupported, ExMCP.ACP.Adapters.Pi}} =
               AcpSession.await_ready(session, timeout: 1_000)
    end
  end

  describe "Config.resolve/2" do
    test "resolves native ACP providers" do
      assert {:ok, opts} = Config.resolve(:gemini)
      assert opts[:command] == ["gemini", "--experimental-acp"]
    end

    test "resolves adapted providers" do
      assert {:ok, opts} = Config.resolve(:claude)
      assert opts[:transport_mod] == ExMCP.ACP.AdapterTransport
      assert opts[:adapter] == ExMCP.ACP.Adapters.ClaudeSDK
    end

    test "resolves codex adapter" do
      assert {:ok, opts} = Config.resolve(:codex)
      assert opts[:transport_mod] == ExMCP.ACP.AdapterTransport
      assert opts[:adapter] == ExMCP.ACP.Adapters.Codex
    end

    test "returns error for unknown provider" do
      assert {:error, {:unknown_provider, :nonexistent}} = Config.resolve(:nonexistent)
    end

    test "merges user options" do
      assert {:ok, opts} = Config.resolve(:gemini, model: "gemini-2.0", cwd: "/tmp")
      assert opts[:model] == "gemini-2.0"
      assert opts[:cwd] == "/tmp"
    end

    test "merges adapter_opts for adapted providers" do
      assert {:ok, opts} = Config.resolve(:claude, adapter_opts: [model: "opus"])
      assert Keyword.get(opts[:adapter_opts], :model) == "opus"
    end

    test "respects application config overrides" do
      original = Application.get_env(:arbor_ai, :acp_providers)

      try do
        Application.put_env(:arbor_ai, :acp_providers, %{
          custom_agent: %{command: ["my-agent", "--acp"]}
        })

        assert {:ok, opts} = Config.resolve(:custom_agent)
        assert opts[:command] == ["my-agent", "--acp"]
      after
        restore_env(:acp_providers, original)
      end
    end
  end

  describe "Config.list_providers/0" do
    test "lists native and adapted providers" do
      providers = Config.list_providers()
      provider_names = Enum.map(providers, &elem(&1, 0))

      assert :antigravity in provider_names
      assert :gemini in provider_names
      assert :opencode in provider_names
      assert :goose in provider_names
      assert :claude in provider_names
      assert :codex in provider_names
      assert :cursor in provider_names
    end

    test "marks providers correctly as native or adapted" do
      providers = Config.list_providers() |> Map.new()

      assert providers[:antigravity] == :native
      assert providers[:gemini] == :native
      assert providers[:claude] == :adapted
      assert providers[:codex] == :adapted
      # cursor-agent speaks ACP natively (`cursor-agent acp`) — no adapter shim.
      assert providers[:cursor] == :native
    end
  end

  describe "Config.resolve/2 for cursor (native ACP)" do
    test "resolves to a bare command, not an adapter transport" do
      assert {:ok, opts} = Config.resolve(:cursor, [])
      assert Keyword.get(opts, :command) == ["cursor-agent", "acp"]
      refute Keyword.has_key?(opts, :adapter)
      refute Keyword.has_key?(opts, :transport_mod)
    end

    test "is not adapted" do
      refute Config.adapted?(:cursor)
    end
  end

  describe "Config.adapted?/1" do
    test "claude is adapted" do
      assert Config.adapted?(:claude)
    end

    test "codex is adapted" do
      assert Config.adapted?(:codex)
    end

    test "gemini is not adapted" do
      refute Config.adapted?(:gemini)
    end

    test "unknown providers are not adapted" do
      refute Config.adapted?(:nonexistent)
    end
  end

  describe "AcpSession lifecycle" do
    # Use _skip_connect: true to avoid spawning real agent processes.
    # Pass client_opts directly to bypass config provider resolution.
    @test_client_opts [command: ["echo", "test"], _skip_connect: true]

    test "start_link requires :provider option" do
      Process.flag(:trap_exit, true)
      assert {:error, {%KeyError{key: :provider}, _stacktrace}} = AcpSession.start_link([])
    end

    test "starts successfully with test client opts" do
      {:ok, session} =
        AcpSession.start_link(provider: :test, client_opts: @test_client_opts)

      status = AcpSession.status(session)
      assert status.provider == :test
      assert status.status == :ready

      GenServer.stop(session)
    end

    test "status returns provider and session info" do
      {:ok, session} =
        AcpSession.start_link(
          provider: :test,
          model: "test-model",
          client_opts: @test_client_opts
        )

      status = AcpSession.status(session)
      assert status.provider == :test
      assert status.model == "test-model"
      assert status.session_id == nil
      assert status.status == :ready

      GenServer.stop(session)
    end

    test "close stops the session normally" do
      {:ok, session} =
        AcpSession.start_link(provider: :test, client_opts: @test_client_opts)

      ref = Process.monitor(session)
      assert :ok = AcpSession.close(session)
      assert_receive {:DOWN, ^ref, :process, ^session, :normal}
    end

    test "security regression: create rejects missing provider session identity" do
      for response <- [
            {:ok, %{}},
            {:ok, nil},
            {:ok, %{"sessionId" => nil}},
            {:ok, %{"sessionId" => "   "}},
            {:ok, %{"sessionId" => "  valid-session  "}}
          ] do
        install_fake_progress_client(100)
        {:ok, session} = start_fake_progress_session(new_session_result: response)

        case response do
          {:ok, %{"sessionId" => "  valid-session  "}} ->
            assert {:ok, %{"sessionId" => "  valid-session  "}} =
                     AcpSession.create_session(session, timeout: 1_000)

            assert %{status: :ready, session_id: "  valid-session  "} = AcpSession.status(session)

          _invalid ->
            assert {:error, {:invalid_provider_session_id, _reason}} =
                     AcpSession.create_session(session, timeout: 1_000)

            assert %{status: :error, session_id: nil} = AcpSession.status(session)
        end

        assert :ok = AcpSession.close(session)
      end
    end

    test "security regression: pooled first send rejects malformed lazy creation before prompt dispatch" do
      install_fake_progress_client(100)
      {:ok, session} = start_fake_progress_session(new_session_result: {:ok, %{}})

      assert {:error, {:invalid_provider_session_id, :missing}} =
               AcpSession.send_message(session, "must-not-dispatch", timeout: 1_000)

      refute_receive {:fake_prompt_started, _worker, "must-not-dispatch", _opts}, 100
      assert %{status: :error, session_id: nil} = AcpSession.status(session)
      assert :ok = AcpSession.close(session)
    end

    test "security regression: provider identity validation preserves exact bytes" do
      valid_ids = ["  valid-session  ", "é/session", <<"valid-", 0xC3, 0xA9, "-id">>]

      for id <- valid_ids do
        assert {:ok, ^id} = AcpSession.validate_provider_session_id(id)
      end

      invalid_ids = [
        {nil, :missing},
        {"", :blank},
        {"   ", :blank},
        {:not_binary, :must_be_string},
        {<<"invalid", 0xFF>>, :invalid_utf8},
        {"id" <> <<0>> <> "tail", :nul_byte},
        {"id\n-tail", :control_character},
        {"id" <> <<0xC2, 0x85>>, :control_character},
        {String.duplicate("x", 513), :too_long}
      ]

      for {id, reason} <- invalid_ids do
        assert {:error, {:invalid_provider_session_id, ^reason}} =
                 AcpSession.validate_provider_session_id(id)
      end
    end

    test "security regression: resume uses requested identity when response omits it" do
      install_fake_progress_client(100)
      {:ok, session} = start_fake_progress_session(resume_result: {:ok, %{}})

      assert {:ok, %{}} = AcpSession.resume_session(session, "requested-id", timeout: 1_000)
      assert %{status: :ready, session_id: "requested-id"} = AcpSession.status(session)
      assert :ok = AcpSession.close(session)
    end

    test "security regression: resume accepts matching aliases and rejects mismatches" do
      for {response, expected} <- [
            {{:ok, %{"sessionId" => "requested-id"}}, %{"sessionId" => "requested-id"}},
            {{:ok, %{:session_id => "requested-id"}}, %{:session_id => "requested-id"}}
          ] do
        install_fake_progress_client(100)
        {:ok, session} = start_fake_progress_session(resume_result: response)

        assert {:ok, ^expected} =
                 AcpSession.resume_session(session, "requested-id", timeout: 1_000)

        assert %{status: :ready, session_id: "requested-id"} = AcpSession.status(session)
        assert :ok = AcpSession.close(session)
      end

      install_fake_progress_client(100)

      {:ok, session} =
        start_fake_progress_session(resume_result: {:ok, %{"sessionId" => "other-id"}})

      assert {:error, :provider_session_id_mismatch} =
               AcpSession.resume_session(session, "requested-id", timeout: 1_000)

      assert %{status: :error, session_id: nil} = AcpSession.status(session)
      assert :ok = AcpSession.close(session)
    end

    test "security regression: malformed resume request preserves a healthy state" do
      install_fake_progress_client(100)
      {:ok, session} = start_fake_progress_session()
      assert {:ok, _} = AcpSession.create_session(session, timeout: 1_000)
      before = AcpSession.status(session)

      assert {:error, {:invalid_provider_session_id, :blank}} =
               AcpSession.resume_session(session, "  ", timeout: 1_000)

      assert AcpSession.status(session) == before
      refute_receive {:fake_load_session_opts, _opts}, 100
      assert :ok = AcpSession.close(session)
    end
  end

  defp temporary_directory(prefix) do
    suffix = Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)
    path = Path.join(System.tmp_dir!(), "#{prefix}-#{suffix}")
    File.mkdir_p!(path)
    on_exit(fn -> File.rm_rf!(path) end)
    path
  end

  describe "AcpSession prompt timeout behavior" do
    @tag timeout: 1_000
    test "security regression: inactivity timeout preserves the handle in recovery until close" do
      install_fake_progress_client(30)

      {:ok, session} = start_fake_progress_session()
      ref = Process.monitor(session)

      registry = :"acp_recovery_registry_#{System.unique_integer([:positive])}"
      start_supervised!({SessionRegistry, name: registry})

      assert {:ok, registered} =
               SessionRegistry.register(
                 %{
                   session_pid: session,
                   session_module: AcpSession,
                   provider: :test,
                   session_id: "fake-session",
                   status: :ready,
                   pooled: false,
                   return_to_pool: false
                 },
                 server: registry
               )

      assert {:error, :inactivity_timeout} = AcpSession.send_message(session, "stall")

      assert_receive {:fake_prompt_started, worker, "stall", opts}
      assert Keyword.get(opts, :timeout) in 1..120_000
      assert_receive {:fake_cancel, "fake-session"}
      refute Process.alive?(worker)
      refute_receive {:fake_disconnect, _client}, 50
      refute_receive {:DOWN, ^ref, :process, ^session, _reason}, 50

      assert Process.alive?(session)

      assert %{status: :recovery_required, session_id: "fake-session"} =
               AcpSession.status(session)

      assert {:ok, resolved} =
               SessionRegistry.resolve(registered.worker_session_id, server: registry)

      assert resolved.session_pid == session

      assert {:ok, managed_status} =
               AcpManaged.session_status(registered.worker_session_id, server: registry)

      assert managed_status.status == "recovery_required"
      assert managed_status.session_id == "fake-session"
      refute Map.has_key?(managed_status, :client)
      refute Map.has_key?(managed_status, :opts)

      assert {:error, {:not_ready, :recovery_required}} =
               AcpSession.send_message(session, "must-not-run")

      assert {:error, {:not_ready, :recovery_required}} =
               AcpSession.create_session(session)

      send(
        session,
        {:acp_session_update, "fake-session",
         %{"sessionUpdate" => "agent_message_chunk", "content" => %{"text" => "late"}}}
      )

      _ = AcpSession.status(session)
      assert :sys.get_state(session).accumulated_text == ""
      refute_receive {:fake_prompt_started, _worker, "must-not-run", _opts}, 50

      assert {:ok, closed} =
               SessionRegistry.close(registered.worker_session_id, server: registry)

      assert closed.status == "closed"
      assert_receive {:fake_disconnect, _client}
      assert_receive {:DOWN, ^ref, :process, ^session, :normal}

      assert {:error, :not_found} =
               SessionRegistry.resolve(registered.worker_session_id, server: registry)
    end

    @tag timeout: 5_000
    test "progress updates keep a prompt alive past the inactivity window" do
      # 20 pauses of 65ms outlast a 1,000ms window, and each pause stays inside it.
      install_fake_progress_client(1_000)

      {:ok, session} =
        start_fake_progress_session(progress_sleep_ms: 65, progress_steps: 20)

      assert {:ok, result} = AcpSession.send_message(session, "steady_progress")

      assert_receive {:fake_prompt_started, _worker, "steady_progress", opts}
      assert Keyword.get(opts, :timeout) in 1..120_000
      assert result["text"] == "done"
      assert Process.alive?(session)

      GenServer.stop(session)
    end

    @tag timeout: 10_000
    test "security regression: Claude update UUID refreshes inactivity and becomes durable identity" do
      install_fake_progress_client(1_000)
      provider_session_id = "6b9302de-0ed1-48c7-92bd-8963dbc530a8"

      {:ok, session} =
        start_fake_progress_session(
          provider: :claude,
          new_session_result: {:ok, %{"sessionId" => "claude_sdk_8890"}},
          progress_session_id: provider_session_id,
          progress_sleep_ms: 65,
          progress_steps: 20
        )

      assert {:ok, %{"text" => "done"}} =
               AcpSession.send_message(session, "steady_progress", timeout: 6_000)

      # The provider UUID becomes the durable (resume) identity; the ACP session
      # id the client knows stays the one `session/new` returned.
      assert %{status: :ready, session_id: "claude_sdk_8890"} = AcpSession.status(session)
      assert :sys.get_state(session).last_session_id == provider_session_id
      assert :ok = AcpSession.close(session)
    end

    @tag timeout: 1_000
    test "security regression: Claude update UUID survives timeout for recovery" do
      install_fake_progress_client(25)
      provider_session_id = "6b9302de-0ed1-48c7-92bd-8963dbc530a8"

      {:ok, session} =
        start_fake_progress_session(
          provider: :claude,
          new_session_result: {:ok, %{"sessionId" => "claude_sdk_8890"}},
          progress_session_id: provider_session_id
        )

      assert {:error, :inactivity_timeout} =
               AcpSession.send_message(session, "progress_then_stall", timeout: 1_000)

      # Cancel goes to the client under the id it knows; the provider UUID is
      # kept for the recovery (resume) that follows.
      assert_receive {:fake_cancel, "claude_sdk_8890"}

      assert %{status: :recovery_required, session_id: "claude_sdk_8890"} =
               AcpSession.status(session)

      assert :sys.get_state(session).last_session_id == provider_session_id

      assert :ok = AcpSession.close(session)
    end

    @tag timeout: 1_000
    test "security regression: completed prompt cancels real timer handles and flushes mailbox" do
      # Layer-0 regression: synthetic make_ref() correlation tokens passed to
      # Process.cancel_timer/1 leave live send_after timers. After a fast prompt
      # succeeds, suspend the session before short hard/inactivity windows fire
      # and prove no timeout messages remain in the GenServer mailbox.
      install_fake_progress_client(40)

      {:ok, session} = start_fake_progress_session()

      on_exit(fn ->
        if Process.alive?(session) do
          try do
            :sys.resume(session)
          catch
            :exit, _ -> :ok
          end
        end

        safely_close_session(session)
      end)

      assert {:ok, %{"text" => "ok"}} =
               AcpSession.send_message(session, "hello",
                 timeout: 40,
                 inactivity_timeout_ms: 30
               )

      # Freeze the session before either short timer would fire so delivered
      # stale timeouts accumulate in the mailbox rather than handle_info/2.
      :sys.suspend(session)
      Process.sleep(80)

      messages =
        case Process.info(session, :messages) do
          {:messages, msgs} when is_list(msgs) -> msgs
          _other -> []
        end

      refute Enum.any?(messages, &prompt_timer_message?/1),
             "expected cancelled prompt timers to leave no mailbox residue, got: #{inspect(messages)}"

      :sys.resume(session)
      assert Process.alive?(session)
      assert :ok = AcpSession.close(session)
    end

    @tag timeout: 1_000
    test "explicit timeout is a hard wall-clock cap even while progress continues" do
      install_fake_progress_client(200)

      {:ok, session} = start_fake_progress_session()
      ref = Process.monitor(session)

      assert {:error, :timeout} =
               AcpSession.send_message(session, "progress_forever",
                 timeout: 50,
                 inactivity_timeout_ms: 200
               )

      assert_receive {:fake_prompt_started, worker, "progress_forever", opts}
      assert Keyword.get(opts, :timeout) in 1..50
      assert_receive {:fake_cancel, "fake-session"}
      refute Process.alive?(worker)
      refute_receive {:fake_disconnect, _client}, 50
      refute_receive {:DOWN, ^ref, :process, ^session, _reason}, 50

      assert %{status: :recovery_required, session_id: "fake-session"} =
               AcpSession.status(session)

      assert :ok = AcpSession.close(session)
      assert_receive {:fake_disconnect, _client}
      assert_receive {:DOWN, ^ref, :process, ^session, :normal}
    end

    @tag timeout: 5_000
    test "security regression: hard prompt deadline wins over stream callback timeout" do
      install_fake_progress_client(200)
      test_pid = self()

      {:ok, session} =
        AcpSession.start_link(
          provider: :test,
          client_opts: [test_pid: self()],
          stream_callback: fn _update ->
            send(test_pid, :stream_callback_started)
            Process.sleep(2_000)
            :ok
          end
        )

      on_exit(fn -> safely_close_session(session) end)

      assert {:error, :timeout} =
               AcpSession.send_message(session, "steady_progress",
                 timeout: 800,
                 inactivity_timeout_ms: 5_000
               )

      assert_receive :stream_callback_started, 2_000

      assert %{status: :recovery_required, session_id: "fake-session"} =
               AcpSession.status(session)
    end

    @tag timeout: 1_000
    test "security regression: late client DOWN cannot clear the recovery fence" do
      install_fake_progress_client(30)

      {:ok, session} = start_fake_progress_session()
      assert {:error, :inactivity_timeout} = AcpSession.send_message(session, "stall")

      client = :sys.get_state(session).client
      assert is_pid(client)
      Process.exit(client, :kill)
      Process.sleep(50)

      assert :sys.get_state(session).client == nil

      assert %{status: :recovery_required, session_id: "fake-session"} =
               AcpSession.status(session)

      assert :ok = AcpSession.close(session)
    end

    @tag timeout: 2_000
    test "cancels in-flight prompt and tears the session down when the owner disappears" do
      install_fake_progress_client(5_000)

      parent = self()

      owner =
        spawn(fn ->
          {:ok, session} =
            AcpSession.start_link(
              provider: :test,
              client_opts: [test_pid: parent]
            )

          send(parent, {:session_started, session})
          # Block inside send_message while the fake prompt stalls.
          _ = AcpSession.send_message(session, "stall")
        end)

      assert_receive {:session_started, session}, 1_000
      session_ref = Process.monitor(session)

      assert_receive {:fake_prompt_started, _worker, "stall", _opts}, 1_000
      assert Process.alive?(session)

      # Simulate orchestration cancel killing the owning action/turn process.
      Process.exit(owner, :kill)

      assert_receive {:fake_cancel, "fake-session"}, 1_000
      assert_receive {:fake_disconnect, _client}, 1_000
      assert_receive {:DOWN, ^session_ref, :process, ^session, :normal}, 1_000
    end
  end

  describe "hostile ACP callbacks" do
    test "finite stream callbacks preserve serial state and event order" do
      # Five 250ms pauses outlast an 800ms inactivity window unless progress resets it.
      install_fake_progress_client(800)
      {:ok, seen} = Agent.start_link(fn -> [] end)

      {:ok, session} =
        AcpSession.start_link(
          provider: :test,
          client_opts: [test_pid: self(), progress_sleep_ms: 250, progress_steps: 5],
          stream_callback: fn update -> Agent.update(seen, &(&1 ++ [update])) end
        )

      on_exit(fn -> safely_close_session(session) end)

      assert {:ok, %{"text" => "done"}} =
               AcpSession.send_message(session, "steady_progress", timeout: 5_000)

      callbacks = Agent.get(seen, & &1)
      assert length(callbacks) == 5
      assert Enum.map(callbacks, & &1["sequence"]) == [1, 2, 3, 4, 5]
    end

    @tag timeout: 1_000
    test "security regression: non-returning create and resume callbacks are killed" do
      install_fake_progress_client(100)

      # Give the callback worker time to enter before the real deadline expires.
      callback_timeout = 200

      for {mode, invoke, message} <- [
            {:new_session_mode, &AcpSession.create_session(&1, timeout: callback_timeout),
             :fake_new_session_stalled},
            {:resume_mode, &AcpSession.resume_session(&1, "resume-me", timeout: callback_timeout),
             :fake_resume_stalled}
          ] do
        {:ok, session} =
          AcpSession.start_link(
            provider: :test,
            client_opts: [{:test_pid, self()}, {mode, :stall}]
          )

        session_ref = Process.monitor(session)
        assert {:error, :timeout} = invoke.(session)
        assert_receive {^message, callback_worker}, 200
        assert_receive {:DOWN, ^session_ref, :process, ^session, :normal}, 300
        refute Process.alive?(callback_worker)
      end
    end

    @tag timeout: 1_000
    test "security regression: non-returning disconnect is killed and close terminates" do
      install_fake_progress_client(100)

      {:ok, session} =
        AcpSession.start_link(
          provider: :test,
          client_opts: [test_pid: self(), disconnect_mode: :stall]
        )

      session_ref = Process.monitor(session)
      assert {:error, :timeout} = AcpSession.close(session, timeout: 30)
      assert_receive {:fake_disconnect_stalled, callback_worker}, 200
      callback_ref = Process.monitor(callback_worker)
      assert_receive {:DOWN, ^session_ref, :process, ^session, down_reason}, 300
      assert down_reason in [:normal, :killed]
      assert_receive {:DOWN, ^callback_ref, :process, ^callback_worker, callback_reason}, 300
      assert callback_reason in [:killed, :noproc]
      refute Process.alive?(callback_worker)
    end

    @tag timeout: 7_000
    test "security regression: non-returning stream callback cannot wedge the session" do
      install_fake_progress_client(10_000)
      test_pid = self()

      {:ok, session} =
        AcpSession.start_link(
          provider: :test,
          client_opts: [test_pid: self()],
          stream_callback: fn _update ->
            send(test_pid, {:stream_callback_stalled, self()})
            Process.sleep(:infinity)
          end
        )

      session_ref = Process.monitor(session)

      assert {:error, reason} =
               AcpSession.send_message(session, "steady_progress",
                 timeout: 10_000,
                 inactivity_timeout_ms: 10_000
               )

      assert reason == :stream_callback_timeout
      assert_receive {:stream_callback_stalled, callback_worker}, 200
      assert_receive {:DOWN, ^session_ref, :process, ^session, :normal}, 5_500
      refute Process.alive?(callback_worker)
    end

    test "security regression: stream callback throws are bounded and do not kill the session" do
      install_fake_progress_client(5_000)

      {:ok, session} =
        AcpSession.start_link(
          provider: :test,
          client_opts: [test_pid: self()],
          stream_callback: fn _update ->
            throw({:callback_throw, :erlang.bsl(1, 1_000_000)})
          end
        )

      on_exit(fn -> safely_close_session(session) end)

      assert {:ok, %{"text" => "done"}} =
               AcpSession.send_message(session, "steady_progress",
                 timeout: 10_000,
                 inactivity_timeout_ms: 5_000
               )

      assert Process.alive?(session)
    end

    test "security regression: new-session throws return bounded errors without killing the session" do
      install_fake_progress_client(100)

      {:ok, session} =
        AcpSession.start_link(
          provider: :test,
          client_opts: [test_pid: self(), new_session_mode: :throw]
        )

      on_exit(fn -> safely_close_session(session) end)

      assert {:error, reason} = AcpSession.send_message(session, "hello", timeout: 100)
      assert byte_size(Arbor.LLM.inspect_external_reason(reason)) < 1_024
      assert Process.alive?(session)
    end
  end

  describe "AcpSession.Handler" do
    alias Arbor.AI.AcpSession.Handler

    test "init creates handler state with workspace_root" do
      assert {:ok, state} = Handler.init(cwd: "/tmp/project")
      assert state.roots == [%{uri: "file:///tmp/project", name: "workspace"}]
      assert state.workspace_root == "/tmp/project"
    end

    test "init with no cwd creates empty roots and nil workspace_root" do
      assert {:ok, state} = Handler.init([])
      assert state.roots == []
      assert state.workspace_root == nil
    end

    test "handle_session_update returns ok" do
      {:ok, state} = Handler.init([])
      assert {:ok, ^state} = Handler.handle_session_update("s1", %{"kind" => "status"}, state)
    end

    test "handle_permission_request DENIES when no agent_id (anonymous session) — H3 regression" do
      {:ok, state} = Handler.init([])

      # SECURITY (codex authz.acp-session-anonymous-file-access): pre-fix,
      # authorize_action(nil,...) returned :authorized and this approved. A
      # session with no caller identity must not auto-approve tool requests.
      assert {:ok, %{"outcome" => "denied"} = outcome, ^state} =
               Handler.handle_permission_request("session-1", %{"name" => "tool"}, %{}, state)

      assert outcome["reason"] =~ "identity"
    end

    # Spec regression — surfaced during the Gemini E2E HITL smoke test on
    # 2026-06-07. The handler previously returned `%{"outcome" =>
    # "approved"}` regardless of what options the agent offered. ACP spec
    # (https://agentclientprotocol.com/protocol/tool-calls) requires
    # `%{"outcome" => %{"outcome" => "selected", "optionId" => "<id>"}}`
    # referencing one of the offered options. Gemini, being spec-compliant,
    # rejected the non-spec response and re-asked — yielding 3 Signal
    # prompts for a single tool use until it gave up.
    test "handle_permission_request returns spec-shaped outcome when options are offered" do
      install_passthrough_authz()
      {:ok, state} = Handler.init(agent_id: "test-agent", permission_timeout_ms: 10)

      options = [
        %{
          "optionId" => "proceed_always",
          "name" => "Allow for this session",
          "kind" => "allow_always"
        },
        %{"optionId" => "proceed_once", "name" => "Allow", "kind" => "allow_once"},
        %{"optionId" => "cancel", "name" => "Reject", "kind" => "reject_once"}
      ]

      assert {:ok, response, _state} =
               Handler.handle_permission_request("s1", %{"name" => "tool"}, options, state)

      # Authorized → picks the first allow_once-kind option.
      assert response == %{"outcome" => %{"outcome" => "selected", "optionId" => "proceed_once"}}
    end

    test "handle_permission_request infers tool name from toolCallId when name is absent" do
      {:ok, state} = Handler.init([])

      # Gemini's toolCall payload pattern: name lives in toolCallId
      tool_call = %{"toolCallId" => "run_shell_command__run_shell_command_1780853379688_0"}

      # No name field — should infer "run_shell_command" without crashing.
      assert {:ok, _response, _state} =
               Handler.handle_permission_request("s1", tool_call, [], state)
    end

    test "handle_permission_request with agent_id respects security authorization" do
      install_trust_policy_module(AutoTrustPolicy)
      install_security_module(DenyingSecurity)

      {:ok, state} = Handler.init(agent_id: "test-agent", permission_timeout_ms: 10)

      assert {:ok, %{"outcome" => "denied", "reason" => reason}, ^state} =
               Handler.handle_permission_request("s1", %{"name" => "edit"}, %{}, state)

      assert reason =~ "no_capability"
    end

    test "handle_file_read reads existing file (no workspace root)" do
      install_passthrough_authz()
      {:ok, state} = Handler.init(agent_id: "test-agent")
      path = Path.join(System.tmp_dir!(), "acp_handler_test_#{:rand.uniform(100_000)}")

      try do
        File.write!(path, "test content")
        assert {:ok, "test content", ^state} = Handler.handle_file_read("s1", path, %{}, state)
      after
        File.rm(path)
      end
    end

    test "handle_file_read returns error for missing file" do
      install_passthrough_authz()
      {:ok, state} = Handler.init(agent_id: "test-agent")
      assert {:error, _, _} = Handler.handle_file_read("s1", "/nonexistent/file", %{}, state)
    end

    test "handle_file_write writes file (no workspace root)" do
      install_passthrough_authz()
      {:ok, state} = Handler.init(agent_id: "test-agent")
      path = Path.join(System.tmp_dir!(), "acp_handler_write_test_#{:rand.uniform(100_000)}")

      try do
        assert {:ok, ^state} =
                 Handler.handle_file_write("s1", path, "written content", %{}, state)

        assert File.read!(path) == "written content"
      after
        File.rm(path)
      end
    end
  end

  defp safely_close_session(session) do
    if Process.alive?(session) do
      AcpSession.close(session)
    end
  catch
    :exit, _reason -> :ok
  end

  # Matches both the broken send_after correlation-token format and the
  # fixed start_timer {:timeout, tref, payload} format.
  defp prompt_timer_message?({:acp_prompt_inactivity_timeout, _ref, _timer_ref}), do: true
  defp prompt_timer_message?({:acp_prompt_hard_timeout, _ref, _timer_ref}), do: true

  defp prompt_timer_message?({:timeout, _timer_ref, {:acp_prompt_inactivity_timeout, _ref}}),
    do: true

  defp prompt_timer_message?({:timeout, _timer_ref, {:acp_prompt_hard_timeout, _ref}}), do: true
  defp prompt_timer_message?(_other), do: false

  describe "Handler path validation (workspace_root set)" do
    alias Arbor.AI.AcpSession.Handler

    setup do
      # Passthrough authz + a real agent_id: these tests exercise workspace_root
      # / SafePath bounds, not capability grants. The anonymous (nil-agent) path
      # now fails closed, so an authorized identity is required for the
      # within-workspace success cases. Traversal/outside cases still deny via
      # validate_path (which runs before authorization).
      install_passthrough_authz()

      # Create a temp workspace directory
      workspace = Path.join(System.tmp_dir!(), "acp_ws_test_#{:rand.uniform(100_000)}")
      File.mkdir_p!(workspace)
      {:ok, state} = Handler.init(cwd: workspace, agent_id: "test-agent")

      on_exit(fn -> File.rm_rf(workspace) end)
      %{state: state, workspace: workspace}
    end

    test "file read within workspace root succeeds", %{state: state, workspace: workspace} do
      file = Path.join(workspace, "allowed.txt")
      File.write!(file, "hello")

      assert {:ok, "hello", ^state} = Handler.handle_file_read("s1", file, %{}, state)
    end

    test "file write within workspace root succeeds", %{state: state, workspace: workspace} do
      file = Path.join(workspace, "new_file.txt")

      assert {:ok, ^state} = Handler.handle_file_write("s1", file, "data", %{}, state)
      assert File.read!(file) == "data"
    end

    test "file read with path traversal is denied", %{state: state, workspace: workspace} do
      # Create a file outside the workspace
      outside = Path.join(System.tmp_dir!(), "outside_ws_#{:rand.uniform(100_000)}")
      File.write!(outside, "secret")

      on_exit(fn -> File.rm(outside) end)

      # Try to traverse out
      traversal_path = Path.join(workspace, "../" <> Path.basename(outside))
      assert {:error, msg, _state} = Handler.handle_file_read("s1", traversal_path, %{}, state)
      assert msg =~ "access denied"
    end

    test "file write with path traversal is denied", %{state: state, workspace: workspace} do
      traversal_path = Path.join(workspace, "../../../tmp/evil.txt")

      assert {:error, msg, _state} =
               Handler.handle_file_write("s1", traversal_path, "bad", %{}, state)

      assert msg =~ "access denied"
    end

    test "file read of absolute path outside workspace is denied", %{state: state} do
      assert {:error, msg, _state} = Handler.handle_file_read("s1", "/etc/passwd", %{}, state)
      assert msg =~ "access denied"
    end

    test "file write to absolute path outside workspace is denied", %{state: state} do
      assert {:error, msg, _state} =
               Handler.handle_file_write("s1", "/tmp/outside.txt", "x", %{}, state)

      assert msg =~ "access denied"
    end

    test "nested subdirectory within workspace succeeds", %{
      state: state,
      workspace: workspace
    } do
      subdir = Path.join(workspace, "src/lib")
      File.mkdir_p!(subdir)
      file = Path.join(subdir, "module.ex")
      File.write!(file, "defmodule M, do: nil")

      assert {:ok, "defmodule M, do: nil", ^state} =
               Handler.handle_file_read("s1", file, %{}, state)
    end
  end

  describe "Handler workspace: {:directory, path}" do
    alias Arbor.AI.AcpSession.Handler

    test "init sets workspace_root from cwd option" do
      dir = System.tmp_dir!()
      {:ok, state} = Handler.init(cwd: dir)
      assert state.workspace_root == dir
    end

    test "roots reflect workspace path" do
      {:ok, state} = Handler.init(cwd: "/my/project")
      assert [%{uri: "file:///my/project", name: "workspace"}] = state.roots
    end
  end

  describe "merge_accumulated_text/2" do
    test "returns result unchanged when accumulated text is empty" do
      result = %{"text" => "agent text", "stopReason" => "end_turn"}
      assert AcpSession.merge_accumulated_text(result, "") == result
    end

    test "prefers agent-provided text over accumulated" do
      result = %{"text" => "agent text", "stopReason" => "end_turn"}
      merged = AcpSession.merge_accumulated_text(result, "streamed text")
      assert merged["text"] == "agent text"
    end

    test "uses accumulated text when agent text is empty" do
      result = %{"text" => "", "stopReason" => "end_turn"}
      merged = AcpSession.merge_accumulated_text(result, "streamed text")
      assert merged["text"] == "streamed text"
    end

    test "uses accumulated text when agent text is nil" do
      result = %{"stopReason" => "end_turn"}
      merged = AcpSession.merge_accumulated_text(result, "streamed text")
      assert merged["text"] == "streamed text"
    end

    test "uses canonical Claude result text instead of duplicated streamed replay" do
      result = %{
        "stopReason" => "end_turn",
        "_meta" => %{"ex_mcp.claude_sdk" => %{"text" => "agent text"}}
      }

      merged = AcpSession.merge_accumulated_text(result, "agent textagent text")
      assert merged["text"] == "agent text"
    end

    test "handles atom-keyed result maps" do
      result = %{text: "", stop_reason: "end_turn"}
      merged = AcpSession.merge_accumulated_text(result, "streamed")
      assert merged["text"] == "streamed"
    end

    test "returns non-map result unchanged" do
      assert AcpSession.merge_accumulated_text("raw", "accumulated") == "raw"
    end
  end

  describe "drain_pending_updates/1 (regression: Claude ACP empty response)" do
    test "drains queued streaming chunks from the mailbox and accumulates their text" do
      # Simulates the bug: agent_message_chunk updates arrive as {:acp_session_update} messages
      # queued in the mailbox during the blocking prompt/4 call. The drain must process them so the
      # streamed text isn't lost — Claude returns its answer ONLY via these chunks, not the result.
      state = %{
        accumulated_text: "",
        stream_callback: nil,
        provider: :test,
        session_id: "s1"
      }

      send(
        self(),
        {:acp_session_update, "s1",
         %{
           "sessionUpdate" => "agent_message_chunk",
           "content" => %{"type" => "text", "text" => "Hello "}
         }}
      )

      send(
        self(),
        {:acp_session_update, "s1",
         %{
           "sessionUpdate" => "agent_message_chunk",
           "content" => %{"type" => "text", "text" => "world"}
         }}
      )

      drained = AcpSession.drain_pending_updates(state)
      assert drained.accumulated_text == "Hello world"
    end

    test "returns state unchanged when the mailbox has no updates" do
      state = %{
        accumulated_text: "",
        stream_callback: nil,
        provider: :test,
        session_id: "s1"
      }

      assert AcpSession.drain_pending_updates(state).accumulated_text == ""
    end

    test "accumulates ACP schema usage_update tokens as pending_usage" do
      # Constructed from the ACP Usage schema; no captured cursor-agent fixture
      # exists in this repo.
      state = %{
        accumulated_text: "",
        stream_callback: nil,
        provider: :cursor,
        session_id: "s1",
        pending_usage: nil
      }

      send(
        self(),
        {:acp_session_update, "s1",
         %{
           "sessionUpdate" => "usage_update",
           "usage" => %{
             "inputTokens" => 35_000,
             "outputTokens" => 12_000,
             "totalTokens" => 53_000,
             "cachedReadTokens" => 5_000
           }
         }}
      )

      drained = AcpSession.drain_pending_updates(state)

      assert drained.pending_usage == %{
               input_tokens: 35_000,
               output_tokens: 12_000,
               total_tokens: 53_000,
               cached_tokens: 5_000,
               subscription_usage_units: nil
             }
    end

    test "ignores a usage-shaped map on a non-usage sessionUpdate" do
      state = %{
        accumulated_text: "",
        stream_callback: nil,
        provider: :cursor,
        session_id: "s1",
        pending_usage: nil
      }

      send(
        self(),
        {:acp_session_update, "s1",
         %{
           "sessionUpdate" => "tool_call",
           "usage" => %{
             "inputTokens" => 9,
             "outputTokens" => 3,
             "totalTokens" => 12
           }
         }}
      )

      drained = AcpSession.drain_pending_updates(state)
      assert drained.pending_usage == nil
    end

    test "security regression: ignores updates for a different provider session" do
      state = %{
        accumulated_text: "",
        stream_callback: nil,
        provider: :test,
        session_id: "bound-session"
      }

      send(
        self(),
        {:acp_session_update, "other-session",
         %{
           "sessionUpdate" => "agent_message_chunk",
           "content" => %{"text" => "must not cross session boundary"}
         }}
      )

      assert AcpSession.drain_pending_updates(state).accumulated_text == ""
    end
  end

  describe "status includes usage" do
    @test_client_opts [command: ["echo", "test"], _skip_connect: true]

    defp install_fake_usage_client(client_opts) do
      original_client = Application.get_env(:arbor_ai, :acp_client_module)
      Application.put_env(:arbor_ai, :acp_client_module, FakeUsageClient)

      on_exit(fn ->
        restore_env(:acp_client_module, original_client)
      end)

      client_opts
    end

    defp start_usage_session(results, opts \\ []) do
      provider = Keyword.get(opts, :provider, :test)

      client_opts =
        opts
        |> Keyword.delete(:provider)
        |> Keyword.put(:test_pid, self())
        |> Keyword.put(:results, results)
        |> install_fake_usage_client()

      {:ok, session} = AcpSession.start_link(provider: provider, client_opts: client_opts)

      on_exit(fn -> safely_close_session(session) end)

      session
    end

    test "Claude records the provider UUID announced on the init session_info_update" do
      # ex_mcp ≥ 1.1.0 announces Claude Code's UUID on the `init` update, before
      # any prompt result. A prompt that times out before its result must still
      # have a resumable identity.
      provider_session_id = "0ab10f45-9463-42ad-9733-a5b07089e47f"

      session =
        start_usage_session([%{"text" => "done", "stopReason" => "end_turn"}],
          provider: :claude,
          new_session_result: {:ok, %{"sessionId" => "claude_sdk_182"}}
        )

      assert {:ok, %{"sessionId" => "claude_sdk_182"}} =
               AcpSession.create_session(session, timeout: 1_000)

      send(
        session,
        {:acp_session_update, "claude_sdk_182",
         %{
           "sessionUpdate" => "session_info_update",
           "_meta" => %{
             "ex_mcp.claude_sdk" => %{
               "status" => "initialized",
               "sessionId" => provider_session_id
             }
           }
         }}
      )

      assert %{session_id: "claude_sdk_182"} = AcpSession.status(session)
      assert :sys.get_state(session).last_session_id == provider_session_id

      # A malformed id on a later update is ignored, never adopted.
      send(
        session,
        {:acp_session_update, "claude_sdk_182",
         %{
           "sessionUpdate" => "session_info_update",
           "_meta" => %{"ex_mcp.claude_sdk" => %{"sessionId" => "../../not-a-session"}}
         }}
      )

      assert %{session_id: "claude_sdk_182"} = AcpSession.status(session)
      assert :sys.get_state(session).last_session_id == provider_session_id
    end

    # ex_mcp ≥ 1.1.0 keeps the ACP session id stable and reports Claude Code's
    # own UUID only in `_meta`. Arbor used to ADOPT that UUID as `session_id`, so
    # the second prompt of every session went to the client under an id it had
    # never seen and every update was dropped ("unknown session") — the reply
    # came back empty. The UUID is continuity state (`last_session_id`), not the
    # id we prompt with.
    test "security regression: Claude keeps the ACP session id for prompts and records the provider UUID for continuity" do
      provider_session_id = "a226df5e-bc82-412c-9870-1fc52d036763"

      result = %{
        "text" => "done",
        "stopReason" => "end_turn",
        "_meta" => %{
          "ex_mcp.claude_sdk" => %{"sessionId" => provider_session_id}
        }
      }

      session =
        start_usage_session(
          [result, %{"text" => "second", "stopReason" => "end_turn"}],
          provider: :claude,
          new_session_result: {:ok, %{"sessionId" => "claude_sdk_179"}}
        )

      assert {:ok, %{"sessionId" => "claude_sdk_179"}} =
               AcpSession.create_session(session, timeout: 1_000)

      assert {:ok, ^result} = AcpSession.send_message(session, "first", timeout: 1_000)
      assert_receive {:fake_usage_prompt_session_id, "claude_sdk_179"}

      assert %{session_id: "claude_sdk_179"} = AcpSession.status(session)
      assert :sys.get_state(session).last_session_id == provider_session_id

      assert {:ok, %{"text" => "second"}} =
               AcpSession.send_message(session, "second", timeout: 1_000)

      # The second prompt MUST still carry the ACP id, never the provider UUID.
      assert_receive {:fake_usage_prompt_session_id, "claude_sdk_179"}
    end

    test "Claude rejects provider UUID drift after adopting the durable identity" do
      first_session_id = "a226df5e-bc82-412c-9870-1fc52d036763"
      second_session_id = "d8abe6ec-27f1-489d-8f42-47a8168d2a6e"

      result = fn session_id ->
        %{
          "text" => "done",
          "stopReason" => "end_turn",
          "_meta" => %{
            "ex_mcp.claude_sdk" => %{"sessionId" => session_id}
          }
        }
      end

      session =
        start_usage_session(
          [result.(first_session_id), result.(second_session_id)],
          provider: :claude,
          new_session_result: {:ok, %{"sessionId" => "claude_sdk_180"}}
        )

      assert {:ok, _result} = AcpSession.send_message(session, "first", timeout: 1_000)

      assert {:error, {:provider_session_id_mismatch, :claude_prompt_result}} =
               AcpSession.send_message(session, "second", timeout: 1_000)

      assert %{status: :error, session_id: "claude_sdk_180"} = AcpSession.status(session)
      assert :sys.get_state(session).last_session_id == first_session_id
    end

    test "security regression: Claude rejects a malformed durable provider identity" do
      session =
        start_usage_session(
          [
            %{
              "text" => "done",
              "stopReason" => "end_turn",
              "_meta" => %{
                "ex_mcp.claude_sdk" => %{"sessionId" => "../../not-a-session"}
              }
            }
          ],
          provider: :claude,
          new_session_result: {:ok, %{"sessionId" => "claude_sdk_181"}}
        )

      assert {:error, {:invalid_provider_session_id, :claude_prompt_result}} =
               AcpSession.send_message(session, "first", timeout: 1_000)

      assert %{status: :error, session_id: "claude_sdk_181"} = AcpSession.status(session)
    end

    test "non-Claude sessions ignore Claude namespaced provider identity metadata" do
      provider_session_id = "a226df5e-bc82-412c-9870-1fc52d036763"

      session =
        start_usage_session([
          %{
            "text" => "done",
            "stopReason" => "end_turn",
            "_meta" => %{
              "ex_mcp.claude_sdk" => %{"sessionId" => provider_session_id}
            }
          }
        ])

      assert {:ok, _result} = AcpSession.send_message(session, "hello", timeout: 1_000)
      assert %{session_id: "fake-session"} = AcpSession.status(session)
    end

    test "status returns zero usage on fresh session" do
      {:ok, session} =
        AcpSession.start_link(provider: :test, client_opts: @test_client_opts)

      status = AcpSession.status(session)
      assert status.usage == %{input_tokens: 0, output_tokens: 0}

      GenServer.stop(session)
    end

    test "security regression: nested Grok _meta.usage camelCase updates cumulative status" do
      # Observed Grok ACP 0.2.106 shape: usage lives under string-keyed _meta,
      # not top-level, with camelCase inputTokens/outputTokens.
      session =
        start_usage_session([
          %{
            "text" => "done",
            "stopReason" => "end_turn",
            "_meta" => %{
              "usage" => %{"inputTokens" => 120, "outputTokens" => 45}
            }
          }
        ])

      assert {:ok, result} = AcpSession.send_message(session, "hello", timeout: 1_000)
      assert Map.keys(result) |> Enum.sort() == ["_meta", "stopReason", "text"]
      refute Map.has_key?(result, "usage")
      assert result["_meta"]["usage"]["inputTokens"] == 120

      status = AcpSession.status(session)
      assert status.usage == %{input_tokens: 120, output_tokens: 45}
      assert status.context_tokens == 120
    end

    test "top-level usage retains precedence over nested _meta.usage" do
      session =
        start_usage_session([
          %{
            "text" => "done",
            "usage" => %{"input_tokens" => 10, "output_tokens" => 2},
            "_meta" => %{
              "usage" => %{"inputTokens" => 999, "outputTokens" => 999}
            }
          }
        ])

      assert {:ok, _result} = AcpSession.send_message(session, "hello", timeout: 1_000)

      status = AcpSession.status(session)
      assert status.usage == %{input_tokens: 10, output_tokens: 2}
      assert status.context_tokens == 10
    end

    test "malformed nested _meta usage is ignored without corrupting counters" do
      session =
        start_usage_session([
          %{
            "text" => "done",
            "_meta" => %{
              "usage" => %{
                "inputTokens" => -5,
                "outputTokens" => "not-an-int",
                "extra" => %{nested: true}
              },
              "other" => "ignored-noise"
            }
          }
        ])

      assert {:ok, result} = AcpSession.send_message(session, "hello", timeout: 1_000)
      # Public result is unchanged; we never promote or strip _meta.
      assert result["_meta"]["usage"]["inputTokens"] == -5

      status = AcpSession.status(session)
      assert status.usage == %{input_tokens: 0, output_tokens: 0}
      assert status.context_tokens == 0
    end

    test "successive turns accumulate usage from nested and top-level shapes" do
      session =
        start_usage_session([
          %{
            "text" => "turn-1",
            "_meta" => %{"usage" => %{"inputTokens" => 100, "outputTokens" => 20}}
          },
          %{
            "text" => "turn-2",
            "usage" => %{"input_tokens" => 50, "output_tokens" => 10}
          },
          %{
            "text" => "turn-3",
            :_meta => %{usage: %{"inputTokens" => 25, "outputTokens" => 5}}
          }
        ])

      assert {:ok, _} = AcpSession.send_message(session, "one", timeout: 1_000)
      assert AcpSession.status(session).usage == %{input_tokens: 100, output_tokens: 20}

      assert {:ok, _} = AcpSession.send_message(session, "two", timeout: 1_000)
      assert AcpSession.status(session).usage == %{input_tokens: 150, output_tokens: 30}

      assert {:ok, _} = AcpSession.send_message(session, "three", timeout: 1_000)
      status = AcpSession.status(session)
      assert status.usage == %{input_tokens: 175, output_tokens: 35}
      assert status.context_tokens == 25
    end

    test "security regression: first-present usage alias does not fall through on invalid preferred key" do
      # Nested under _meta so validation admits the result; preferred snake_case
      # keys are present but invalid while camelCase aliases are valid. First-
      # present semantics must return 0, not fall through to the later alias.
      session =
        start_usage_session([
          %{
            "text" => "done",
            "_meta" => %{
              "usage" => %{
                "input_tokens" => -1,
                "inputTokens" => 999,
                "output_tokens" => "bad",
                "outputTokens" => 50
              }
            }
          }
        ])

      assert {:ok, result} = AcpSession.send_message(session, "hello", timeout: 1_000)
      assert result["_meta"]["usage"]["inputTokens"] == 999

      status = AcpSession.status(session)
      assert status.usage == %{input_tokens: 0, output_tokens: 0}
      assert status.context_tokens == 0
    end

    test "security regression: cumulative usage preserves last valid signed-64 count on overflow" do
      # Both turn deltas are individually finite; their sum is not. Counters must
      # keep the pre-overflow cumulative value rather than widening past signed-64.
      near_max = 9_223_372_036_854_775_800

      session =
        start_usage_session([
          %{
            "text" => "turn-1",
            "usage" => %{"input_tokens" => near_max, "output_tokens" => near_max}
          },
          %{
            "text" => "turn-2",
            "usage" => %{"input_tokens" => 20, "output_tokens" => 20}
          }
        ])

      assert {:ok, _} = AcpSession.send_message(session, "one", timeout: 1_000)

      assert AcpSession.status(session).usage == %{
               input_tokens: near_max,
               output_tokens: near_max
             }

      assert {:ok, _} = AcpSession.send_message(session, "two", timeout: 1_000)

      status = AcpSession.status(session)
      assert status.usage == %{input_tokens: near_max, output_tokens: near_max}
      # Latest turn input still updates context size; only cumulative is clamped.
      assert status.context_tokens == 20
    end
  end

  describe "Handler trust integration" do
    alias Arbor.AI.AcpSession.Handler

    test "authorization failure is denied without waiting for human approval" do
      install_trust_policy_module(AutoTrustPolicy)
      install_security_module(RaisingSecurity)

      {:ok, state} = Handler.init(agent_id: "test-agent", permission_timeout_ms: 10)

      assert {:ok, %{"outcome" => "denied", "reason" => reason}, ^state} =
               Handler.handle_permission_request("s1", %{"name" => "edit"}, %{}, state)

      assert reason =~ "authorization check failed"
    end
  end

  describe "status includes context_tokens" do
    @test_client_opts [command: ["echo", "test"], _skip_connect: true]

    test "status returns zero context_tokens on fresh session" do
      {:ok, session} =
        AcpSession.start_link(provider: :test, client_opts: @test_client_opts)

      status = AcpSession.status(session)
      assert status.context_tokens == 0

      GenServer.stop(session)
    end
  end

  describe "context_pressure?/1" do
    @test_client_opts [command: ["echo", "test"], _skip_connect: true]

    test "returns false for fresh session" do
      {:ok, session} =
        AcpSession.start_link(provider: :test, client_opts: @test_client_opts)

      refute AcpSession.context_pressure?(session)

      GenServer.stop(session)
    end
  end

  describe "resume_session/3" do
    test "last_session_id is preserved in struct" do
      state = %AcpSession{}
      assert state.last_session_id == nil
      assert state.reconnect_attempted == false
      assert state.context_tokens == 0
    end

    test "resume_session returns error when not available" do
      # Start with a deliberately broken provider to force :error status
      # The _skip_connect trick starts the client but the echo process dies immediately
      # Use an approach that doesn't involve a real ACP client
      {:ok, session} =
        AcpSession.start_link(
          provider: :nonexistent_provider_xyz,
          client_opts: [command: ["false"], _skip_connect: true]
        )

      # Session may be in error state (config resolution failed) or ready (echo started)
      status = AcpSession.status(session)

      if status.status == :error do
        assert {:error, _} = AcpSession.resume_session(session, "session-123")
      end

      GenServer.stop(session)
    end
  end

  describe "Arbor.AI facade" do
    @test_client_opts [command: ["echo", "test"], _skip_connect: true]

    test "acp_start_session delegates to AcpSession" do
      assert {:ok, pid} =
               Arbor.AI.acp_start_session(:test, client_opts: @test_client_opts)

      assert is_pid(pid)
      GenServer.stop(pid)
    end

    test "acp_close_session stops the session" do
      {:ok, pid} = Arbor.AI.acp_start_session(:test, client_opts: @test_client_opts)
      ref = Process.monitor(pid)

      assert :ok = Arbor.AI.acp_close_session(pid)
      assert_receive {:DOWN, ^ref, :process, ^pid, :normal}
    end
  end

  describe "Handler.await_human_approval/4 — HITL bridge" do
    alias Arbor.AI.AcpSession.Handler
    alias Arbor.Comms.InteractionRegistry
    alias Arbor.Comms.InteractionRouter
    alias Arbor.Contracts.Comms.Interaction

    @pubsub Arbor.Comms.PubSub

    # What the handler needs from Arbor.Trust. The test decides how it answers.
    defmodule ApprovalRecord do
      def confirm_approval(:interaction, id, answer), do: report(:confirmed, id, answer)
      def record_approval_answer(:interaction, id, answer), do: report(:refused, id, answer)

      defp report(kind, id, answer) do
        send(self(), {kind, id, answer})
        Process.get(:approval_record, fn -> :ok end).()
      end
    end

    setup do
      for {name, child} <- [
            {@pubsub, {Phoenix.PubSub, name: @pubsub}},
            {InteractionRegistry, InteractionRegistry}
          ],
          Process.whereis(name) == nil,
          do: start_supervised!(child)

      previous = Application.fetch_env(:arbor_ai, :trust_module)
      Application.put_env(:arbor_ai, :trust_module, ApprovalRecord)

      on_exit(fn ->
        case previous do
          {:ok, module} -> Application.put_env(:arbor_ai, :trust_module, module)
          :error -> Application.delete_env(:arbor_ai, :trust_module)
        end
      end)
    end

    defp question(agent_id, resource_uri) do
      {:ok, request_id} =
        InteractionRouter.request(
          %{
            kind: :approval,
            agent_id: agent_id,
            user_id: "operator_test",
            description: "May it?",
            resource_uri: resource_uri
          },
          adapter_map: %{}
        )

      request_id
    end

    # Asks a real question and answers it as soon as the handler waits for the answer.
    defp ask(agent_id, resource_uri, response, metadata \\ %{}) do
      request_id = question(agent_id, resource_uri)

      spawn_link(fn ->
        await_subscriber(Interaction.response_topic_for_agent(agent_id))
        :ok = InteractionRouter.respond(request_id, response, metadata)
      end)

      # The shell path names the class of the command, the question the exact address.
      asked_as = "arbor://shell/exec"

      {request_id,
       Handler.await_human_approval(agent_id, request_id, asked_as, test_state(5_000))}
    end

    defp await_subscriber(topic) do
      if Registry.lookup(@pubsub, topic) == [] do
        Process.sleep(5)
        await_subscriber(topic)
      end
    end

    defp test_state(timeout_ms) do
      {:ok, state} = Handler.init(permission_timeout_ms: timeout_ms)
      state
    end

    defp broadcast_response(agent_id, request_id, response) do
      topic = Interaction.response_topic_for_agent(agent_id)

      payload =
        {:interaction_response,
         %{
           request_id: request_id,
           response: response,
           metadata: %{},
           resolved_at: DateTime.utc_now()
         }}

      Phoenix.PubSub.broadcast(@pubsub, topic, payload)
    end

    test "security regression: an approval is stored before it counts" do
      agent_id = "agent_hitl_#{:erlang.unique_integer([:positive])}"
      uri = "arbor://shell/exec/git"

      assert {request_id, :authorized} = ask(agent_id, uri, :approved)

      assert_received {:confirmed, ^request_id, answer}

      assert answer == %{
               agent_id: agent_id,
               principal_id: agent_id,
               resource_uri: uri,
               decision: :approve
             }
    end

    test "security regression: without its record an approval is a refusal" do
      for failure <- [
            fn -> {:error, :approval_not_recorded} end,
            fn -> raise "store" end,
            fn -> exit(:store) end
          ] do
        Process.put(:approval_record, failure)
        agent_id = "agent_hitl_#{:erlang.unique_integer([:positive])}"

        assert {_request_id, {:denied, reason}} =
                 ask(agent_id, "arbor://shell/exec/git", :approved)

        assert reason =~ "could not be confirmed"
      end
    end

    # The question can be seen before it is stored and before the handler waits for the
    # answer. A program that approves over MCP is quick enough for that.
    test "security regression: an answer that is there already counts" do
      uri = "arbor://acp/tool/web_search"

      for {answer, decision} <- [
            approved: :authorized,
            rejected: {:denied, "denied by human operator"}
          ] do
        agent_id = "agent_hitl_#{:erlang.unique_integer([:positive])}"
        request_id = question(agent_id, uri)
        :ok = InteractionRouter.respond(request_id, answer)

        assert Handler.await_human_approval(agent_id, request_id, uri, test_state(200)) ==
                 decision
      end

      assert_received {:confirmed, _request_id, %{resource_uri: ^uri, decision: :approve}}
      assert_received {:refused, _request_id, %{resource_uri: ^uri, decision: :deny}}
    end

    test "security regression: a message alone approves nothing" do
      agent_id = "agent_hitl_#{:erlang.unique_integer([:positive])}"
      uri = "arbor://acp/tool/web_search"
      request_id = question(agent_id, uri)
      topic = Interaction.response_topic_for_agent(agent_id)

      spawn_link(fn ->
        await_subscriber(topic)
        broadcast_response(agent_id, request_id, :approved)
      end)

      assert {:denied, _reason} =
               Handler.await_human_approval(agent_id, request_id, uri, test_state(300))

      refute_received {:confirmed, _id, _answer}
    end

    test "security regression: a refusal is reported and stands without its record" do
      for {metadata, decision} <- [{%{}, :deny}, {%{decision: :rework}, :rework}] do
        Process.put(:approval_record, fn -> raise "store" end)
        agent_id = "agent_hitl_#{:erlang.unique_integer([:positive])}"

        assert {request_id, {:denied, reason}} =
                 ask(agent_id, "arbor://shell/exec/git", :rejected, metadata)

        assert reason =~ "human operator"
        assert_received {:refused, ^request_id, %{decision: ^decision, agent_id: ^agent_id}}
      end
    end

    test "a question that nobody answers in time is a refusal, and a later answer is too late" do
      agent_id = "agent_hitl_#{:erlang.unique_integer([:positive])}"
      uri = "arbor://acp/tool/timeout_demo"
      request_id = question(agent_id, uri)

      assert {:denied, reason} =
               Handler.await_human_approval(agent_id, request_id, uri, test_state(100))

      assert reason =~ "did not respond in time"

      # Whoever answers now is told that it changes nothing.
      assert {:error, _closed} = InteractionRouter.respond(request_id, :approved)
      refute_received {:confirmed, _id, _answer}
    end

    test "the answer to another question of the same agent is not the answer" do
      agent_id = "agent_hitl_#{:erlang.unique_integer([:positive])}"
      uri = "arbor://acp/tool/mismatch_demo"
      [ours, other] = for _ <- 1..2, do: question(agent_id, uri)

      spawn_link(fn ->
        await_subscriber(Interaction.response_topic_for_agent(agent_id))
        :ok = InteractionRouter.respond(other, :approved)
      end)

      assert {:denied, reason} =
               Handler.await_human_approval(agent_id, ours, uri, test_state(300))

      assert reason =~ "did not respond in time"
      refute_received {:confirmed, _id, _answer}
    end
  end

  describe "Handler.init/1 — permission timeout configuration" do
    alias Arbor.AI.AcpSession.Handler

    test "defaults to 60_000 ms when no opt and no app env" do
      original = Application.get_env(:arbor_ai, :acp_permission_timeout_ms)
      Application.delete_env(:arbor_ai, :acp_permission_timeout_ms)

      on_exit(fn ->
        if is_nil(original) do
          Application.delete_env(:arbor_ai, :acp_permission_timeout_ms)
        else
          Application.put_env(:arbor_ai, :acp_permission_timeout_ms, original)
        end
      end)

      {:ok, state} = Handler.init([])
      assert state.permission_timeout_ms == 60_000
    end

    test "explicit opt wins over app env" do
      original = Application.get_env(:arbor_ai, :acp_permission_timeout_ms)
      Application.put_env(:arbor_ai, :acp_permission_timeout_ms, 999)

      on_exit(fn ->
        restore_env(:acp_permission_timeout_ms, original)
      end)

      {:ok, state} = Handler.init(permission_timeout_ms: 12_345)
      assert state.permission_timeout_ms == 12_345
    end

    test "app env wins when no explicit opt" do
      original = Application.get_env(:arbor_ai, :acp_permission_timeout_ms)
      Application.put_env(:arbor_ai, :acp_permission_timeout_ms, 7_777)

      on_exit(fn ->
        restore_env(:acp_permission_timeout_ms, original)
      end)

      {:ok, state} = Handler.init([])
      assert state.permission_timeout_ms == 7_777
    end
  end

  describe "select_and_confirm_model — ACP model selection regression" do
    # Configurable fake ACP client for model selection tests.
    # The :model_response option controls what set_config_option returns.
    # Each call to set_config_option pops from a queue (model_responses list),
    # falling back to :model_response_default when the queue is exhausted.
    defmodule ModelSelectClient do
      @moduledoc false

      def start_link(opts), do: Agent.start_link(fn -> opts end)

      def new_session(client, _cwd, _opts) do
        Agent.get(
          client,
          &Keyword.get(
            &1,
            :new_session_result,
            {:ok, %{"sessionId" => "model-select-session"}}
          )
        )
      end

      def load_session(client, session_id, _cwd, _opts) do
        Agent.get(
          client,
          &Keyword.get(&1, :load_session_result, {:ok, %{"sessionId" => session_id}})
        )
      end

      def set_config_option(client, _session_id, _key, _value) do
        Agent.get_and_update(client, fn s ->
          count = Keyword.get(s, :set_config_option_count, 0) + 1
          s = Keyword.put(s, :set_config_option_count, count)

          {result, s} =
            case Keyword.get(s, :model_responses, []) do
              [next | rest] -> {next, Keyword.put(s, :model_responses, rest)}
              [] -> {Keyword.get(s, :model_response_default, :ok), s}
            end

          {result, s}
        end)
        |> case do
          {:raise, exception} -> raise exception
          {:exit, reason} -> exit(reason)
          {:throw, value} -> throw(value)
          other -> other
        end
      end

      def set_config_option_count(client) do
        Agent.get(client, &Keyword.get(&1, :set_config_option_count, 0))
      end

      def set_model(client, _session_id, _model) do
        Agent.get_and_update(client, fn state ->
          count = Keyword.get(state, :set_model_count, 0) + 1
          result = Keyword.get(state, :set_model_response, {:ok, %{}})
          {result, Keyword.put(state, :set_model_count, count)}
        end)
      end

      def set_model_count(client) do
        Agent.get(client, &Keyword.get(&1, :set_model_count, 0))
      end

      def cancel(_client, _session_id), do: :ok

      def disconnect(client) do
        Agent.stop(client, :normal)
        :ok
      end

      def prompt(_client, _session_id, _content, _opts),
        do: {:ok, %{"text" => "ok"}}
    end

    defp model_confirmed_response(model) do
      {:ok, %{"configOptions" => [%{"id" => "model", "currentValue" => model}]}}
    end

    defp kiro_model_session_info(current_model, available_models) do
      %{
        "sessionId" => "kiro-model-session",
        "models" => %{
          "currentModelId" => current_model,
          "availableModels" =>
            Enum.map(available_models, fn model ->
              %{"modelId" => model, "name" => model}
            end)
        }
      }
    end

    defp codex_catalog_response(model, catalog_size) do
      catalog =
        Enum.map(1..catalog_size, fn index ->
          value = if index == 1, do: model, else: "catalog-model-#{index}"

          %{
            "value" => value,
            "name" => value,
            "description" => "Codex catalog model #{index}"
          }
        end)

      {:ok,
       %{
         "configOptions" => [
           %{
             "id" => "mode",
             "currentValue" => "workspace-write",
             "options" => [%{"value" => "workspace-write", "name" => "Workspace write"}]
           },
           %{
             "id" => "model",
             "currentValue" => model,
             "options" => catalog
           },
           %{
             "id" => "reasoning_effort",
             "currentValue" => "medium",
             "options" => [%{"value" => "medium", "name" => "Medium"}]
           }
         ]
       }}
    end

    # Real ExMCP.ACP.Adapters.Pi config option IDs and representative shapes.
    # Catalog values besides the requested model are size ballast, not a live
    # Pi listing.
    defp pi_catalog_response(model, catalog_size) do
      catalog =
        Enum.map(1..catalog_size, fn index ->
          value = if index == 1, do: model, else: "pi-#{index}"

          %{
            "value" => value,
            "name" => value,
            "description" => nil
          }
        end)

      thought_levels =
        Enum.map(~w(off minimal low medium high xhigh), fn level ->
          %{
            "value" => level,
            "name" => "Thinking: #{level}",
            "description" => nil
          }
        end)

      boolean_options = [
        %{"value" => "true", "name" => "On"},
        %{"value" => "false", "name" => "Off"}
      ]

      mode_options = [
        %{"value" => "all", "name" => "All"},
        %{"value" => "one-at-a-time", "name" => "One at a time"}
      ]

      {:ok,
       %{
         "configOptions" => [
           %{
             "id" => "model",
             "name" => "Model",
             "category" => "model",
             "description" => "Select the model for this session",
             "type" => "select",
             "currentValue" => model,
             "options" => catalog
           },
           %{
             "id" => "thought_level",
             "name" => "Thinking",
             "category" => "thought_level",
             "description" => "Set the reasoning effort for this session",
             "type" => "select",
             "currentValue" => "medium",
             "options" => thought_levels
           },
           %{
             "id" => "auto_compaction",
             "name" => "Auto Compaction",
             "category" => "other",
             "description" => "Automatically compact context when nearly full",
             "type" => "select",
             "currentValue" => "true",
             "options" => boolean_options
           },
           %{
             "id" => "auto_retry",
             "name" => "Auto Retry",
             "category" => "other",
             "description" => "Automatically retry on transient errors",
             "type" => "select",
             "currentValue" => "true",
             "options" => boolean_options
           },
           %{
             "id" => "steering_mode",
             "name" => "Steering Mode",
             "category" => "other",
             "description" => "How steering messages are delivered",
             "type" => "select",
             "currentValue" => "all",
             "options" => mode_options
           },
           %{
             "id" => "follow_up_mode",
             "name" => "Follow-up Mode",
             "category" => "other",
             "description" => "How follow-up messages are delivered",
             "type" => "select",
             "currentValue" => "all",
             "options" => mode_options
           }
         ]
       }}
    end

    defp install_model_select_client(opts) do
      original_client = Application.get_env(:arbor_ai, :acp_client_module)
      Application.put_env(:arbor_ai, :acp_client_module, ModelSelectClient)

      on_exit(fn ->
        restore_env(:acp_client_module, original_client)
      end)

      opts
    end

    defp start_model_session(model, client_opts \\ []) do
      client_opts =
        Keyword.merge(
          [model_response_default: model_confirmed_response(model)],
          client_opts
        )

      client_opts = install_model_select_client(client_opts)

      {:ok, session} =
        AcpSession.start_link(
          provider: :test,
          model: model,
          client_opts: client_opts
        )

      on_exit(fn -> safely_close_session(session) end)
      session
    end

    defp poll_reconnect_ready(session, old_client, attempts \\ 50)

    defp poll_reconnect_ready(_session, _old_client, 0) do
      flunk("reconnect did not complete after 50 attempts")
    end

    defp poll_reconnect_ready(session, old_client, attempts) do
      Process.sleep(20)
      st = :sys.get_state(session)

      if st.status == :ready and st.client != old_client,
        do: :ok,
        else: poll_reconnect_ready(session, old_client, attempts - 1)
    end

    # Read the GenServer state directly because the public status does not
    # expose client_monitor or last_session_id atomically. Wait for status
    # :error with client, client_monitor, session_id and last_session_id all nil.
    # Do not catch exits or accept :recovery_required / :ready, and flunk on
    # exhaustion so the test cannot silently succeed.
    defp poll_reconnect_terminal(session, attempts \\ 50)

    defp poll_reconnect_terminal(_session, 0) do
      flunk("reconnect did not reach exact terminal :error state after 50 attempts")
    end

    defp poll_reconnect_terminal(session, attempts) do
      Process.sleep(20)
      st = :sys.get_state(session)

      if reconnect_terminal_error?(st) do
        :ok
      else
        poll_reconnect_terminal(session, attempts - 1)
      end
    end

    defp reconnect_terminal_error?(st) do
      st.status == :error and
        is_nil(st.client) and
        is_nil(st.client_monitor) and
        is_nil(st.session_id) and
        is_nil(st.last_session_id)
    end

    test "exact model confirmation succeeds" do
      session = start_model_session("zai-coding-plan/glm-5.2")
      assert :ok = AcpSession.await_ready(session, timeout: 1_000)
      assert %{status: :ready, model: "zai-coding-plan/glm-5.2"} = AcpSession.status(session)
    end

    test "Kiro selects an advertised model with session/set_model" do
      model = "claude-sonnet-4.6"
      info = kiro_model_session_info("auto", ["auto", model])

      client_opts =
        install_model_select_client(
          new_session_result: {:ok, info},
          set_model_response: {:ok, %{}}
        )

      {:ok, session} =
        AcpSession.start_link(provider: :kiro, model: model, client_opts: client_opts)

      on_exit(fn -> safely_close_session(session) end)
      assert :ok = AcpSession.await_ready(session, timeout: 1_000)
      assert {:ok, ^info} = AcpSession.create_session(session, timeout: 1_000)

      client = :sys.get_state(session).client
      assert ModelSelectClient.set_model_count(client) == 1
      assert ModelSelectClient.set_config_option_count(client) == 0
    end

    test "Kiro rejects an unadvertised model before session/set_model" do
      info = kiro_model_session_info("auto", ["auto", "claude-sonnet-4.6"])
      client_opts = install_model_select_client(new_session_result: {:ok, info})

      {:ok, session} =
        AcpSession.start_link(
          provider: :kiro,
          model: "not-advertised",
          client_opts: client_opts
        )

      on_exit(fn -> safely_close_session(session) end)
      assert :ok = AcpSession.await_ready(session, timeout: 1_000)

      assert {:error, {:model_selection_failed, {:model_not_confirmed, :model_not_available}}} =
               AcpSession.create_session(session, timeout: 1_000)

      client = :sys.get_state(session).client
      assert ModelSelectClient.set_model_count(client) == 0
      assert ModelSelectClient.set_config_option_count(client) == 0
    end

    test "Codex-sized model catalog confirms the exact requested model at startup" do
      model = "gpt-5.3-codex-spark"
      response = codex_catalog_response(model, 128)
      session = start_model_session(model, model_responses: [response])

      assert :ok = AcpSession.await_ready(session, timeout: 1_000)
      assert {:ok, _info} = AcpSession.create_session(session, timeout: 2_000)
      assert %{status: :ready, model: ^model} = AcpSession.status(session)
    end

    test "measured Pi model-selection response with 443 catalog entries confirms the exact model" do
      model = "zai-coding-plan/glm-5.2"
      response = pi_catalog_response(model, 443)
      session = start_model_session(model, model_responses: [response])

      assert :ok = AcpSession.await_ready(session, timeout: 1_000)
      assert {:ok, _info} = AcpSession.create_session(session, timeout: 2_000)
      assert %{status: :ready, model: ^model} = AcpSession.status(session)
    end

    test "bounded contract accepts exactly 512 model catalog entries" do
      model = "zai-coding-plan/glm-5.2"
      response = pi_catalog_response(model, 512)
      session = start_model_session(model, model_responses: [response])

      assert :ok = AcpSession.await_ready(session, timeout: 1_000)
      assert {:ok, _info} = AcpSession.create_session(session, timeout: 2_000)
      assert %{status: :ready, model: ^model} = AcpSession.status(session)
    end

    test "bounded contract fails closed at 513 model catalog entries" do
      model = "zai-coding-plan/glm-5.2"
      response = pi_catalog_response(model, 513)
      session = start_model_session(model, model_responses: [response])

      assert :ok = AcpSession.await_ready(session, timeout: 1_000)

      assert {:error, {:model_selection_failed, {:model_not_confirmed, :model_catalog_too_many}}} =
               AcpSession.create_session(session, timeout: 2_000)
    end

    test "no model preserves provider-default behavior (no RPC)" do
      client_opts = install_model_select_client(client_opts: [])

      {:ok, session} =
        AcpSession.start_link(
          provider: :test,
          client_opts: client_opts
        )

      on_exit(fn -> safely_close_session(session) end)
      assert :ok = AcpSession.await_ready(session, timeout: 1_000)
      assert %{status: :ready, model: nil} = AcpSession.status(session)

      assert {:ok, _info} = AcpSession.create_session(session, timeout: 1_000)
      state = :sys.get_state(session)
      client = state.client
      assert ModelSelectClient.set_config_option_count(client) == 0
    end

    test "confirmed mismatch fails closed" do
      # Provider returns a different model than requested
      mismatch_response =
        {:ok,
         %{
           "configOptions" => [
             %{"id" => "model", "currentValue" => "provider-default-model"}
           ]
         }}

      session =
        start_model_session("requested-model", model_responses: [mismatch_response])

      assert :ok = AcpSession.await_ready(session, timeout: 1_000)

      # create_session triggers model verification → mismatch → error
      assert {:error, {:model_selection_failed, _reason}} =
               AcpSession.create_session(session, timeout: 1_000)
    end

    test "explicit rejection from provider fails closed" do
      session =
        start_model_session("unsupported-model", model_responses: [{:error, :not_supported}])

      assert :ok = AcpSession.await_ready(session, timeout: 1_000)

      assert {:error, {:model_selection_failed, _reason}} =
               AcpSession.create_session(session, timeout: 1_000)
    end

    test "malformed response (non-list configOptions) fails closed" do
      malformed = {:ok, %{"configOptions" => "not-a-list"}}

      session =
        start_model_session("any-model", model_responses: [malformed])

      assert :ok = AcpSession.await_ready(session, timeout: 1_000)

      assert {:error, {:model_selection_failed, _reason}} =
               AcpSession.create_session(session, timeout: 1_000)
    end

    test "duplicate model options in configOptions fails closed" do
      duplicate =
        {:ok,
         %{
           "configOptions" => [
             %{"id" => "model", "currentValue" => "model-a"},
             %{"id" => "model", "currentValue" => "model-b"}
           ]
         }}

      session =
        start_model_session("model-a", model_responses: [duplicate])

      assert :ok = AcpSession.await_ready(session, timeout: 1_000)

      assert {:error, {:model_selection_failed, _reason}} =
               AcpSession.create_session(session, timeout: 1_000)
    end

    test "non-string currentValue on sibling option is accepted (Claude SDK fast flag)" do
      # The ex_mcp Claude SDK mapper emits a boolean "fast" configOption with a
      # boolean currentValue alongside the canonical "model" option. The walk
      # must only require a bounded string currentValue on the unique model
      # option; sibling options may legitimately carry non-string scalars.
      response =
        {:ok,
         %{
           "configOptions" => [
             %{"id" => "fast", "currentValue" => true},
             %{"id" => "model", "currentValue" => "claude-sonnet-4"},
             %{"id" => "effort", "currentValue" => "default"}
           ]
         }}

      session =
        start_model_session("claude-sonnet-4", model_responses: [response])

      assert :ok = AcpSession.await_ready(session, timeout: 1_000)

      assert {:ok, _info} = AcpSession.create_session(session, timeout: 1_000)
      assert %{status: :ready, model: "claude-sonnet-4"} = AcpSession.status(session)
    end

    test "non-string currentValue on the model option fails closed" do
      # The model option specifically must carry a bounded string currentValue;
      # a boolean there is rejected.
      response =
        {:ok,
         %{
           "configOptions" => [
             %{"id" => "fast", "currentValue" => true},
             %{"id" => "model", "currentValue" => true}
           ]
         }}

      session =
        start_model_session("any-model", model_responses: [response])

      assert :ok = AcpSession.await_ready(session, timeout: 1_000)

      assert {:error, {:model_selection_failed, {:model_not_confirmed, :missing_current_value}}} =
               AcpSession.create_session(session, timeout: 1_000)
    end

    test "missing currentValue on the model option fails closed" do
      response =
        {:ok,
         %{
           "configOptions" => [
             %{"id" => "fast", "currentValue" => true},
             %{"id" => "model"}
           ]
         }}

      session =
        start_model_session("any-model", model_responses: [response])

      assert :ok = AcpSession.await_ready(session, timeout: 1_000)

      assert {:error, {:model_selection_failed, {:model_not_confirmed, :missing_current_value}}} =
               AcpSession.create_session(session, timeout: 1_000)
    end

    test "option with missing id fails closed" do
      # The bounded walk requires every scanned option to carry a bounded string
      # id; an option missing the id field entirely is rejected.
      response =
        {:ok,
         %{
           "configOptions" => [
             %{"currentValue" => true},
             %{"id" => "model", "currentValue" => "any-model"}
           ]
         }}

      session =
        start_model_session("any-model", model_responses: [response])

      assert :ok = AcpSession.await_ready(session, timeout: 1_000)

      assert {:error, {:model_selection_failed, _reason}} =
               AcpSession.create_session(session, timeout: 1_000)
    end

    test "missing configOptions key fails closed" do
      session =
        start_model_session("any-model", model_responses: [{:ok, %{"unexpected" => "shape"}}])

      assert :ok = AcpSession.await_ready(session, timeout: 1_000)

      assert {:error, {:model_selection_failed, _reason}} =
               AcpSession.create_session(session, timeout: 1_000)
    end

    test "transient missing option then success (bounded retry)" do
      # First call: option not available; second call: confirmed
      session =
        start_model_session("retry-model",
          model_responses: [
            {:ok, %{"configOptions" => []}},
            model_confirmed_response("retry-model")
          ]
        )

      assert :ok = AcpSession.await_ready(session, timeout: 2_000)
      assert %{status: :ready, model: "retry-model"} = AcpSession.status(session)

      # create_session should succeed after retry confirms the model
      assert {:ok, _info} = AcpSession.create_session(session, timeout: 2_000)
    end

    test "bounded missing-option exhaustion fails closed" do
      # Always return empty configOptions — should exhaust retries
      # Need 4+ entries: 3 retries + 1 more so the default confirmed response is never reached
      session =
        start_model_session("exhaust-model",
          model_responses: [
            {:ok, %{"configOptions" => []}},
            {:ok, %{"configOptions" => []}},
            {:ok, %{"configOptions" => []}},
            {:ok, %{"configOptions" => []}}
          ]
        )

      assert :ok = AcpSession.await_ready(session, timeout: 1_000)

      assert {:error, {:model_selection_failed, _reason}} =
               AcpSession.create_session(session, timeout: 2_000)
    end

    test "timeout from set_config_option fails closed" do
      session =
        start_model_session("timeout-model", model_responses: [{:error, :timeout}])

      assert :ok = AcpSession.await_ready(session, timeout: 1_000)

      assert {:error, {:model_selection_failed, _reason}} =
               AcpSession.create_session(session, timeout: 1_000)
    end

    test "explicit create_session verifies model" do
      confirmed = model_confirmed_response("explicit-model")
      install_model_select_client(model_response_default: confirmed)

      {:ok, session} =
        AcpSession.start_link(
          provider: :test,
          model: "explicit-model",
          client_opts: [test_pid: self(), model_response_default: confirmed]
        )

      on_exit(fn -> safely_close_session(session) end)
      assert :ok = AcpSession.await_ready(session, timeout: 1_000)

      assert {:ok, _info} =
               AcpSession.create_session(session, timeout: 1_000)
    end

    test "lazy creation (send_message) verifies model" do
      session = start_model_session("lazy-model")
      assert :ok = AcpSession.await_ready(session, timeout: 1_000)

      # send_message triggers ensure_session → lazy creation → model verification
      assert {:ok, _result} =
               AcpSession.send_message(session, "hello", timeout: 5_000)
    end

    test "resume_session verifies model" do
      confirmed = model_confirmed_response("resume-model")
      install_model_select_client(model_response_default: confirmed)

      {:ok, session} =
        AcpSession.start_link(
          provider: :test,
          model: "resume-model",
          client_opts: [test_pid: self(), model_response_default: confirmed]
        )

      on_exit(fn -> safely_close_session(session) end)
      assert :ok = AcpSession.await_ready(session, timeout: 1_000)

      assert {:ok, _info} =
               AcpSession.resume_session(session, "resume-session-id", timeout: 1_000)

      assert %{status: :ready, session_id: "resume-session-id"} = AcpSession.status(session)
    end

    test "reconnect verifies model" do
      confirmed = model_confirmed_response("reconnect-model")
      install_model_select_client(model_response_default: confirmed)

      {:ok, session} =
        AcpSession.start_link(
          provider: :test,
          model: "reconnect-model",
          client_opts: [test_pid: self(), model_response_default: confirmed]
        )

      on_exit(fn -> safely_close_session(session) end)
      assert :ok = AcpSession.await_ready(session, timeout: 1_000)

      # Create a session first so there's a session_id to reconnect.
      assert {:ok, _info} =
               AcpSession.create_session(session, timeout: 1_000)

      state = :sys.get_state(session)
      assert is_binary(state.session_id)

      # Kill the client to trigger DOWN → maybe_reconnect.
      first_client = state.client
      assert is_pid(first_client)
      Process.exit(first_client, :kill)

      # The reconnect path reuses state.opts[:client_opts], which still carries
      # the confirmed response, so the new client reaches :ready.
      poll_reconnect_ready(session, first_client)

      final_state = :sys.get_state(session)
      assert final_state.status == :ready
      assert final_state.reconnect_attempted == true
      assert final_state.client != nil
      assert final_state.client != first_client

      reconnect_initialize_timeout =
        Agent.get(final_state.client, &Keyword.fetch!(&1, :initialize_timeout))

      assert reconnect_initialize_timeout in 1..4_500

      # The new client confirmed the model exactly once during reconnect.
      assert ModelSelectClient.set_config_option_count(final_state.client) == 1
    end

    test "model mismatch in resume fails closed" do
      mismatch =
        {:ok,
         %{
           "configOptions" => [
             %{"id" => "model", "currentValue" => "wrong-model"}
           ]
         }}

      install_model_select_client(model_responses: [mismatch])

      {:ok, session} =
        AcpSession.start_link(
          provider: :test,
          model: "requested-model",
          client_opts: [test_pid: self(), model_responses: [mismatch]]
        )

      on_exit(fn -> safely_close_session(session) end)
      assert :ok = AcpSession.await_ready(session, timeout: 1_000)

      assert {:error, {:model_selection_failed, _reason}} =
               AcpSession.resume_session(session, "some-session", timeout: 1_000)
    end

    test "model mismatch in create_session fails closed" do
      mismatch =
        {:ok,
         %{
           "configOptions" => [
             %{"id" => "model", "currentValue" => "wrong-model"}
           ]
         }}

      install_model_select_client(model_responses: [mismatch])

      {:ok, session} =
        AcpSession.start_link(
          provider: :test,
          model: "requested-model",
          client_opts: [test_pid: self(), model_responses: [mismatch]]
        )

      on_exit(fn -> safely_close_session(session) end)
      assert :ok = AcpSession.await_ready(session, timeout: 1_000)

      assert {:error, {:model_selection_failed, _reason}} =
               AcpSession.create_session(session, timeout: 1_000)
    end

    test "exact confirmation makes exactly one set_config_option call" do
      session = start_model_session("count-model")
      assert :ok = AcpSession.await_ready(session, timeout: 1_000)

      assert {:ok, _info} = AcpSession.create_session(session, timeout: 1_000)

      state = :sys.get_state(session)
      client = state.client
      assert ModelSelectClient.set_config_option_count(client) == 1
    end

    test "transient retry makes exactly two set_config_option calls" do
      session =
        start_model_session("retry-count-model",
          model_responses: [
            {:ok, %{"configOptions" => []}},
            model_confirmed_response("retry-count-model")
          ]
        )

      assert :ok = AcpSession.await_ready(session, timeout: 1_000)

      assert {:ok, _info} = AcpSession.create_session(session, timeout: 2_000)

      state = :sys.get_state(session)
      client = state.client
      assert ModelSelectClient.set_config_option_count(client) == 2
    end

    test "exhausted retries makes N+1 set_config_option calls (initial + N retries)" do
      max_retries = 3

      responses =
        for _ <- 1..(max_retries + 1),
            do: {:ok, %{"configOptions" => []}}

      session = start_model_session("exhaust-count-model", model_responses: responses)
      assert :ok = AcpSession.await_ready(session, timeout: 1_000)

      assert {:error, {:model_selection_failed, _reason}} =
               AcpSession.create_session(session, timeout: 3_000)

      state = :sys.get_state(session)
      client = state.client

      # 1 initial + max_retries retries = max_retries + 1
      assert ModelSelectClient.set_config_option_count(client) == max_retries + 1
    end

    test "resume model failure transitions to :error and clears session_id" do
      mismatch =
        {:ok,
         %{
           "configOptions" => [
             %{"id" => "model", "currentValue" => "wrong-model"}
           ]
         }}

      install_model_select_client(model_responses: [mismatch])

      {:ok, session} =
        AcpSession.start_link(
          provider: :test,
          model: "requested-model",
          client_opts: [test_pid: self(), model_responses: [mismatch]]
        )

      on_exit(fn -> safely_close_session(session) end)
      assert :ok = AcpSession.await_ready(session, timeout: 1_000)

      :sys.replace_state(session, fn s -> %{s | last_session_id: "prior-session"} end)

      assert {:error, {:model_selection_failed, _reason}} =
               AcpSession.resume_session(session, "new-session", timeout: 1_000)

      status = AcpSession.status(session)
      assert status.status == :error
      assert status.session_id == nil
    end

    test "send_message blocked after create_session model failure" do
      mismatch =
        {:ok,
         %{
           "configOptions" => [
             %{"id" => "model", "currentValue" => "wrong-model"}
           ]
         }}

      session =
        start_model_session("create-fail-send", model_responses: [mismatch])

      assert :ok = AcpSession.await_ready(session, timeout: 1_000)

      assert {:error, {:model_selection_failed, _reason}} =
               AcpSession.create_session(session, timeout: 1_000)

      # Session is now in :error — session_id and last_session_id are cleared,
      # send_message is blocked.
      state = :sys.get_state(session)
      assert state.status == :error
      assert state.session_id == nil
      assert state.last_session_id == nil

      assert {:error, {:not_ready, :error}} =
               AcpSession.send_message(session, "hello", timeout: 1_000)
    end

    test "send_message after resume model failure returns error" do
      mismatch =
        {:ok,
         %{
           "configOptions" => [
             %{"id" => "model", "currentValue" => "wrong-model"}
           ]
         }}

      install_model_select_client(model_responses: [mismatch])

      {:ok, session} =
        AcpSession.start_link(
          provider: :test,
          model: "requested-model",
          client_opts: [test_pid: self(), model_responses: [mismatch]]
        )

      on_exit(fn -> safely_close_session(session) end)
      assert :ok = AcpSession.await_ready(session, timeout: 1_000)

      assert {:error, {:model_selection_failed, _reason}} =
               AcpSession.resume_session(session, "some-session", timeout: 1_000)

      # Session is now in :error — send_message should fail
      assert {:error, {:not_ready, :error}} =
               AcpSession.send_message(session, "hello", timeout: 1_000)
    end

    test "oversized option id scalar fails closed" do
      oversized_id = String.duplicate("x", 300)

      response =
        {:ok,
         %{
           "configOptions" => [
             %{"id" => oversized_id, "currentValue" => "some-model"}
           ]
         }}

      session =
        start_model_session("any-model", model_responses: [response])

      assert :ok = AcpSession.await_ready(session, timeout: 1_000)

      assert {:error, {:model_selection_failed, _reason}} =
               AcpSession.create_session(session, timeout: 1_000)
    end

    test "oversized option currentValue scalar fails closed" do
      oversized_value = String.duplicate("y", 300)

      response =
        {:ok,
         %{
           "configOptions" => [
             %{"id" => "model", "currentValue" => oversized_value}
           ]
         }}

      session =
        start_model_session("any-model", model_responses: [response])

      assert :ok = AcpSession.await_ready(session, timeout: 1_000)

      assert {:error, {:model_selection_failed, _reason}} =
               AcpSession.create_session(session, timeout: 1_000)
    end

    test "expired deadline prevents any post-deadline RPC" do
      session = start_model_session("deadline-model")
      assert :ok = AcpSession.await_ready(session, timeout: 1_000)

      # Verify pre_rpc_deadline_check rejects expired deadlines at the unit level.
      # The public create_session path recomputes deadlines via start_deadline,
      # so we test the check directly by calling select_and_confirm_model with
      # opts that carry an already-expired :deadline_ms.
      expired_opts = [deadline_ms: System.monotonic_time(:millisecond) - 1000]
      state = :sys.get_state(session)
      sid = state.session_id || "test-session"
      client = state.client

      result = AcpSession.select_and_confirm_model(client, sid, "deadline-model", expired_opts)

      assert {:error, :deadline_exceeded} = result
      assert ModelSelectClient.set_config_option_count(client) == 0
    end

    test "invalid model string (non-binary) fails before RPC" do
      client_opts = install_model_select_client(client_opts: [])

      {:ok, session} =
        AcpSession.start_link(
          provider: :test,
          model: :not_a_string,
          client_opts: client_opts
        )

      on_exit(fn -> safely_close_session(session) end)
      assert :ok = AcpSession.await_ready(session, timeout: 1_000)

      assert {:error, {:model_selection_failed, _reason}} =
               AcpSession.create_session(session, timeout: 1_000)

      state = :sys.get_state(session)
      client = state.client
      assert ModelSelectClient.set_config_option_count(client) == 0
    end

    test "oversized model string (257 bytes) fails before RPC" do
      oversized_model = String.duplicate("x", 257)

      client_opts = install_model_select_client(client_opts: [])

      {:ok, session} =
        AcpSession.start_link(
          provider: :test,
          model: oversized_model,
          client_opts: client_opts
        )

      on_exit(fn -> safely_close_session(session) end)
      assert :ok = AcpSession.await_ready(session, timeout: 1_000)

      assert {:error, {:model_selection_failed, _reason}} =
               AcpSession.create_session(session, timeout: 1_000)

      state = :sys.get_state(session)
      client = state.client
      assert ModelSelectClient.set_config_option_count(client) == 0
    end

    test "atom-key config response is rejected (canonical string-key only)" do
      # Atom-key response is NOT the canonical format and must be rejected.
      atom_response = %{configOptions: [%{id: :model, currentValue: "any-model"}]}

      install_model_select_client(model_responses: [atom_response])

      {:ok, session} =
        AcpSession.start_link(
          provider: :test,
          model: "any-model",
          client_opts: [test_pid: self(), model_responses: [atom_response]]
        )

      on_exit(fn -> safely_close_session(session) end)
      assert :ok = AcpSession.await_ready(session, timeout: 1_000)

      # create_session calls set_config_option, gets atom response,
      # verify_model_response rejects it (no "configOptions" key in map).
      assert {:error, {:model_selection_failed, _reason}} =
               AcpSession.create_session(session, timeout: 1_000)
    end

    test "improper list in configOptions fails closed" do
      # Build a response with an improper tail: [head | non_list].
      response = {:ok, %{"configOptions" => [%{"id" => "model"} | "not-a-list"]}}
      session = start_model_session("improper-model", model_responses: [response])

      assert :ok = AcpSession.await_ready(session, timeout: 1_000)

      assert {:error, {:model_selection_failed, _reason}} =
               AcpSession.create_session(session, timeout: 1_000)

      state = :sys.get_state(session)
      client = state.client
      assert ModelSelectClient.set_config_option_count(client) == 1
    end

    test "deeply nested configOptions exceeds budget" do
      # Build a deeply nested map that exceeds max_depth=8.
      deep_value =
        Enum.reduce(1..20, "leaf", fn _i, acc -> %{"nested" => acc} end)

      response =
        {:ok,
         %{
           "configOptions" => [
             %{"id" => "model", "currentValue" => "any-model", "meta" => deep_value}
           ]
         }}

      session = start_model_session("deep-model", model_responses: [response])

      assert :ok = AcpSession.await_ready(session, timeout: 1_000)

      assert {:error, {:model_selection_failed, _reason}} =
               AcpSession.create_session(session, timeout: 1_000)
    end

    test "empty string model is rejected (not no-op)" do
      client_opts = install_model_select_client(client_opts: [])

      {:ok, session} =
        AcpSession.start_link(
          provider: :test,
          model: "",
          client_opts: client_opts
        )

      on_exit(fn -> safely_close_session(session) end)
      assert :ok = AcpSession.await_ready(session, timeout: 1_000)

      assert {:error, {:model_selection_failed, _reason}} =
               AcpSession.create_session(session, timeout: 1_000)

      state = :sys.get_state(session)
      client = state.client
      assert ModelSelectClient.set_config_option_count(client) == 0
    end

    test "blank model string (whitespace only) fails before RPC" do
      client_opts = install_model_select_client(client_opts: [])

      {:ok, session} =
        AcpSession.start_link(
          provider: :test,
          model: "   ",
          client_opts: client_opts
        )

      on_exit(fn -> safely_close_session(session) end)
      assert :ok = AcpSession.await_ready(session, timeout: 1_000)

      assert {:error, {:model_selection_failed, _reason}} =
               AcpSession.create_session(session, timeout: 1_000)

      state = :sys.get_state(session)
      client = state.client
      assert ModelSelectClient.set_config_option_count(client) == 0
    end

    test "model string with NUL byte fails before RPC" do
      client_opts = install_model_select_client(client_opts: [])

      {:ok, session} =
        AcpSession.start_link(
          provider: :test,
          model: "model\0hidden",
          client_opts: client_opts
        )

      on_exit(fn -> safely_close_session(session) end)
      assert :ok = AcpSession.await_ready(session, timeout: 1_000)

      assert {:error, {:model_selection_failed, _reason}} =
               AcpSession.create_session(session, timeout: 1_000)

      state = :sys.get_state(session)
      client = state.client
      assert ModelSelectClient.set_config_option_count(client) == 0
    end

    test "model string with tab byte fails before RPC" do
      client_opts = install_model_select_client(client_opts: [])

      {:ok, session} =
        AcpSession.start_link(
          provider: :test,
          model: "model\x09tab",
          client_opts: client_opts
        )

      on_exit(fn -> safely_close_session(session) end)
      assert :ok = AcpSession.await_ready(session, timeout: 1_000)

      assert {:error, {:model_selection_failed, _reason}} =
               AcpSession.create_session(session, timeout: 1_000)

      state = :sys.get_state(session)
      client = state.client
      assert ModelSelectClient.set_config_option_count(client) == 0
    end

    test "model string with newline byte fails before RPC" do
      client_opts = install_model_select_client(client_opts: [])

      {:ok, session} =
        AcpSession.start_link(
          provider: :test,
          model: "model\x0Anl",
          client_opts: client_opts
        )

      on_exit(fn -> safely_close_session(session) end)
      assert :ok = AcpSession.await_ready(session, timeout: 1_000)

      assert {:error, {:model_selection_failed, _reason}} =
               AcpSession.create_session(session, timeout: 1_000)

      state = :sys.get_state(session)
      client = state.client
      assert ModelSelectClient.set_config_option_count(client) == 0
    end

    test "model string with DEL byte fails before RPC" do
      client_opts = install_model_select_client(client_opts: [])

      {:ok, session} =
        AcpSession.start_link(
          provider: :test,
          model: "model\x7Fdel",
          client_opts: client_opts
        )

      on_exit(fn -> safely_close_session(session) end)
      assert :ok = AcpSession.await_ready(session, timeout: 1_000)

      assert {:error, {:model_selection_failed, _reason}} =
               AcpSession.create_session(session, timeout: 1_000)

      state = :sys.get_state(session)
      client = state.client
      assert ModelSelectClient.set_config_option_count(client) == 0
    end

    test "model string with invalid UTF-8 fails before RPC" do
      client_opts = install_model_select_client(client_opts: [])

      {:ok, session} =
        AcpSession.start_link(
          provider: :test,
          model: "model\xFF\xFE",
          client_opts: client_opts
        )

      on_exit(fn -> safely_close_session(session) end)
      assert :ok = AcpSession.await_ready(session, timeout: 1_000)

      assert {:error, {:model_selection_failed, _reason}} =
               AcpSession.create_session(session, timeout: 1_000)

      state = :sys.get_state(session)
      client = state.client
      assert ModelSelectClient.set_config_option_count(client) == 0
    end

    test "invalid deadline error propagates without wrapping through retry path" do
      # Exercise the public AcpSession.select_and_confirm_model/4 API directly
      # with an invalid deadline value. Timeout.deadline/1 returns
      # {:error, :invalid_deadline}, which pre_rpc_deadline_check/1 must surface
      # verbatim (no {:model_selection_failed, _} wrapping) and before any RPC.
      # send_message does NOT reselect a model on existing sessions, so the
      # public model-selection entrypoint is the only path that exercises the
      # retry helper's pre-RPC deadline guard.
      session = start_model_session("deadline-model")
      assert :ok = AcpSession.await_ready(session, timeout: 1_000)

      state = :sys.get_state(session)
      sid = state.session_id || "test-session"
      client = state.client

      opts = [deadline_ms: :not_a_number]

      result = AcpSession.select_and_confirm_model(client, sid, "deadline-model", opts)

      assert {:error, :invalid_deadline} = result
      assert ModelSelectClient.set_config_option_count(client) == 0
    end

    test "reconnect success reaches ready with model confirmation on new client" do
      confirmed = model_confirmed_response("reconnect-model")
      install_model_select_client(model_response_default: confirmed)

      {:ok, session} =
        AcpSession.start_link(
          provider: :test,
          model: "reconnect-model",
          client_opts: [test_pid: self(), model_response_default: confirmed]
        )

      on_exit(fn -> safely_close_session(session) end)
      assert :ok = AcpSession.await_ready(session, timeout: 1_000)

      assert {:ok, _info} =
               AcpSession.create_session(session, timeout: 1_000)

      # Establish last_session_id so maybe_reconnect will attempt a reconnect.
      :sys.replace_state(session, fn s -> %{s | last_session_id: "reconnect-target"} end)

      state = :sys.get_state(session)
      first_client = state.client
      assert is_pid(first_client)

      # Kill the client to trigger DOWN → maybe_reconnect
      Process.exit(first_client, :kill)

      # Poll until reconnect completes (deterministic — no broad sleep).
      poll_reconnect_ready(session, first_client)

      final_state = :sys.get_state(session)
      assert final_state.status == :ready
      assert final_state.client != nil
      assert final_state.client != first_client
      assert final_state.reconnect_attempted == true

      new_client = final_state.client
      assert ModelSelectClient.set_config_option_count(new_client) == 1
    end

    test "reconnect mismatch terminates client and session is unusable" do
      confirmed = model_confirmed_response("reconnect-mismatch-model")

      # Initial session uses a client that confirms the model.
      install_model_select_client(model_response_default: confirmed)

      {:ok, session} =
        AcpSession.start_link(
          provider: :test,
          model: "reconnect-mismatch-model",
          client_opts: [test_pid: self(), model_response_default: confirmed]
        )

      on_exit(fn -> safely_close_session(session) end)
      assert :ok = AcpSession.await_ready(session, timeout: 1_000)

      assert {:ok, _info} =
               AcpSession.create_session(session, timeout: 1_000)

      # Establish last_session_id so maybe_reconnect will attempt a reconnect.
      :sys.replace_state(session, fn s -> %{s | last_session_id: "reconnect-target"} end)

      state = :sys.get_state(session)
      first_client = state.client
      assert is_pid(first_client)

      # The reconnect path reads the client_opts stored in state.opts, NOT the
      # process dictionary / app env at the time the DOWN fires. Reinstalling
      # the fake client module above does not alter what the new client returns.
      # Mutate state.opts[:client_opts] directly so the reconnect's
      # start_acp_client receives the mismatch response.
      mismatch =
        {:ok,
         %{
           "configOptions" => [
             %{"id" => "model", "currentValue" => "wrong-model"}
           ]
         }}

      :sys.replace_state(session, fn s ->
        new_opts =
          Keyword.update(s.opts, :client_opts, [], fn co ->
            Keyword.put(co, :model_response_default, mismatch)
          end)

        %{s | opts: new_opts}
      end)

      # Kill the client to trigger DOWN → maybe_reconnect.
      Process.exit(first_client, :kill)

      # Poll until reconnect reaches the exact terminal :error state.
      poll_reconnect_terminal(session)

      final_state = :sys.get_state(session)
      assert final_state.status == :error
      assert final_state.session_id == nil
      assert final_state.last_session_id == nil
      assert final_state.client == nil
      assert final_state.client_monitor == nil

      # Session is broken: send_message is blocked.
      assert {:error, {:not_ready, :error}} =
               AcpSession.send_message(session, "hello", timeout: 1_000)
    end

    test "reconnect mismatch demonitors the failed new client (no orphan DOWN)" do
      # The reconnect path attaches a fresh client monitor before running
      # select_and_confirm_model/4. If model confirmation fails, the
      # new monitor must be demonitored with [:flush] before terminate_client/1
      # so no {:DOWN, ^new_monitor, ...} remains in the mailbox. Otherwise the
      # DOWN arrives after the error branch has nilled state.client and falls
      # through to the catch-all handle_info, surfacing as an "unexpected
      # message" debug log. This test proves the lifecycle is closed.
      previous_level = Logger.level()
      Logger.configure(level: :debug)

      on_exit(fn ->
        Logger.configure(level: previous_level)
      end)

      confirmed = model_confirmed_response("reconnect-orphan-model")

      install_model_select_client(model_response_default: confirmed)

      {:ok, session} =
        AcpSession.start_link(
          provider: :test,
          model: "reconnect-orphan-model",
          client_opts: [test_pid: self(), model_response_default: confirmed]
        )

      on_exit(fn -> safely_close_session(session) end)
      assert :ok = AcpSession.await_ready(session, timeout: 1_000)

      assert {:ok, _info} = AcpSession.create_session(session, timeout: 1_000)

      :sys.replace_state(session, fn s -> %{s | last_session_id: "reconnect-target"} end)

      state = :sys.get_state(session)
      first_client = state.client

      mismatch =
        {:ok,
         %{
           "configOptions" => [
             %{"id" => "model", "currentValue" => "wrong-model"}
           ]
         }}

      :sys.replace_state(session, fn s ->
        new_opts =
          Keyword.update(s.opts, :client_opts, [], fn co ->
            Keyword.put(co, :model_response_default, mismatch)
          end)

        %{s | opts: new_opts}
      end)

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          Process.exit(first_client, :kill)

          poll_reconnect_terminal(session)

          # Give any orphan DOWN a generous window to arrive and (without the
          # fix) be logged by the catch-all handler.
          Process.sleep(100)
        end)

      final_state = :sys.get_state(session)
      assert final_state.status == :error
      assert final_state.client == nil
      assert final_state.client_monitor == nil
      assert final_state.session_id == nil
      assert final_state.last_session_id == nil

      refute log =~ "unexpected message",
             "orphan DOWN reached the catch-all handler:\n#{log}"
    end
  end
end
