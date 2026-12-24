defmodule Arbor.AI.AcpSession.HandlerShellSecurityRegressionTest do
  @moduledoc """
  A real signed ACP wildcard grant must not confer shell authority. These
  permission callbacks use the real Security store and the configured public
  Shell authorization boundary; no command is executed.
  """
  use ExUnit.Case, async: false
  @moduletag :fast

  alias Arbor.AI.AcpSession.Handler
  alias Arbor.Contracts.Security.Identity
  alias Arbor.Security
  alias Arbor.Shell.ExecutablePolicy

  defmodule AutoPolicy do
    def confirmation_mode(_principal, _uri), do: :auto
  end

  defmodule Log do
    @behaviour Arbor.Security.Contracts.EventLogAdapter

    @impl true
    def persist_security_event(type, data) do
      send(self(), {:stored, type, data})
      :ok
    end

    @impl true
    def read_security_events(_opts), do: {:ok, []}
  end

  setup do
    :ok = Security.TestBootstrap.start!()
    authorizer = Arbor.Actions.Shell
    assert Code.ensure_loaded?(authorizer)

    case start_supervised({ExecutablePolicy, search_paths: ["/bin"]}) do
      {:error, {:already_started, _pid}} -> :ok
      result -> assert {:ok, _pid} = result
    end

    assert {:ok, _pinned} = ExecutablePolicy.resolve("ls")

    previous =
      for {app, key, value} <- [
            {:arbor_ai, :security_module, Security},
            {:arbor_ai, :trust_policy_module, AutoPolicy},
            {:arbor_shell, :agent_authorizer, authorizer},
            {:arbor_capabilities, :event_log_adapter, Log},
            {:arbor_trust, :policy_module, AutoPolicy},
            {:arbor_trust, :approval_guard_enabled, true}
          ] do
        old = Application.fetch_env(app, key)
        Application.put_env(app, key, value)
        {app, key, old}
      end

    {:ok, identity} = Security.generate_identity()
    :ok = Security.register_identity_fixture(Identity.public_only(identity))

    {:ok, _} =
      Security.grant_fixture(principal: identity.agent_id, resource: "arbor://acp/tool/**")

    on_exit(fn ->
      Arbor.Security.TestCapabilityMutation.revoke_all(identity.agent_id)
      Security.deregister_identity_fixture(identity.agent_id)

      for {app, key, old} <- previous do
        case old do
          {:ok, value} -> Application.put_env(app, key, value)
          :error -> Application.delete_env(app, key)
        end
      end
    end)

    {:ok, state} =
      Handler.init(agent_id: identity.agent_id, cwd: File.cwd!(), permission_timeout_ms: 1)

    %{state: state, agent_id: identity.agent_id}
  end

  test "security regression: ACP wildcard cannot authorize provider shell aliases", %{
    state: state
  } do
    for name <-
          ~w(Bash bash execute shell terminal run_terminal_cmd run_terminal_command exec_command run_shell_command shell_command local_shell) do
      assert {:ok, %{"outcome" => "denied"}, ^state} =
               Handler.handle_permission_request(
                 "s1",
                 %{"name" => name, "rawInput" => %{"command" => "ls"}},
                 [],
                 state
               ),
             "ACP wildcard authorized #{name} without shell authority"
    end
  end

  test "security regression: a refused command is recorded once, and as this command", ctx do
    assert refused(ctx, "ls") == ["arbor://shell/exec/ls"]

    # The shell refuses this one before anybody is asked.
    assert refused(ctx, "ls; ls") == ["arbor://acp/tool/Bash"]
  end

  test "security regression: execute kind cannot be hidden behind a read tool name", %{
    state: state
  } do
    for identity <- [
          %{"name" => "Read", "kind" => "execute"},
          %{:name => "Read", :kind => "read", "kind" => "execute"},
          %{"name" => "Read", "toolCallId" => "run_shell_command__run_shell_command_1_0"}
        ] do
      call = Map.put(identity, "rawInput", %{"command" => "ls"})

      assert {:ok, %{"outcome" => "denied"}, ^state} =
               Handler.handle_permission_request("s1", call, [], state)
    end
  end

  test "security regression: opaque Kiro tools cannot evade the shell floor", %{state: state} do
    state = %{state | provider: :kiro}

    assert {:ok, %{"outcome" => "denied"}, ^state} =
             Handler.handle_permission_request(
               "s1",
               %{"toolCallId" => "tooluse_abc123"},
               [],
               state
             )
  end

  test "security regression: even a shell grant and auto policy must pass the always-locked floor",
       %{state: state, agent_id: agent_id} do
    {:ok, _} = Security.grant_fixture(principal: agent_id, resource: "arbor://shell/exec/ls")
    refute Arbor.Shell.authorize(agent_id, "ls", cwd: state.workspace_root) == {:ok, :authorized}

    assert {:ok, %{"outcome" => "denied"}, ^state} =
             Handler.handle_permission_request(
               "s1",
               %{"name" => "Bash", "rawInput" => %{"command" => "ls"}},
               [],
               state
             )
  end

  test "read tools retain their ACP authorization", %{state: state} do
    assert {:ok, %{"outcome" => "approved"}, ^state} =
             Handler.handle_permission_request(
               "s1",
               %{"name" => "Read", "kind" => "read"},
               [],
               state
             )
  end

  test "security regression: command authorization reaches the configured Shell owner", %{
    state: state,
    agent_id: agent_id
  } do
    Application.put_env(:arbor_shell, :agent_authorizer, fn principal, command, opts ->
      send(self(), {:shell_authorized, principal, command, opts})
      {:ok, :authorized}
    end)

    assert {:ok, %{"outcome" => "approved"}, ^state} =
             Handler.handle_permission_request(
               "s1",
               %{"name" => "Bash", "rawInput" => %{"cmd" => "ls -a"}},
               [],
               state
             )

    assert_receive {:shell_authorized, ^agent_id, "ls -a", opts}
    assert opts[:cwd] == state.workspace_root
    assert opts[:prepared_command].command_name == "ls"

    # Real Shell preflight rejects compounds before the injected authorizer.
    assert {:ok, %{"outcome" => "denied"}, ^state} =
             Handler.handle_permission_request(
               "s1",
               %{"name" => "Bash", "rawInput" => %{"command" => "ls; pwd"}},
               [],
               state
             )

    refute_received {:shell_authorized, _, _, _}
  end

  test "security regression: unavailable shell owner and ambiguous command inputs deny", %{
    state: state
  } do
    Application.put_env(:arbor_shell, :agent_authorizer, nil)

    for input <- [
          %{"command" => "ls"},
          %{"command" => "ls", "cmd" => "pwd"},
          %{"command" => ["sh", "-c", "ls"]},
          %{"command" => "ls", "env" => %{"PATH" => "/attacker"}},
          %{}
        ] do
      assert {:ok, %{"outcome" => "denied"}, ^state} =
               Handler.handle_permission_request(
                 "s1",
                 %{"name" => "Bash", "rawInput" => input},
                 [],
                 state
               )
    end
  end

  # The addresses that were recorded as refused.
  defp refused(%{state: state, agent_id: agent_id}, command) do
    call = %{"name" => "Bash", "rawInput" => %{"command" => command}}

    assert {:ok, %{"outcome" => "denied"}, ^state} =
             Handler.handle_permission_request("s1", call, [], state)

    refusals(agent_id)
  end

  defp refusals(agent_id) do
    receive do
      {:stored, :authorization_denied, %{principal_id: ^agent_id} = data} ->
        [data.resource_uri | refusals(agent_id)]

      {:stored, _type, _data} ->
        refusals(agent_id)
    after
      0 -> []
    end
  end
end
