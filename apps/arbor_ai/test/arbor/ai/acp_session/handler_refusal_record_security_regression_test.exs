defmodule Arbor.AI.AcpSession.HandlerRefusalRecordSecurityRegressionTest do
  @moduledoc """
  Security regression: what the handler of a coding agent decides by itself is recorded.

  `Arbor.Security` records its own decisions. The handler refuses many requests before it
  asks there, and it lets `FileGuard` decide on files, which records nothing. So nothing
  said that a coding agent had tried to get at something, or which files it had read.
  """
  use ExUnit.Case, async: false

  alias Arbor.AI.AcpSession.Handler

  @moduletag :fast
  @moduletag :security_regression

  @agent "agent_refusal_record"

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

  defmodule Policy do
    def confirmation_mode(_agent, "arbor://acp/tool/blocked"), do: :deny
    def confirmation_mode(_agent, "arbor://acp/tool/Bash"), do: :auto
    def confirmation_mode(_agent, "arbor://acp/tool/" <> _tool), do: :gated

    def confirmation_mode(_agent, "arbor://fs/" <> path),
      do: if(path =~ "/secrets/", do: :deny, else: :auto)
  end

  defmodule Grants do
    def authorize(_agent, _uri, _action, _opts), do: {:ok, :authorized}
    def list_capabilities(_agent, _opts), do: {:ok, ["arbor://acp/tool/granted"]}
    def capability_authorizes?(held, uri, _opts), do: held == uri
  end

  defmodule Guard do
    def authorize(_agent, path, _operation),
      do: if(path =~ "/ungranted/", do: {:error, :unauthorized}, else: {:ok, path})
  end

  defmodule Nobody do
    def active_channels(_user_id), do: []
  end

  setup do
    for {app, key, value} <- [
          {:arbor_ai, :trust_policy_module, Policy},
          {:arbor_ai, :security_module, Grants},
          {:arbor_ai, :file_guard_module, Guard},
          {:arbor_ai, :presence_module, Nobody},
          {:arbor_capabilities, :event_log_adapter, Log}
        ],
        do: put_env(app, key, value)

    {:ok, tmp} = Arbor.Common.SafePath.resolve_real(System.tmp_dir!())
    dir = Path.join(tmp, "acp_refusals_#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf!(dir) end)

    for name <- ["open", "secrets", "ungranted"] do
      File.mkdir_p!(Path.join(dir, name))
      File.write!(Path.join([dir, name, "note.txt"]), "content")
    end

    {:ok, state} = Handler.init(agent_id: @agent, cwd: dir)
    %{dir: dir, state: state}
  end

  test "security regression: a refused tool is recorded with the reason", ctx do
    for {tool, reason} <- [
          {"blocked", "denied by trust policy"},
          {"ungranted", "tool not granted to this agent"},
          {"granted", "requires operator approval but no approval channel is attached"}
        ] do
      assert ask(ctx, %{"tool_name" => tool}) == reason
      assert recorded() == [{:authorization_denied, @agent, "arbor://acp/tool/#{tool}", reason}]
    end

    # Its name is no identifier, so nobody can say which tool it is.
    reason = ask(ctx, %{"title" => "something else entirely"})
    assert recorded() == [{:authorization_denied, @agent, "arbor://acp/tool", reason}]

    reason = ask(%{state: %{ctx.state | agent_id: nil}}, %{"tool_name" => "granted"})
    uri = "arbor://acp/tool/granted"
    assert recorded() == [{:authorization_denied, "anonymous", uri, reason}]
  end

  test "security regression: a shell command that is refused is recorded", ctx do
    reason = ask(ctx, %{"tool_name" => "Bash"})
    assert reason =~ "shell authorization denied"
    assert recorded() == [{:authorization_denied, @agent, "arbor://acp/tool/Bash", reason}]
  end

  test "security regression: the file that a tool may not touch is recorded", ctx do
    for {path, named} <- [
          {"secrets/note.txt", Path.join(ctx.dir, "secrets/note.txt")},
          {"/etc/hosts", "/etc/hosts"},
          # Nobody can say which file this is.
          {"~/note.txt", ""}
        ] do
      reason = ask(ctx, %{"kind" => "edit", "locations" => [%{"path" => path}]})
      assert reason =~ "file access denied"
      assert recorded() == [{:authorization_denied, @agent, "arbor://fs/write" <> named, reason}]
    end
  end

  test "security regression: a file that is read or written is recorded, refused or not", ctx do
    for {name, type} <- [
          {"open", :authorization_granted},
          {"secrets", :authorization_denied},
          {"ungranted", :authorization_denied}
        ] do
      path = Path.join([ctx.dir, name, "note.txt"])
      read = Handler.handle_file_read("s1", path, %{}, ctx.state)
      assert [{^type, @agent, uri, _reason}] = recorded()
      assert uri == "arbor://fs/read" <> path
      assert elem(read, 0) == if(type == :authorization_granted, do: :ok, else: :error)

      written = Handler.handle_file_write("s1", path, "new", %{}, ctx.state)
      assert [{^type, @agent, uri, _reason}] = recorded()
      assert uri == "arbor://fs/write" <> path
      assert elem(written, 0) == elem(read, 0)
    end

    outside = "../../etc/hosts"
    assert {:error, _reason, _state} = Handler.handle_file_read("s1", outside, %{}, ctx.state)
    assert [{:authorization_denied, @agent, uri, _reason}] = recorded()
    assert uri == "arbor://fs/read" <> Path.join(ctx.dir, outside)
  end

  defp ask(ctx, tool_call) do
    {:ok, %{"outcome" => "denied", "reason" => reason}, _state} =
      Handler.handle_permission_request("s1", tool_call, [], ctx.state)

    reason
  end

  defp recorded do
    receive do
      {:stored, type, data} when type in [:authorization_granted, :authorization_denied] ->
        [{type, data.principal_id, data.resource_uri, data[:reason]} | recorded()]

      {:stored, _type, _data} ->
        recorded()
    after
      0 -> []
    end
  end

  defp put_env(app, key, value) do
    previous = Application.fetch_env(app, key)
    Application.put_env(app, key, value)

    on_exit(fn ->
      case previous do
        {:ok, old} -> Application.put_env(app, key, old)
        :error -> Application.delete_env(app, key)
      end
    end)
  end
end
