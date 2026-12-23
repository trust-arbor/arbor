defmodule Arbor.AI.AcpSession.FileToolsSecurityRegressionTest do
  @moduledoc """
  What a session may do whose agent holds the exact permissions for the file
  tools and no wildcard. The decisions come from the real Security store; the
  client is a fake, so no provider starts.
  """
  use ExUnit.Case, async: false

  alias Arbor.AI.AcpSession
  alias Arbor.AI.AcpSession.Handler
  alias Arbor.Contracts.Security.Identity
  alias Arbor.Security

  @moduletag :fast
  @moduletag :security_regression

  # Spelled out on purpose: `Arbor.AI.AcpSession.ToolClassTest` compares the code
  # with the same names.
  @file_tools ~w(read search Read Glob Grep read_file grep list_dir) ++
                ~w(edit Edit MultiEdit NotebookEdit Write search_replace)

  defmodule Policy do
    def confirmation_mode(_agent_id, "arbor://fs/" <> path),
      do: if(path =~ "/secrets/", do: :deny, else: :auto)

    def confirmation_mode(_agent_id, _uri), do: :auto
  end

  defmodule FakeClient do
    def start_link(opts), do: Agent.start_link(fn -> opts end)
    def disconnect(client), do: Agent.stop(client)
  end

  setup do
    :ok = Security.TestBootstrap.start!()
    put_env(:security_module, Security)
    put_env(:trust_policy_module, Policy)
    put_env(:acp_client_module, FakeClient)

    {:ok, identity} = Security.generate_identity()
    :ok = Security.register_identity_fixture(Identity.public_only(identity))
    agent_id = identity.agent_id

    on_exit(fn ->
      Security.TestCapabilityMutation.revoke_all(agent_id)
      Security.deregister_identity_fixture(agent_id)
    end)

    base = Path.join(System.tmp_dir!(), "acp_file_tools_#{System.unique_integer([:positive])}")
    workspace = Path.join(base, "workspace")
    elsewhere = Path.join(base, "elsewhere")
    on_exit(fn -> File.rm_rf!(base) end)

    for dir <- [Path.join(workspace, "secrets"), elsewhere], do: File.mkdir_p!(dir)
    File.ln_s!(elsewhere, Path.join(workspace, "link"))

    grant(agent_id, "arbor://acp/tool")
    for name <- @file_tools, do: grant(agent_id, "arbor://acp/tool/#{name}")

    {:ok, state} = Handler.init(agent_id: agent_id, cwd: workspace, permission_timeout_ms: 1)
    %{agent_id: agent_id, state: state, workspace: workspace, elsewhere: elsewhere}
  end

  test "security regression: the provider is offered the file tools and nothing else", ctx do
    {:ok, session} =
      AcpSession.start_link(
        provider: :test,
        agent_id: ctx.agent_id,
        cwd: ctx.workspace,
        client_opts: [
          adapter: ExMCP.ACP.Adapters.ClaudeSDK,
          adapter_opts: [permission_mode: :default]
        ],
        timeout: 1_000
      )

    on_exit(fn -> if Process.alive?(session), do: AcpSession.close(session) end)
    :ok = AcpSession.await_ready(session, timeout: 1_000)
    adapter_opts = Agent.get(:sys.get_state(session).client, & &1)[:adapter_opts]

    # WebSearch asks under the kind `search`, so only this list keeps it out.
    assert adapter_opts[:tools] == ~w(Edit Glob Grep MultiEdit NotebookEdit Read Write)
    assert adapter_opts[:allowed_tools] == [], "a tool would run without a request to Arbor"
  end

  test "security regression: a file outside the session's directory needs file rights", ctx do
    outside = Path.join(ctx.elsewhere, "note.txt")
    inside = Path.join(ctx.workspace, "note.txt")

    for call <- [
          %{"kind" => "read", "locations" => [%{"path" => outside, "line" => 1}]},
          %{"kind" => "read", "locations" => [%{"path" => inside}, %{"path" => outside}]},
          %{"kind" => "read", "locations" => [%{"path" => Path.join(ctx.workspace, "link/x")}]},
          %{"kind" => "read", "rawInput" => %{"file_path" => "../elsewhere/note.txt"}},
          %{"kind" => "read", "rawInput" => %{"file_path" => "~/.ssh/id_ed25519"}},
          %{"kind" => "search", "rawInput" => %{"path" => ctx.elsewhere, "pattern" => "key"}},
          %{"kind" => "edit", "locations" => [%{"path" => outside}]},
          %{"kind" => "edit", "content" => [%{"type" => "diff", "path" => outside}]},
          %{"kind" => "edit", "rawInput" => %{"notebook_path" => outside}},
          %{"kind" => "edit", "locations" => [%{"path" => ["not", "a", "path"]}]},
          %{"name" => "search_replace", "rawInput" => %{"path" => outside}}
        ] do
      assert ask(ctx, call) == "denied", "approved #{inspect(call)}"
    end

    # The right to a file opens it for reading. An edit has to stay in the directory.
    grant_files(ctx, ctx.elsewhere)
    assert ask(ctx, %{"kind" => "read", "locations" => [%{"path" => outside}]}) == "approved"
    assert ask(ctx, %{"kind" => "edit", "locations" => [%{"path" => outside}]}) == "denied"
  end

  test "security regression: a session without a directory leaves a file to the file rights",
       ctx do
    ctx = %{ctx | state: %{ctx.state | workspace_root: nil}}
    path = Path.join(ctx.elsewhere, "note.txt")
    grant_files(ctx, File.cwd!())

    for kind <- ["read", "edit"] do
      assert ask(ctx, %{"kind" => kind, "locations" => [%{"path" => path}]}) == "denied"
      assert ask(ctx, %{"kind" => kind, "rawInput" => %{"path" => "mix.exs"}}) == "denied"
    end

    grant_files(ctx, ctx.elsewhere)

    for kind <- ["read", "edit"] do
      assert ask(ctx, %{"kind" => kind, "locations" => [%{"path" => path}]}) == "approved"
    end
  end

  test "security regression: a path rule that blocks a file holds for the provider's tools",
       ctx do
    path = Path.join(ctx.workspace, "secrets/note.txt")

    for kind <- ["read", "edit"] do
      assert ask(ctx, %{"kind" => kind, "locations" => [%{"path" => path}]}) == "denied"
    end
  end

  test "file tools work in the session's directory", ctx do
    path = Path.join(ctx.workspace, "lib/new_file.ex")

    for name <- @file_tools do
      assert ask(ctx, %{"name" => name}) == "approved"
      assert ask(ctx, %{"name" => name, "locations" => [%{"path" => path}]}) == "approved"
      assert ask(ctx, %{"name" => name, "rawInput" => %{"path" => "lib/x.ex"}}) == "approved"
    end
  end

  test "no other tool of a provider is open", ctx do
    for name <-
          ~w(execute fetch think other delete move switch_mode permissions codex kiro) ++
            ~w(Bash Task WebFetch WebSearch run_terminal_cmd run_shell_command task) do
      call = %{"name" => name, "rawInput" => %{"command" => "ls"}}
      assert ask(ctx, call) == "denied", "approved #{name}"
    end
  end

  defp ask(ctx, call) do
    {:ok, %{"outcome" => outcome}, _state} =
      Handler.handle_permission_request("s1", call, [], ctx.state)

    outcome
  end

  defp grant_files(ctx, dir) do
    for operation <- ["read", "write"] do
      grant(ctx.agent_id, "arbor://fs/#{operation}/#{String.trim_leading(dir, "/")}/**")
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
