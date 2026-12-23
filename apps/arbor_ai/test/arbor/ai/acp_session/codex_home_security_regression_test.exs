defmodule Arbor.AI.AcpSession.CodexHomeSecurityRegressionTest do
  @moduledoc """
  Which settings a Codex worker runs with.

  The sessions run through the real ACP client and adapter. A shell script takes the
  place of Codex. It keeps a log of what it is told and of what is in its home.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Arbor.AI.AcpSession
  alias Arbor.AI.AcpSession.{CodexAdapter, CodexHome}
  alias Arbor.Security

  @moduletag :fast
  @moduletag :security_regression

  @timeout 30_000

  @fake_codex ~S"""
  #!/bin/sh
  log="${0%/*}"
  printf '%s\n' "$CODEX_HOME" >> "$log/homes"
  ls "${CODEX_HOME:-$log/operator/.codex}" > "$log/seen"

  while IFS= read -r line; do
    printf '%s\n' "$line" >> "$log/log"
    id="${line#\{\"id\":}"
    id="${id%%,*}"

    case "$line" in
      *'"initialTurnsPage"'*)
        printf '{"id":%s,"error":{"code":-32600,"message":"requires experimentalApi"}}\n' "$id" ;;
      *'"method":"thread/start"'* | *'"method":"thread/resume"'*)
        printf '{"id":%s,"result":{"thread":{"id":"thread-1"}}}\n' "$id" ;;
      '{"id":'*)
        printf '{"id":%s,"result":{}}\n' "$id" ;;
    esac
  done
  """

  setup do
    :ok = Security.TestBootstrap.start!()

    dir = Path.join(System.tmp_dir!(), "codex_home_#{System.unique_integer([:positive])}")
    operators = Path.join(dir, "operator/.codex")
    folder = Path.join(dir, "worktree")
    codex = Path.join(dir, "codex")

    for path <- [folder, Path.join(operators, "rules")], do: File.mkdir_p!(path)
    File.write!(codex, @fake_codex)
    File.chmod!(codex, 0o755)

    File.write!(Path.join(operators, "auth.json"), "the login")
    File.write!(Path.join(operators, "hooks.json"), "{}")
    File.write!(Path.join(operators, "rules/default.rules"), "allow git push")

    File.write!(Path.join(operators, "config.toml"), """
    [mcp_servers.tidewave.tools.project_eval]
    approval_mode = "approve"
    """)

    put_env(:codex_home, Path.join(dir, "arbor/codex"))
    put_system_env("CODEX_HOME", operators)
    on_exit(fn -> File.rm_rf!(dir) end)

    home = Path.join(dir, "arbor/codex")
    %{dir: dir, codex: codex, folder: folder, home: home, operators: operators}
  end

  test "security regression: a worker does not run with the operator's Codex settings", ctx do
    assert {:ok, _info} = ctx |> start_session() |> AcpSession.create_session(timeout: @timeout)

    assert File.read!(Path.join(ctx.dir, "homes")) == ctx.home <> "\n"
    assert File.read!(Path.join(ctx.dir, "seen")) == "auth.json\nauth.lock\nconfig.toml\n"

    config = File.read!(Path.join(ctx.home, "config.toml"))
    refute config =~ "tidewave"
    assert config =~ ~s(approvals_reviewer = "user")
    assert config =~ ~s(web_search = "disabled")
    for feature <- ~w(apps plugins hooks computer_use), do: assert(config =~ "#{feature} = false")

    # The login is the operator's, and stays the same file when Codex renews it.
    assert File.read!(Path.join(ctx.home, "auth.json")) == "the login"
    assert File.read_link!(Path.join(ctx.home, "auth.json")) == ctx.operators <> "/auth.json"
    assert File.read_link!(Path.join(ctx.home, "auth.lock")) == ctx.operators <> "/auth.lock"

    assert mode(ctx.home) == 0o700
    assert mode(Path.join(ctx.home, "config.toml")) == 0o600
  end

  test "security regression: no option of a caller or a provider names another home", ctx do
    env = [{"CODEX_HOME", ctx.operators}, {:CODEX_HOME, ctx.operators}, {~c"CODEX_HOME", "x"}]

    for adapter <- [ExMCP.ACP.Adapters.Codex, CodexAdapter] do
      assert {:ok, opts} =
               CodexHome.inject(adapter: adapter, adapter_opts: [env: env, model: "m"])

      assert opts[:adapter_opts] == [env: [{"CODEX_HOME", ctx.home}], model: "m"]
    end

    other = [adapter: ExMCP.ACP.Adapters.ClaudeSDK, adapter_opts: [env: env]]
    assert CodexHome.inject(other) == {:ok, other}
  end

  test "security regression: settings that a repository brings along are not used", ctx do
    top = ctx.folder
    below = Path.join(top, "apps/one")
    File.mkdir_p!(below)
    File.mkdir_p!(Path.join(top, ".git"))
    # Codex does not look above the top of the repository.
    File.mkdir_p!(Path.join(ctx.dir, ".codex"))

    session = start_session(ctx)
    start = fn folder -> AcpSession.create_session(session, cwd: folder, timeout: @timeout) end

    assert {:ok, _info} = start.(top)
    assert {:ok, _info} = start.(below)

    File.mkdir_p!(Path.join(top, ".codex"))
    link = Path.join(ctx.dir, "link")
    File.ln_s!(below, link)

    log =
      capture_log(fn ->
        for folder <- [top, below, link], do: assert({:ok, _info} = start.(folder))
      end)

    assert {:ok, _info} =
             AcpSession.resume_session(session, "thread-1", cwd: top, timeout: @timeout)

    assert trust(ctx, "thread/start") == [
             {top, "trusted"},
             {below, "trusted"},
             {top, "untrusted"},
             {below, "untrusted"},
             {link, "untrusted"}
           ]

    assert trust(ctx, "thread/resume") == [{top, "untrusted"}]
    assert log =~ "Codex gets neither .codex nor AGENTS.md of #{top}"
  end

  test "a session goes on in another process, without its old turns", ctx do
    assert {:ok, %{"sessionId" => "thread-1"}} =
             ctx |> start_session() |> AcpSession.resume_session("thread-1", timeout: @timeout)
  end

  test "without a repository only the folder itself counts", ctx do
    below = Path.join(ctx.folder, "below")
    File.mkdir_p!(Path.join(ctx.folder, ".codex"))
    File.mkdir_p!(below)

    assert CodexHome.trust_level(below) == "trusted"
    assert CodexHome.trust_level(ctx.folder) == "untrusted"
    assert CodexHome.trust_level(Path.join(ctx.folder, "missing")) == "untrusted"
  end

  test "security regression: an approval that Codex would keep as a rule is not given" do
    {:ok, state} = CodexAdapter.init([])
    amendment = %{"acceptWithExecpolicyAmendment" => %{"execpolicy_amendment" => ["git", "push"]}}

    request =
      Jason.encode!(%{
        "id" => 7,
        "method" => "item/commandExecution/requestApproval",
        "params" => %{
          "threadId" => "thread-1",
          "itemId" => "item-1",
          "command" => "git push",
          "proposedExecpolicyAmendment" => ["git", "push"],
          "availableDecisions" => ["accept", amendment, "cancel"]
        }
      })

    for {option, decision} <- [
          {"accept_execpolicy_amendment", "decline"},
          {"allow_once", "accept"},
          {"cancel", "decline"}
        ] do
      assert {:messages, [%{"id" => id}], state} = CodexAdapter.translate_inbound(request, state)
      outcome = %{"outcome" => "selected", "optionId" => option}
      answer = %{"id" => id, "result" => %{"outcome" => outcome}}
      assert {:ok, reply, _state} = CodexAdapter.translate_outbound(answer, state)
      assert %{"id" => 7, "result" => %{"decision" => ^decision}} = Jason.decode!(reply)
    end
  end

  test "security regression: a home with rules is refused", ctx do
    rules = Path.join(ctx.home, "rules")
    File.mkdir_p!(rules)
    File.write!(Path.join(rules, "default.rules"), "allow git push")

    assert {:error, {:codex_home_has_rules, ^rules}} =
             ctx |> start_session() |> AcpSession.await_ready(timeout: @timeout)

    refute File.exists?(Path.join(ctx.dir, "log")), "Codex was started"

    File.rm!(Path.join(rules, "default.rules"))
    assert {:ok, _opts} = inject()
  end

  test "a folder that somebody uses Codex with is left alone", ctx do
    put_env(:codex_home, ctx.operators)
    before = File.read!(Path.join(ctx.operators, "config.toml"))
    File.rm_rf!(Path.join(ctx.operators, "rules"))

    assert inject() == {:error, {:codex_home_in_use, ctx.operators}}
    assert File.read!(Path.join(ctx.operators, "config.toml")) == before

    File.rm!(Path.join(ctx.operators, "config.toml"))
    link = Path.join(ctx.dir, "link")
    File.ln_s!(ctx.operators, link)
    put_env(:codex_home, link)
    assert inject() == {:error, {:codex_home_in_use, link}}
    assert Enum.sort(File.ls!(ctx.operators)) == ["auth.json", "hooks.json"]
  end

  test "Arbor's settings come back when Codex or a person changes them", ctx do
    assert {:ok, _opts} = inject()
    config = Path.join(ctx.home, "config.toml")
    settings = File.read!(config)

    File.write!(config, "[projects.\"/x\"]\ntrust_level = \"trusted\"\n\n" <> settings)
    assert {:ok, _opts} = inject()
    assert File.read!(config) == settings
  end

  test "the login follows the operator's, and the workers' own login stays", ctx do
    login = Path.join(ctx.home, "auth.json")
    assert {:ok, _opts} = inject()

    other = Path.join(ctx.dir, "other")
    File.mkdir_p!(other)
    File.write!(Path.join(other, "auth.json"), "another login")
    System.put_env("CODEX_HOME", other)
    assert {:ok, _opts} = inject()
    assert File.read!(login) == "another login"
    assert File.read_link!(Path.join(ctx.home, "auth.lock")) == other <> "/auth.lock"

    File.rm!(login)
    File.write!(login, "the workers' login")
    assert {:ok, _opts} = inject()
    assert File.read!(login) == "the workers' login"
    assert File.read!(Path.join(other, "auth.json")) == "another login"
  end

  test "a missing login is reported with the way to get one", ctx do
    File.rm!(Path.join(ctx.operators, "auth.json"))

    assert capture_log(fn -> assert {:ok, _opts} = inject() end) =~
             "CODEX_HOME=#{ctx.home} codex login"

    assert File.ls!(ctx.home) == ["config.toml"]
  end

  test "workers can start at the same time", ctx do
    1..32
    |> Task.async_stream(fn _n -> inject() end, max_concurrency: 32)
    |> Enum.each(fn result -> assert {:ok, {:ok, _opts}} = result end)

    assert Enum.sort(File.ls!(ctx.home)) == ["auth.json", "auth.lock", "config.toml"]
  end

  defp inject, do: CodexHome.inject(adapter: CodexAdapter)

  defp start_session(ctx) do
    {:ok, session} =
      AcpSession.start_link(
        provider: :codex,
        cwd: ctx.folder,
        adapter_opts: [codex_path: ctx.codex],
        timeout: @timeout
      )

    on_exit(fn -> if Process.alive?(session), do: AcpSession.close(session) end)
    session
  end

  defp trust(ctx, method) do
    for line <- File.stream!(Path.join(ctx.dir, "log")),
        %{"method" => ^method, "params" => params} <- [Jason.decode!(line)] do
      assert %{"cwd" => folder, "config" => %{"projects" => projects}} = params
      assert %{^folder => %{"trust_level" => level}} = projects
      {folder, level}
    end
  end

  defp mode(path), do: Bitwise.band(File.stat!(path).mode, 0o777)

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

  defp put_system_env(name, value) do
    previous = System.get_env(name)
    System.put_env(name, value)

    on_exit(fn ->
      if previous, do: System.put_env(name, previous), else: System.delete_env(name)
    end)
  end
end
