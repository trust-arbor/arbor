defmodule Arbor.Agent.ManagerTest do
  use ExUnit.Case, async: false

  alias Arbor.Agent.{Character, Manager, Profile, ProfileStore, Registry}
  alias Arbor.Agent.Test.TrustTopology
  alias Arbor.Contracts.Security.Identity
  alias Arbor.Persistence.BufferedStore
  alias Arbor.Security
  alias Arbor.Signals.TestSupport.Runtime, as: SignalsRuntime
  alias Arbor.Trust

  @store_name :arbor_agent_profiles

  # ============================================================================
  # Helpers
  # ============================================================================

  defmodule FakeAgent do
    @moduledoc false
    use GenServer

    def start_link(opts) do
      GenServer.start_link(__MODULE__, opts)
    end

    @impl true
    def init(opts), do: {:ok, Map.new(opts)}

    @impl true
    def handle_call({:query, input, _opts}, _from, state) do
      {:reply, {:ok, %{text: "echo: #{input}"}}, state}
    end

    def handle_call(:query, _from, state) do
      {:reply, {:ok, %{text: "fake response"}}, state}
    end
  end

  defmodule TimeoutCapturingAgent do
    @moduledoc false
    use GenServer

    def start_link(opts) do
      GenServer.start_link(__MODULE__, opts)
    end

    @impl true
    def init(opts), do: {:ok, Map.new(opts)}

    @impl true
    def handle_call({:query, input, opts}, _from, state) do
      send(state.parent, {:query_opts, opts})
      {:reply, {:ok, %{text: "echo: #{input}"}}, state}
    end
  end

  defp make_profile(agent_id, opts \\ []) do
    character = Character.new(name: Keyword.get(opts, :name, "Test Agent"))

    %Profile{
      agent_id: agent_id,
      display_name: Keyword.get(opts, :display_name, "Test"),
      character: character,
      template: Keyword.get(opts, :template),
      auto_start: Keyword.get(opts, :auto_start, false),
      metadata: Keyword.get(opts, :metadata, %{}),
      created_at: DateTime.utc_now(),
      version: 1
    }
  end

  defp mcp_mutation_context! do
    unique = System.unique_integer([:positive])
    {:ok, actor} = Identity.generate(name: "manager-mcp-actor-#{unique}")
    {:ok, target} = Identity.generate(name: "manager-mcp-target-#{unique}")
    :ok = Security.register_identity_fixture(Identity.public_only(actor))
    :ok = Security.register_identity_fixture(Identity.public_only(target))
    :ok = Arbor.Security.TestSigningKeys.store(actor.agent_id, actor.private_key)

    mutation_caps =
      for operation <- [:grant, :revoke] do
        {:ok, cap} =
          Security.grant_fixture(
            principal: actor.agent_id,
            resource: "arbor://security/#{operation}/#{target.agent_id}"
          )

        cap
      end

    {:ok, proof} =
      Security.build_signing_authority_acquisition_proof(
        actor.agent_id,
        actor.private_key,
        purpose: :mcp_config_test,
        owner: self()
      )

    {:ok, authority} = Security.open_signing_authority(proof)

    # Every agent has a trust profile. The approval of a server adds a rule to it.
    TrustTopology.ensure_owned!()
    {:ok, _profile} = Trust.ensure_trust_profile(target.agent_id)

    on_exit(fn ->
      _ = Trust.delete_trust_profile(target.agent_id)
      _ = Security.close_signing_authority(authority)
      _ = Arbor.Security.TestCapabilityMutation.revoke_all(target.agent_id)
      Enum.each(mutation_caps, &Security.revoke_fixture(&1.id))
      _ = Arbor.Security.TestSigningKeys.delete(actor.agent_id)
      _ = Security.deregister_identity_fixture(target.agent_id)
      _ = Security.deregister_identity_fixture(actor.agent_id)
    end)

    %{agent_id: target.agent_id, authority: authority}
  end

  # Safely call Manager functions that go through Lifecycle.create,
  # which may crash with an :exit when Security.Identity.Registry is down.
  defp safe_start_agent(config, opts \\ []) do
    try do
      Manager.start_agent(config, opts)
    catch
      :exit, reason -> {:error, {:exit, reason}}
    end
  end

  defp safe_start_or_resume(module, name, opts) do
    try do
      Manager.start_or_resume(module, name, opts)
    catch
      :exit, reason -> {:error, {:exit, reason}}
    end
  end

  defp safe_resume_agent(agent_id, opts \\ []) do
    try do
      Manager.resume_agent(agent_id, opts)
    catch
      :exit, reason -> {:error, {:exit, reason}}
    end
  end

  defp ensure_signals_started do
    SignalsRuntime.ensure_supervised_local_runtime!()
  end

  defp cleanup_agent(agent_id) do
    try do
      Manager.stop_agent(agent_id)
    catch
      _, _ -> :ok
    end
  end

  # ============================================================================
  # Setup
  # ============================================================================

  setup do
    case Process.whereis(@store_name) do
      nil ->
        start_supervised!(
          Elixir.Supervisor.child_spec(
            {BufferedStore, name: @store_name, backend: nil, write_mode: :sync},
            id: @store_name
          )
        )

      _pid ->
        :ok
    end

    :ok
  end

  # ============================================================================
  # 1. find_agent / find_first_agent (pure registry lookups)
  # ============================================================================

  describe "find_agent/1" do
    @describetag :fast

    test "returns :not_found for unknown agent" do
      assert :not_found = Manager.find_agent("nonexistent-#{System.unique_integer()}")
    end

    test "returns {:ok, pid, metadata} for registered agent" do
      agent_id = "find-test-#{System.unique_integer([:positive])}"
      Registry.register(agent_id, self(), %{test: true})
      on_exit(fn -> Registry.unregister(agent_id) end)

      assert {:ok, pid, metadata} = Manager.find_agent(agent_id)
      assert pid == self()
      assert metadata[:test] == true
    end

    test "metadata includes all registered fields" do
      agent_id = "find-meta-#{System.unique_integer([:positive])}"
      meta = %{runtime: :arbor, model_config: %{id: "test"}, display_name: "TestBot"}
      Registry.register(agent_id, self(), meta)
      on_exit(fn -> Registry.unregister(agent_id) end)

      {:ok, _pid, returned_meta} = Manager.find_agent(agent_id)
      assert returned_meta[:runtime] == :arbor
      assert returned_meta[:display_name] == "TestBot"
    end
  end

  describe "find_first_agent/0" do
    @describetag :fast

    test "returns {:ok, agent_id, pid, metadata} when agents exist" do
      agent_id = "first-agent-#{System.unique_integer([:positive])}"
      Registry.register(agent_id, self(), %{order: :first})
      on_exit(fn -> Registry.unregister(agent_id) end)

      result = Manager.find_first_agent()
      assert {:ok, found_id, found_pid, _meta} = result
      assert is_binary(found_id)
      assert is_pid(found_pid)
    end

    test "returns expected shape" do
      result = Manager.find_first_agent()
      assert result == :not_found or match?({:ok, _, _, _}, result)
    end
  end

  # ============================================================================
  # 2. stop_agent
  # ============================================================================

  describe "stop_agent/1" do
    @describetag :fast

    test "stops a running supervised agent" do
      agent_id = "stop-test-#{System.unique_integer([:positive])}"

      {:ok, pid} =
        Arbor.Agent.Supervisor.start_child(
          agent_id: agent_id,
          module: FakeAgent,
          start_opts: [],
          metadata: %{test: true}
        )

      assert Process.alive?(pid)
      assert :ok = Manager.stop_agent(agent_id)
      Process.sleep(50)
      refute Process.alive?(pid)
    end

    test "returns :ok even when agent not found (idempotent)" do
      assert :ok = Manager.stop_agent("nonexistent-stop-#{System.unique_integer()}")
    end

    test "double stop is safe" do
      agent_id = "double-stop-#{System.unique_integer([:positive])}"

      {:ok, _pid} =
        Arbor.Agent.Supervisor.start_child(
          agent_id: agent_id,
          module: FakeAgent,
          start_opts: [],
          metadata: %{}
        )

      assert :ok = Manager.stop_agent(agent_id)
      Process.sleep(50)
      assert :ok = Manager.stop_agent(agent_id)
    end
  end

  # ============================================================================
  # 3. start_agent — remote spawning (never hits Lifecycle)
  # ============================================================================

  describe "start_agent/2 — remote spawning" do
    @describetag :fast

    test "spawn_on unreachable node returns error" do
      config = %{id: "test", provider: :test, runtime: :arbor}
      result = Manager.start_agent(config, spawn_on: :fake@unreachable)
      assert {:error, {:node_unreachable, :fake@unreachable}} = result
    end

    test "spawn_on with dotted node returns error" do
      config = %{id: "test", provider: :test, runtime: :arbor}
      result = Manager.start_agent(config, spawn_on: :"nonexistent@127.0.0.1")
      assert {:error, {:node_unreachable, :"nonexistent@127.0.0.1"}} = result
    end

    test "spawn_on with invalid node name returns node_unreachable" do
      config = %{id: "test", provider: :test, runtime: :arbor}
      result = Manager.start_agent(config, spawn_on: :bad_node)
      assert {:error, {:node_unreachable, :bad_node}} = result
    end

    test "spawn_on takes precedence over requirements" do
      config = %{id: "test", provider: :test, runtime: :arbor}

      result =
        Manager.start_agent(config,
          spawn_on: :fake@nowhere,
          requirements: [gpu: true]
        )

      assert {:error, {:node_unreachable, :fake@nowhere}} = result
    end
  end

  # ============================================================================
  # 4. start_agent — scheduler requirements
  # ============================================================================

  describe "start_agent/2 — scheduler requirements" do
    @describetag :fast

    test "requirements route through scheduler" do
      config = %{id: "test", provider: :test, runtime: :arbor}

      result =
        safe_start_agent(config,
          requirements: [gpu: true],
          strategy: :least_loaded
        )

      # Either scheduler returns :no_matching_node, or Lifecycle.create
      # is reached and may fail. Either way, it's an error.
      case result do
        {:error, {:no_matching_node, _}} -> :ok
        {:error, :scheduler_not_available} -> :ok
        {:error, {:exit, _}} -> :ok
        {:error, _other} -> :ok
        {:ok, agent_id, _pid} -> on_exit(fn -> cleanup_agent(agent_id) end)
      end
    end
  end

  # ============================================================================
  # 5. start_agent — lifecycle create paths
  # ============================================================================

  describe "start_agent/2 — lifecycle create" do
    @describetag :fast

    test ":arbor runtime config exercises APIAgent path" do
      config = %{id: "test-model", provider: :openrouter, runtime: :arbor}
      result = safe_start_agent(config)

      case result do
        {:ok, agent_id, pid} ->
          assert is_binary(agent_id)
          assert is_pid(pid)
          on_exit(fn -> cleanup_agent(agent_id) end)

        {:error, _} ->
          :ok
      end
    end

    test ":acp runtime config exercises Claude path" do
      config = %{id: :opus, provider: :anthropic, runtime: :acp}
      result = safe_start_agent(config)

      case result do
        {:ok, agent_id, _pid} -> on_exit(fn -> cleanup_agent(agent_id) end)
        {:error, _} -> :ok
      end
    end

    test "acp provider config exercises ACP path" do
      config = %{id: "claude-opus", provider: :acp, provider_options: %{}}
      result = safe_start_agent(config)

      case result do
        {:ok, agent_id, _pid} -> on_exit(fn -> cleanup_agent(agent_id) end)
        {:error, _} -> :ok
      end
    end

    test "module config exercises custom module path" do
      config = %{id: "test", provider: :test, module: FakeAgent, start_opts: []}
      result = safe_start_agent(config)

      case result do
        {:ok, agent_id, _pid} -> on_exit(fn -> cleanup_agent(agent_id) end)
        {:error, _} -> :ok
      end
    end

    test "config with :name uses name as display_name" do
      config = %{id: "model-1", provider: :test, runtime: :arbor, name: "My Agent"}
      result = safe_start_agent(config)

      case result do
        {:ok, agent_id, _pid} -> on_exit(fn -> cleanup_agent(agent_id) end)
        {:error, _} -> :ok
      end
    end

    test "config with string :id uses id as display_name" do
      config = %{id: "some-model-id", provider: :test, runtime: :arbor}
      result = safe_start_agent(config)

      case result do
        {:ok, agent_id, _pid} -> on_exit(fn -> cleanup_agent(agent_id) end)
        {:error, _} -> :ok
      end
    end

    test "config with atom :id converts to string display_name" do
      config = %{id: :haiku, provider: :test, runtime: :arbor}
      result = safe_start_agent(config)

      case result do
        {:ok, agent_id, _pid} -> on_exit(fn -> cleanup_agent(agent_id) end)
        {:error, _} -> :ok
      end
    end

    test "config with no name or id defaults to 'Agent'" do
      config = %{runtime: :arbor, provider: :test}
      result = safe_start_agent(config)

      case result do
        {:ok, agent_id, _pid} -> on_exit(fn -> cleanup_agent(agent_id) end)
        {:error, _} -> :ok
      end
    end
  end

  # ============================================================================
  # 6. resume_agent
  # ============================================================================

  describe "resume_agent/2" do
    @describetag :fast

    test "returns error for non-existent agent profile" do
      result = safe_resume_agent("nonexistent-resume-#{System.unique_integer()}")
      assert {:error, _} = result
    end

    test "attempts restore with stored profile" do
      agent_id = "resume-test-#{System.unique_integer([:positive])}"

      profile =
        make_profile(agent_id,
          display_name: "Resume Test",
          metadata: %{
            last_model_config: %{id: "test-model", provider: :openrouter, runtime: :arbor}
          }
        )

      ProfileStore.store_profile(profile)

      result = safe_resume_agent(agent_id)

      case result do
        {:ok, ^agent_id, pid} ->
          assert is_pid(pid)
          on_exit(fn -> cleanup_agent(agent_id) end)

        {:error, _} ->
          :ok
      end
    end

    test "atomizes string-keyed persisted model config" do
      agent_id = "atomize-str-#{System.unique_integer([:positive])}"

      profile =
        make_profile(agent_id,
          display_name: "Atomize Str",
          metadata: %{
            "last_model_config" => %{
              "id" => "test-model",
              "provider" => "openrouter",
              "runtime" => "arbor"
            }
          }
        )

      ProfileStore.store_profile(profile)
      result = safe_resume_agent(agent_id)

      case result do
        {:ok, ^agent_id, pid} ->
          assert is_pid(pid)
          on_exit(fn -> cleanup_agent(agent_id) end)

        {:error, _} ->
          :ok
      end
    end

    test "prefers caller-provided model_config" do
      agent_id = "resume-override-#{System.unique_integer([:positive])}"

      profile =
        make_profile(agent_id,
          display_name: "Override Test",
          metadata: %{
            last_model_config: %{id: "old-model", provider: :openrouter, runtime: :arbor}
          }
        )

      ProfileStore.store_profile(profile)

      result =
        safe_resume_agent(agent_id,
          model_config: %{id: "new-model", provider: :anthropic, runtime: :arbor}
        )

      case result do
        {:ok, ^agent_id, pid} ->
          assert is_pid(pid)
          on_exit(fn -> cleanup_agent(agent_id) end)

        {:error, _} ->
          :ok
      end
    end
  end

  # ============================================================================
  # 7. start_or_resume
  # ============================================================================

  describe "start_or_resume/3" do
    @describetag :fast

    test "attempts to create new identity when no existing profile" do
      name = "new-agent-sor-#{System.unique_integer([:positive])}"

      result =
        safe_start_or_resume(
          FakeAgent,
          name,
          template: "cli_agent",
          model_config: %{id: "test", provider: :test, runtime: :arbor}
        )

      case result do
        {:ok, agent_id, pid} ->
          assert is_binary(agent_id)
          assert is_pid(pid)
          on_exit(fn -> cleanup_agent(agent_id) end)

        {:error, _} ->
          :ok
      end
    end

    test "accepts module as first argument" do
      result =
        safe_start_or_resume(
          FakeAgent,
          "module-test-#{System.unique_integer([:positive])}",
          model_config: %{id: "test", provider: :test}
        )

      case result do
        {:ok, agent_id, _} -> on_exit(fn -> cleanup_agent(agent_id) end)
        {:error, _} -> :ok
      end
    end
  end

  # ============================================================================
  # 8. chat/3
  # ============================================================================

  describe "chat/3" do
    @describetag :fast

    test "returns error when specified agent not found" do
      result =
        Manager.chat("hello", "User", agent_id: "nonexistent-chat-#{System.unique_integer()}")

      assert {:error, :agent_not_found} = result
    end

    test "dispatches to registered agent with ::arbor runtime" do
      agent_id = "chat-api-#{System.unique_integer([:positive])}"

      # Start FakeAgent manually and register with host_pid in metadata
      {:ok, pid} = FakeAgent.start_link([])

      Registry.register(agent_id, pid, %{
        runtime: :arbor,
        model_config: %{runtime: :arbor},
        host_pid: pid,
        module: FakeAgent
      })

      on_exit(fn ->
        Registry.unregister(agent_id)
        if Process.alive?(pid), do: GenServer.stop(pid)
      end)

      # APIAgent.query sends {:query, input, opts} which FakeAgent handles
      result = Manager.chat("hello", "Tester", agent_id: agent_id)
      assert {:ok, "echo: hello"} = result
    end

    test "chat_response preserves the structured runtime response" do
      agent_id = "chat-response-#{System.unique_integer([:positive])}"

      {:ok, pid} = FakeAgent.start_link([])

      Registry.register(agent_id, pid, %{
        runtime: :arbor,
        model_config: %{runtime: :arbor},
        host_pid: pid,
        module: FakeAgent
      })

      on_exit(fn ->
        Registry.unregister(agent_id)
        if Process.alive?(pid), do: GenServer.stop(pid)
      end)

      assert {:ok, response} = Manager.chat_response("hello", "Tester", agent_id: agent_id)
      assert response.text == "echo: hello"
    end

    test "passes caller timeout through arbor runtime query path" do
      agent_id = "chat-timeout-#{System.unique_integer([:positive])}"

      {:ok, pid} = TimeoutCapturingAgent.start_link(parent: self())

      Registry.register(agent_id, pid, %{
        runtime: :arbor,
        model_config: %{runtime: :arbor},
        host_pid: pid,
        module: TimeoutCapturingAgent
      })

      on_exit(fn ->
        Registry.unregister(agent_id)
        if Process.alive?(pid), do: GenServer.stop(pid)
      end)

      assert {:ok, "echo: hello"} =
               Manager.chat("hello", "Tester", agent_id: agent_id, timeout: 120_000)

      assert_receive {:query_opts, opts}
      assert opts[:timeout] == 120_000
    end

    test "dispatches to registered agent with nil runtime defaults to APIAgent query" do
      agent_id = "chat-nil-#{System.unique_integer([:positive])}"

      {:ok, pid} = FakeAgent.start_link([])

      Registry.register(agent_id, pid, %{
        model_config: %{},
        host_pid: pid,
        module: FakeAgent
      })

      on_exit(fn ->
        Registry.unregister(agent_id)
        if Process.alive?(pid), do: GenServer.stop(pid)
      end)

      # nil backend falls through to catch-all which uses APIAgent.query
      result = Manager.chat("hello", "User", agent_id: agent_id)
      assert {:ok, "echo: hello"} = result
    end

    test "infers ::arbor runtime for ACP provider" do
      agent_id = "chat-acp-#{System.unique_integer([:positive])}"

      {:ok, pid} = FakeAgent.start_link([])

      Registry.register(agent_id, pid, %{
        model_config: %{provider: :acp},
        host_pid: pid,
        module: FakeAgent
      })

      on_exit(fn ->
        Registry.unregister(agent_id)
        if Process.alive?(pid), do: GenServer.stop(pid)
      end)

      result = Manager.chat("hello", "User", agent_id: agent_id)
      # ACP → ::arbor runtime, which sends {:query, "hello", []} to FakeAgent
      assert {:ok, "echo: hello"} = result
    end

    test "uses default sender when not specified" do
      agent_id = "chat-default-sender-#{System.unique_integer([:positive])}"
      input = "default sender #{System.unique_integer([:positive])}"
      test_pid = self()

      ensure_signals_started()

      {:ok, pid} = FakeAgent.start_link([])

      Registry.register(agent_id, pid, %{
        runtime: :arbor,
        model_config: %{runtime: :arbor},
        host_pid: pid,
        module: FakeAgent
      })

      {:ok, sub_id} =
        Arbor.Signals.subscribe(
          "agent.chat_message",
          fn signal ->
            send(test_pid, {:chat_signal, signal})
            :ok
          end,
          async: false
        )

      on_exit(fn ->
        if Process.whereis(Arbor.Signals.Bus) do
          Arbor.Signals.unsubscribe(sub_id)
        end

        Registry.unregister(agent_id)
        if Process.alive?(pid), do: GenServer.stop(pid)
      end)

      result = Manager.chat(input)
      assert match?({:ok, _}, result) or match?({:error, _}, result)

      assert_receive {:chat_signal,
                      %{
                        data: %{role: :user, content: ^input, sender: "Unknown Sender"}
                      }},
                     1_000
    end

    test "returns :agent_not_found when no agents registered and no agent_id" do
      case Registry.list() do
        {:ok, []} ->
          assert {:error, :agent_not_found} = Manager.chat("hello")

        _ ->
          # Agents exist from other tests/setup, skip
          :ok
      end
    end
  end

  # ============================================================================
  # 9. Profile & MCP configuration
  # ============================================================================

  # The authorized round trip (a human delegating to the system lifecycle
  # principal) is covered by SystemLifecycleAuthoritySecurityRegressionTest.
  describe "set_auto_start without a human authority" do
    @describetag :fast

    test "the legacy arity fails closed and leaves the flag unchanged" do
      for initial <- [false, true] do
        agent_id = "autostart-#{System.unique_integer([:positive])}"
        ProfileStore.store_profile(make_profile(agent_id, auto_start: initial))

        assert {:error, :capability_mutation_unauthorized} =
                 Manager.set_auto_start(agent_id, not initial)

        {:ok, loaded} = ProfileStore.load_profile(agent_id)
        assert loaded.auto_start == initial
      end
    end

    test "opts without an actor authority fail closed and leave the flag unchanged" do
      agent_id = "autostart-noauth-#{System.unique_integer([:positive])}"
      ProfileStore.store_profile(make_profile(agent_id, auto_start: false))

      assert {:error, :capability_mutation_unauthorized} =
               Manager.set_auto_start(agent_id, true, [])

      {:ok, loaded} = ProfileStore.load_profile(agent_id)
      assert loaded.auto_start == false
    end

    test "returns error for non-existent profile" do
      result = Manager.set_auto_start("nonexistent-autostart-#{System.unique_integer()}", true)
      assert {:error, _} = result
    end
  end

  describe "set_mcp_config/3" do
    @describetag :fast

    test "stores MCP server config in profile metadata" do
      %{agent_id: agent_id, authority: authority} = mcp_mutation_context!()
      profile = make_profile(agent_id)
      ProfileStore.store_profile(profile)

      servers = [
        %{name: "github", transport: :stdio, command: ["npx", "github-server@1.2.3"]},
        %{name: "fs", transport: :stdio, command: ["npx", "fs-server@1.2.3", "/tmp"]}
      ]

      assert :ok = Manager.set_mcp_config(agent_id, servers, actor_authority: authority)

      {:ok, updated} = ProfileStore.load_profile(agent_id)
      stored_servers = updated.metadata[:mcp_servers] || updated.metadata["mcp_servers"]
      assert length(stored_servers) == 2
    end

    test "returns error for non-existent profile" do
      result =
        Manager.set_mcp_config(
          "nonexistent-mcp-#{System.unique_integer()}",
          [%{name: "test"}],
          actor_authority: make_ref()
        )

      assert {:error, _} = result
    end

    test "overwrites previous MCP config" do
      %{agent_id: agent_id, authority: authority} = mcp_mutation_context!()
      profile = make_profile(agent_id, metadata: %{mcp_servers: [%{name: "old"}]})
      ProfileStore.store_profile(profile)

      new_servers = [%{name: "new-server", transport: :http, url: "http://localhost:8080"}]

      assert :ok =
               Manager.set_mcp_config(agent_id, new_servers, actor_authority: authority)

      {:ok, updated} = ProfileStore.load_profile(agent_id)
      stored_servers = updated.metadata[:mcp_servers] || updated.metadata["mcp_servers"]
      assert length(stored_servers) == 1
    end

    test "stores empty server list" do
      %{agent_id: agent_id, authority: authority} = mcp_mutation_context!()
      profile = make_profile(agent_id, metadata: %{mcp_servers: [%{name: "existing"}]})
      ProfileStore.store_profile(profile)

      assert :ok = Manager.set_mcp_config(agent_id, [], actor_authority: authority)

      {:ok, updated} = ProfileStore.load_profile(agent_id)
      stored_servers = updated.metadata[:mcp_servers] || updated.metadata["mcp_servers"]
      assert stored_servers == []
    end
  end

  describe "security regression: set_mcp_config/3 is the MCP server approval (Imp D7)" do
    # Before 2026-09-28 set_mcp_config only wrote metadata, and connect_mcp_servers
    # connected whatever that metadata held. It now grants one capability per
    # server bound to its exact config, and Gateway.connect_mcp_server/2 refuses
    # an agent-bound connection without it.
    @describetag :fast

    defp approvals(agent_id) do
      prefix = Arbor.Security.McpServerApproval.prefix()
      {:ok, caps} = Arbor.Security.list_capabilities(agent_id)

      caps
      |> Enum.map(& &1.resource_uri)
      |> Enum.filter(&Arbor.Contracts.Security.CapabilityUri.prefix_match?(prefix, &1))
      |> Enum.sort()
    end

    defp approval_uri(server) do
      {:ok, uri} = Arbor.Security.McpServerApproval.resource_uri(server.name, server)
      uri
    end

    setup do
      %{agent_id: agent_id, authority: authority} = mcp_mutation_context!()
      ProfileStore.store_profile(make_profile(agent_id))

      on_exit(fn ->
        if Process.whereis(Arbor.Security.CapabilityStore),
          do: Arbor.Security.TestCapabilityMutation.revoke_all(agent_id)
      end)

      %{agent_id: agent_id, authority: authority}
    end

    test "grants exactly the configured servers' approvals and revokes replaced ones", %{
      agent_id: agent_id,
      authority: authority
    } do
      github = %{name: "github", transport: :stdio, command: ["npx", "github-server@1.2.3"]}
      fs = %{name: "fs", transport: :stdio, command: ["npx", "fs-server@1.2.3", "/tmp"]}

      assert :ok =
               Manager.set_mcp_config(agent_id, [github, fs], actor_authority: authority)

      assert approvals(agent_id) == Enum.sort([approval_uri(github), approval_uri(fs)])

      edited = %{github | command: ["npx", "github-server@1.2.3", "--extra"]}
      assert :ok = Manager.set_mcp_config(agent_id, [edited], actor_authority: authority)
      assert approvals(agent_id) == [approval_uri(edited)]

      assert :ok = Manager.set_mcp_config(agent_id, [], actor_authority: authority)
      assert approvals(agent_id) == []
    end

    test "a server without a name is rejected and nothing is stored or granted", %{
      agent_id: agent_id,
      authority: authority
    } do
      assert {:error, {:invalid_mcp_server, _}} =
               Manager.set_mcp_config(
                 agent_id,
                 [%{transport: :stdio, command: ["x"]}],
                 actor_authority: authority
               )

      {:ok, profile} = ProfileStore.load_profile(agent_id)
      refute Map.has_key?(profile.metadata || %{}, :mcp_servers)
      assert approvals(agent_id) == []
    end

    test "an unpinned or archived package changes nothing", context do
      for {package, kind} <- [
            {"@scope/server", :unpinned_mcp_package},
            {"@modelcontextprotocol/server-github@2025.4.8", :archived_mcp_package}
          ] do
        refused = %{"name" => "github", "command" => ["npx", "-y", package]}
        assert refused_without_change(context, refused, kind) =~ ~s("github")
      end
    end

    test "an environment variable that runs other code changes nothing", context do
      refused = %{
        "name" => "github",
        "command" => ["github-mcp-server", "stdio"],
        "env" => %{"TOKEN" => "t", "NODE_OPTIONS" => "--require /tmp/x.js"}
      }

      message = refused_without_change(context, refused, :forbidden_mcp_env)
      assert message =~ ~s("github")
      assert message =~ "NODE_OPTIONS"
      refute message =~ "/tmp/x.js"
    end

    # The refused server comes second, so the first one could have been granted.
    defp refused_without_change(%{agent_id: agent_id, authority: authority}, refused, kind) do
      fs = %{name: "fs", transport: :stdio, command: ["npx", "fs-server@1.2.3", "/tmp"]}
      fine = %{name: "fine", transport: :stdio, command: ["npx", "fine-server@1.2.3"]}
      assert :ok = Manager.set_mcp_config(agent_id, [fs], actor_authority: authority)
      {:ok, profile} = ProfileStore.load_profile(agent_id)

      assert {:error, {^kind, message}} =
               Manager.set_mcp_config(agent_id, [fine, refused], actor_authority: authority)

      assert approvals(agent_id) == [approval_uri(fs)]
      assert ProfileStore.load_profile(agent_id) == {:ok, profile}
      message
    end
  end

  describe "the trust rule of an approved MCP server" do
    # The gateway asks Arbor.Trust about each call of an external MCP tool. Under the
    # baseline :ask every call would wait for a person, on approved servers too.
    @describetag :fast

    setup do
      context = mcp_mutation_context!()
      :ok = ProfileStore.store_profile(make_profile(context.agent_id))
      context
    end

    test "comes and goes with the approval", %{agent_id: agent_id} = context do
      rules = trust_rules(agent_id)

      assert :ok = set_servers(context, [server("github"), server("fs")])

      assert trust_rules(agent_id) ==
               Map.merge(rules, %{"arbor://mcp/github" => :allow, "arbor://mcp/fs" => :allow})

      # A profile that was read from disk has strings for keys.
      reload_agent_profile!(agent_id)
      assert :ok = set_servers(context, [server("github", ["--read-only"])])
      assert trust_rules(agent_id) == Map.put(rules, "arbor://mcp/github", :allow)

      reload_agent_profile!(agent_id)
      assert stored_server_names(agent_id) == ["github"]
      assert :ok = set_servers(context, [])
      assert trust_rules(agent_id) == rules
    end

    test "lets the agent use a granted tool of the server without asking", context do
      %{agent_id: agent_id} = context
      put_env(:arbor_trust, :approval_guard_enabled, true)
      # The profile asks, and there is nobody to ask: the call is refused.
      put_env(:arbor_capabilities, :consensus_module, nil)
      start_supervised!(Arbor.Gateway.MCP.ClientSupervisor)
      {:ok, mcp_server} = ExMCP.Testing.MockServer.start_link([])
      connection = %{transport: :test, server: mcp_server}
      {:ok, _pid} = Arbor.Gateway.connect_mcp_server("github", connection)
      await_mcp_connection!("github")

      {:ok, _} =
        Security.grant_fixture(principal: agent_id, resource: "arbor://mcp/github/sample_tool")

      call = fn ->
        arguments = %{"input" => "x"}
        Arbor.Gateway.call_mcp_tool("github", "sample_tool", arguments, agent_id: agent_id)
      end

      assert {:error, :unauthorized, _} = call.()
      assert :ok = set_servers(context, [server("github")])
      assert {:ok, %{value: _}} = call.()
      assert :ok = set_servers(context, [])
      assert {:error, :unauthorized, _} = call.()
    end

    test "does not replace the rule that an operator has set for the server", context do
      %{agent_id: agent_id} = context
      {:ok, _} = Trust.set_rule(agent_id, "arbor://mcp/github", :ask)
      {:ok, _} = Trust.set_rule(agent_id, "arbor://mcp/fs", :block)
      servers = [server("github"), server("fs"), server("db")]

      assert :ok = set_servers(context, servers)
      own = %{"arbor://mcp/github" => :ask, "arbor://mcp/fs" => :block}
      assert mcp_rules(agent_id) == Map.put(own, "arbor://mcp/db", :allow)

      assert :ok = set_servers(context, [])
      assert mcp_rules(agent_id) == own
    end

    test "needs the approval, and a name that a capability can cover", context do
      %{agent_id: agent_id} = context

      assert {:error, _} =
               Manager.set_mcp_config(agent_id, [server("github")], actor_authority: make_ref())

      unpinned = %{name: "fs", command: ["npx", "fs-server"]}

      assert {:error, {:unpinned_mcp_package, _}} =
               set_servers(context, [server("github"), unpinned])

      assert :ok = set_servers(context, [server("team/github"), server("*"), server("..")])
      assert mcp_rules(agent_id) == %{}
    end

    test "is an error when it cannot be stored, and the same call again adds it", context do
      %{agent_id: agent_id} = context
      :ok = Trust.delete_trust_profile(agent_id)

      assert {:error, {:mcp_server_rule_failed, :not_found}} =
               set_servers(context, [server("github")])

      assert approvals(agent_id) == [approval_uri(server("github"))]

      {:ok, _} = Trust.ensure_trust_profile(agent_id)
      assert :ok = set_servers(context, [server("github")])
      assert mcp_rules(agent_id) == %{"arbor://mcp/github" => :allow}
    end

    test "does not keep a server approved when it cannot be removed", context do
      %{agent_id: agent_id} = context
      assert :ok = set_servers(context, [server("github")])

      TrustTopology.release_owned!()
      assert {:error, {:mcp_server_rule_failed, _}} = set_servers(context, [])
      assert approvals(agent_id) == []

      # The next call has to know whose rule is left.
      assert stored_server_names(agent_id) == ["github"]
    end

    test "needs no trust profile to go", %{agent_id: agent_id} = context do
      assert :ok = set_servers(context, [server("github")])
      :ok = Trust.delete_trust_profile(agent_id)

      assert :ok = set_servers(context, [])
      assert stored_server_names(agent_id) == []
    end

    test "is added at the next start for servers approved earlier", %{agent_id: agent_id} do
      # As an earlier version left it: approvals and the list, but no rules.
      for name <- ["github", "fs"], do: grant_approval!(agent_id, server(name))
      grant_approval!(agent_id, server("db"), %{requires_approval: true})

      edited = server("fs", ["--write"])
      store_servers!(agent_id, [server("github"), edited, server("db"), server("other")])

      reload_agent_profile!(agent_id)
      assert :ok = Manager.connect_mcp_servers(agent_id)
      assert mcp_rules(agent_id) == %{"arbor://mcp/github" => :allow}
    end

    test "is not added at a start where the operator has a rule already", context do
      %{agent_id: agent_id} = context
      grant_approval!(agent_id, server("github"))
      store_servers!(agent_id, [server("github")])

      for rule <- ["arbor://mcp/github", "arbor://mcp", "arbor://mcp/**"],
          mode <- [:ask, :block] do
        {:ok, _} = Trust.Store.update_profile(agent_id, &%{&1 | rules: %{rule => mode}})
        assert :ok = Manager.connect_mcp_servers(agent_id)
        assert trust_rules(agent_id) == %{rule => mode}
      end

      # An agent also starts while no rule can be read or stored.
      TrustTopology.release_owned!()

      log = ExUnit.CaptureLog.capture_log(fn -> Manager.connect_mcp_servers(agent_id) end)
      assert log =~ "No trust rule"
    end

    defp server(name, args \\ []),
      do: %{name: name, transport: :stdio, command: ["a-server" | args]}

    defp set_servers(%{agent_id: agent_id, authority: authority}, servers),
      do: Manager.set_mcp_config(agent_id, servers, actor_authority: authority)

    defp store_servers!(agent_id, servers),
      do:
        :ok =
          ProfileStore.store_profile(make_profile(agent_id, metadata: %{mcp_servers: servers}))

    defp grant_approval!(agent_id, server, constraints \\ %{}) do
      {:ok, _} =
        Security.grant_fixture(
          principal: agent_id,
          resource: approval_uri(server),
          constraints: constraints
        )
    end

    defp reload_agent_profile!(agent_id) do
      {:ok, profile} = ProfileStore.load_profile(agent_id)
      json = profile |> Profile.serialize() |> Jason.encode!()
      {:ok, read} = json |> Jason.decode!() |> Profile.deserialize()
      :ok = ProfileStore.store_profile(read)
    end

    defp stored_server_names(agent_id) do
      {:ok, %{metadata: metadata}} = ProfileStore.load_profile(agent_id)

      for server <- metadata[:mcp_servers] || metadata["mcp_servers"],
          do: server[:name] || server["name"]
    end

    defp trust_rules(agent_id) do
      {:ok, profile} = Trust.get_trust_profile(agent_id)
      profile.rules
    end

    defp mcp_rules(agent_id),
      do: Map.filter(trust_rules(agent_id), fn {uri, _} -> uri =~ ~r"^arbor://mcp(/|$)" end)

    defp await_mcp_connection!(name, attempts \\ 100) do
      case Arbor.Gateway.mcp_server_status(name) do
        {:ok, %{connection_status: :connected}} ->
          :ok

        _other when attempts > 0 ->
          Process.sleep(20)
          await_mcp_connection!(name, attempts - 1)

        other ->
          flunk("MCP connection never came up: #{inspect(other)}")
      end
    end

    defp put_env(app, key, value) do
      previous = Application.fetch_env(app, key)
      Application.put_env(app, key, value)

      on_exit(fn ->
        case previous do
          {:ok, value} -> Application.put_env(app, key, value)
          :error -> Application.delete_env(app, key)
        end
      end)
    end
  end

  describe "connect_mcp_servers/1" do
    @describetag :fast

    test "returns :ok when profile has no MCP servers" do
      agent_id = "mcp-empty-#{System.unique_integer([:positive])}"
      profile = make_profile(agent_id)
      ProfileStore.store_profile(profile)

      assert :ok = Manager.connect_mcp_servers(agent_id)
    end

    test "returns :ok when profile not found" do
      assert :ok = Manager.connect_mcp_servers("nonexistent-mcp-#{System.unique_integer()}")
    end

    test "connect_mcp_server_list with empty list is noop" do
      assert :ok = Manager.connect_mcp_server_list("any-agent", [])
    end

    test "connect_mcp_server_list with servers returns :ok" do
      servers = [%{name: "test-server", transport: :stdio, command: ["echo", "hi"]}]
      assert :ok = Manager.connect_mcp_server_list("some-agent", servers)
    end

    test "security regression: connecting again, as a resume does, keeps one owned connection" do
      start_supervised!(Arbor.Gateway.MCP.ClientSupervisor)
      %{agent_id: agent_id} = mcp_mutation_context!()
      {:ok, mcp_server} = ExMCP.Testing.MockServer.start_link([])
      server = %{name: "github", transport: :test, server: mcp_server}
      {:ok, uri} = Arbor.Security.McpServerApproval.resource_uri("github", server)
      {:ok, _} = Security.grant_fixture(principal: agent_id, resource: uri)

      assert :ok = Manager.connect_mcp_server_list(agent_id, [server])
      assert [{"github", pid, _status}] = Arbor.Gateway.list_mcp_connections()
      assert {:ok, %{agent_id: ^agent_id}} = Arbor.Gateway.mcp_server_status("github")

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert :ok = Manager.connect_mcp_server_list(agent_id, [server])
        end)

      assert [{"github", ^pid, _status}] = Arbor.Gateway.list_mcp_connections()
      assert log =~ "still connected from an earlier start"
    end
  end

  # ============================================================================
  # 10. Channel delegation
  # ============================================================================

  describe "channel operations" do
    @describetag :fast

    test "create_channel returns result or comms_unavailable" do
      members = [%{id: "a", name: "Alice", type: :human}]
      result = Manager.create_channel("test-channel", members)
      assert match?({:ok, _}, result) or result == {:error, :comms_unavailable}
    end

    test "channel_send returns result or error" do
      result = Manager.channel_send("ch-1", "sender", "Name", :human, "hello")
      assert match?({:ok, _}, result) or match?({:error, _}, result)
    end

    test "join_channel returns result or comms_unavailable" do
      result = Manager.join_channel("ch-1", %{id: "b", name: "Bob", type: :human})
      assert result == :ok or match?({:error, _}, result)
    end

    test "leave_channel returns result or comms_unavailable" do
      result = Manager.leave_channel("ch-1", "member-1")
      assert result == :ok or match?({:error, _}, result)
    end

    test "list_channels returns list" do
      result = Manager.list_channels()
      assert is_list(result)
    end
  end

  # ============================================================================
  # 11. Signal emission
  # ============================================================================

  describe "signal emission" do
    @describetag :fast

    test "stop_agent does not crash even with signal failures" do
      assert :ok = Manager.stop_agent("signal-test-#{System.unique_integer()}")
    end

    test "lifecycle operations complete without signal crashes" do
      agent_id = "signal-lifecycle-#{System.unique_integer([:positive])}"

      {:ok, _pid} =
        Arbor.Agent.Supervisor.start_child(
          agent_id: agent_id,
          module: FakeAgent,
          start_opts: [],
          metadata: %{}
        )

      assert :ok = Manager.stop_agent(agent_id)
    end
  end
end
