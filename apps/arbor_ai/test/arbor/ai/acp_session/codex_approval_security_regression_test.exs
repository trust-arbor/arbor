defmodule Arbor.AI.AcpSession.CodexApprovalSecurityRegressionTest do
  @moduledoc """
  Who answers when a Codex worker asks for approval.

  The sessions run through the real ACP client and adapter. A shell script takes
  the place of Codex: it answers as its app-server does and keeps a log of what
  it is told.
  """
  use ExUnit.Case, async: false

  alias Arbor.AI.AcpSession
  alias Arbor.AI.AcpSession.CodexAdapter
  alias Arbor.Contracts.Security.Identity
  alias Arbor.Security
  alias ExMCP.ACP.Adapters.Codex

  @moduletag :fast
  @moduletag :security_regression

  @timeout 30_000

  # The server reports the permission profile `:workspace`, once for the thread and
  # again in each turn. The adapter takes that for its mode `agent`. A turn asks for
  # a command, a file change, wider permissions and a tool of an MCP server, one after
  # the other.
  @fake_codex ~S"""
  #!/bin/sh
  say() { printf '%s\n' "$1"; }
  item='"threadId":"thread-1","turnId":"turn-1","itemId":"item-1"'
  profile='"activePermissionProfile":{"id":":workspace"}'

  while IFS= read -r line; do
    say "$line" >> "${0%/*}/log"
    id="${line#\{\"id\":}"
    id="${id%%,*}"

    case "$line" in
      '{"id":901,'*)
        say "{\"id\":902,\"method\":\"item/fileChange/requestApproval\",\"params\":{$item}}" ;;
      '{"id":902,'*)
        say "{\"id\":903,\"method\":\"item/permissions/requestApproval\",\"params\":{$item,\"permissions\":{\"network\":{\"enabled\":true}}}}" ;;
      '{"id":903,'*)
        say "{\"id\":904,\"method\":\"mcpServer/elicitation/request\",\"params\":{$item,\"serverName\":\"docs\",\"mode\":\"form\",\"message\":\"Run it?\",\"_meta\":{\"codex_approval_kind\":\"mcp_tool_call\"}}}" ;;
      '{"id":904,'*)
        say "{\"method\":\"item/agentMessage/delta\",\"params\":{$item,\"delta\":\"done\"}}"
        say "{\"method\":\"turn/completed\",\"params\":{\"threadId\":\"thread-1\",\"turn\":{\"id\":\"turn-1\",\"status\":\"completed\"}}}" ;;
      *'"method":"thread/start"'* | *'"method":"thread/resume"'*)
        say "{\"id\":$id,\"result\":{\"thread\":{\"id\":\"thread-1\"},$profile}}" ;;
      *'"method":"turn/start"'*)
        say "{\"id\":$id,\"result\":{\"turn\":{\"id\":\"turn-1\"}}}"
        say "{\"method\":\"thread/settings/updated\",\"params\":{\"threadId\":\"thread-1\",\"threadSettings\":{$profile}}}"
        say "{\"id\":901,\"method\":\"item/commandExecution/requestApproval\",\"params\":{$item,\"command\":\"git push\",\"availableDecisions\":[\"accept\",\"cancel\"]}}" ;;
      '{"id":'*)
        say "{\"id\":$id,\"result\":{}}" ;;
    esac
  done
  """

  defmodule Policy do
    def confirmation_mode(_agent_id, _uri), do: :auto
  end

  defmodule FakeClient do
    def start_link(opts), do: Agent.start_link(fn -> opts end)
    def new_session(_client, _cwd, _opts), do: {:ok, %{"sessionId" => "thread-1"}}
    def load_session(_client, id, _cwd, _opts), do: {:ok, %{"sessionId" => id}}
    def disconnect(client), do: Agent.stop(client)
  end

  setup do
    :ok = Security.TestBootstrap.start!()
    put_env(:security_module, Security)
    put_env(:trust_policy_module, Policy)
    put_env(:codex_allow_builtin_approval_reviewer, nil)

    {:ok, identity} = Security.generate_identity()
    :ok = Security.register_identity_fixture(Identity.public_only(identity))
    agent_id = identity.agent_id

    dir = Path.join(System.tmp_dir!(), "acp_codex_#{System.unique_integer([:positive])}")
    codex = Path.join(dir, "codex")
    File.mkdir_p!(Path.join(dir, "worktree"))
    File.write!(codex, @fake_codex)
    File.chmod!(codex, 0o755)

    on_exit(fn ->
      Security.TestCapabilityMutation.revoke_all(agent_id)
      Security.deregister_identity_fixture(agent_id)
      File.rm_rf!(dir)
    end)

    for operation <- [:read, :edit], resource <- Arbor.AI.acp_tool_uris(operation) do
      grant(agent_id, resource)
    end

    %{agent_id: agent_id, dir: dir, codex: codex}
  end

  test "security regression: Codex sends the approval requests of every turn to Arbor", ctx do
    session = start_session(ctx)
    assert {:ok, _info} = AcpSession.create_session(session, timeout: @timeout)

    prompt(session)
    prompt(session)

    # A change of the mode has no effect, neither on this session nor on the next one.
    client = :sys.get_state(session).client
    assert {:ok, _} = ExMCP.ACP.Client.set_mode(client, "thread-1", "agent-full-access")
    prompt(session)
    assert {:ok, _} = ExMCP.ACP.Client.set_mode(client, "thread-1", "agent-full-access")
    assert {:ok, _info} = AcpSession.create_session(session, timeout: @timeout)
    prompt(session)

    assert_threads_ask_arbor(ctx, "thread/start", 2)
    assert_turns_ask_arbor(ctx, 4)
  end

  test "security regression: so does a resumed session", ctx do
    session = start_session(ctx)
    assert {:ok, _info} = AcpSession.resume_session(session, "thread-1", timeout: @timeout)
    prompt(session)

    assert_threads_ask_arbor(ctx, "thread/resume", 1)
    assert_turns_ask_arbor(ctx, 1)
  end

  test "security regression: a client that replaces a dead one gets the same options", ctx do
    put_env(:acp_client_module, FakeClient)
    session = start_session(ctx)
    assert {:ok, _info} = AcpSession.create_session(session, timeout: @timeout)

    first = :sys.get_state(session).client
    options = [Agent.get(first, & &1)]
    Process.exit(first, :kill)
    options = [Agent.get(await_other_client(session, first), & &1) | options]

    for client_opts <- options do
      assert client_opts[:adapter_opts][:mode_id] == "read-only"
      assert client_opts[:adapter] == CodexAdapter
    end
  end

  test "security regression: a mode in which Codex answers itself is refused", ctx do
    client_opts = [
      transport_mod: ExMCP.ACP.AdapterTransport,
      adapter: Codex,
      adapter_opts: [codex_path: ctx.codex, mode_id: "agent"]
    ]

    put_env(:acp_providers, %{another_name: Map.new(client_opts)})
    put_env(:codex_allow_builtin_approval_reviewer, "agent")

    for {mode, opts} <- [
          {"agent", adapter_opts: [mode_id: "agent"]},
          {"agent-full-access", adapter_opts: [mode_id: "agent-full-access"]},
          # For a mode that it does not know the adapter sends no approval policy at all.
          {"auto", adapter_opts: [mode_id: "auto"]},
          {"agent", adapter_opts: [mode_id: "agent", allow_builtin_approval_reviewer: true]},
          {"agent", client_opts: client_opts},
          {"agent", provider: :another_name}
        ] do
      assert {:error, {:codex_builtin_approval_reviewer_refused, ^mode}} =
               ctx |> start_session(opts) |> AcpSession.await_ready(timeout: @timeout),
             "started with #{inspect(opts)}"
    end

    refute File.exists?(Path.join(ctx.dir, "log")), "Codex was started"
  end

  test "the host can allow such a mode, and the default stays as it is", ctx do
    put_env(:codex_allow_builtin_approval_reviewer, true)

    for {opts, reviewer} <- [{[], "user"}, {[adapter_opts: [mode_id: "agent"]], "auto_review"}] do
      session = start_session(ctx, opts)
      prompt(session)
      assert List.last(told(ctx, "turn/start"))["approvalsReviewer"] == reviewer
      AcpSession.close(session)
    end
  end

  # The agent may use the tool for edits, but Codex does not say which file it means.
  test "security regression: what Codex asks for is refused, and the turn goes on", ctx do
    prompt(start_session(ctx))

    assert [
             {901, %{"decision" => "decline"}},
             {902, %{"decision" => "decline"}},
             {903, %{"permissions" => permissions}},
             {904, %{"action" => "cancel"}}
           ] = answers(ctx)

    assert permissions == %{}
  end

  # Agents from an older template hold this grant.
  test "security regression: a grant for every tool does not open the sandbox", ctx do
    grant(ctx.agent_id, "arbor://acp/tool/**")
    prompt(start_session(ctx))

    assert [
             {901, %{"decision" => "decline"}},
             {902, %{"decision" => "decline"}},
             {903, %{"permissions" => permissions}},
             {904, %{"action" => "accept"}}
           ] = answers(ctx)

    assert permissions == %{}
  end

  test "a request of a cancelled prompt is cancelled, not declined" do
    {:ok, state} = CodexAdapter.init([])

    request =
      Jason.encode!(%{
        "id" => 7,
        "method" => "item/fileChange/requestApproval",
        "params" => %{"threadId" => "thread-1", "itemId" => "item-1"}
      })

    assert {:messages, [%{"id" => id}], state} = CodexAdapter.translate_inbound(request, state)
    answer = %{"id" => id, "result" => %{"outcome" => %{"outcome" => "cancelled"}}}
    assert {:ok, reply, _state} = CodexAdapter.translate_outbound(answer, state)
    assert %{"id" => 7, "result" => %{"decision" => "cancel"}} = Jason.decode!(reply)
  end

  defp start_session(ctx, opts \\ []) do
    adapter_opts = Keyword.put(opts[:adapter_opts] || [], :codex_path, ctx.codex)

    {:ok, session} =
      [provider: :codex, agent_id: ctx.agent_id, cwd: Path.join(ctx.dir, "worktree")]
      |> Keyword.merge(opts)
      |> Keyword.merge(adapter_opts: adapter_opts, timeout: @timeout)
      |> AcpSession.start_link()

    on_exit(fn -> if Process.alive?(session), do: AcpSession.close(session) end)
    session
  end

  defp prompt(session) do
    assert {:ok, result} = AcpSession.send_message(session, "go", timeout: @timeout)
    assert result["stopReason"] == "end_turn"
  end

  defp assert_threads_ask_arbor(ctx, method, count) do
    threads = told(ctx, method)
    assert length(threads) == count

    for thread <- threads do
      assert %{"approvalPolicy" => "on-request", "sandbox" => "workspace-write"} = thread
    end
  end

  defp assert_turns_ask_arbor(ctx, count) do
    turns = told(ctx, "turn/start")
    assert length(turns) == count

    for turn <- turns do
      assert %{
               "approvalPolicy" => "on-request",
               "approvalsReviewer" => "user",
               "sandboxPolicy" => %{"type" => "workspaceWrite", "networkAccess" => false}
             } = turn
    end
  end

  defp told(ctx, method),
    do: for(%{"method" => ^method, "params" => params} <- log(ctx), do: params)

  defp answers(ctx), do: for(%{"id" => id, "result" => result} <- log(ctx), do: {id, result})

  defp log(ctx) do
    ctx.dir
    |> Path.join("log")
    |> File.stream!()
    |> Enum.map(&Jason.decode!/1)
  end

  defp await_other_client(session, client, attempts \\ 500) do
    case :sys.get_state(session, @timeout) do
      %{client: other, status: :ready} when is_pid(other) and other != client ->
        other

      state when attempts == 0 ->
        flunk("no new client: #{inspect(state.status)}")

      _state ->
        Process.sleep(20)
        await_other_client(session, client, attempts - 1)
    end
  end

  defp grant(agent_id, resource) do
    {:ok, _capability} = Security.grant_fixture(principal: agent_id, resource: resource)
  end

  defp put_env(key, value) do
    previous = Application.fetch_env(:arbor_ai, key)
    Application.put_env(:arbor_ai, key, value)

    on_exit(fn ->
      case previous do
        {:ok, old} -> Application.put_env(:arbor_ai, key, old)
        :error -> Application.delete_env(:arbor_ai, key)
      end
    end)
  end
end
