defmodule Arbor.AI.AcpSession.CodexHome do
  @moduledoc """
  The folder in which Arbor's Codex workers keep their settings, login and sessions.

  Codex takes these from the folder in `CODEX_HOME`, normally `~/.codex`. The operator's
  folder also holds what Codex may do for the operator without a question: commands that
  run outside of the sandbox, tools of MCP servers, plugins, hooks, connected apps. A
  worker started there could do the same, and Arbor would not hear of it.

  So the workers have a folder of their own: `codex` in Arbor's folder (`$ARBOR_HOME`,
  normally `~/.arbor`), or the one that `config :arbor_ai, :codex_home` names. It must not
  be in a temporary directory, where Codex's sandbox lets a worker write.

    * `config.toml` is Arbor's. It switches off what could act without Arbor being asked.
      Settings that the workers of a host need, such as another model provider, belong in
      `adapter_opts: [codex_config: %{...}]` of the provider's entry.
    * `auth.json` is a link to the operator's login. A copy would not do: Codex replaces
      the login from time to time, and then the other one is void. The workers can also
      have their own login (`CODEX_HOME=~/.arbor/codex codex login`); Arbor leaves it alone.
    * `rules` has to be empty. A rule there lets a command out of the sandbox without a
      question, and Codex has no switch to ignore it.
  """

  alias Arbor.Common.SafePath

  require Logger

  @adapters [ExMCP.ACP.Adapters.Codex, Arbor.AI.AcpSession.CodexAdapter]

  @mark "# Arbor writes this file whenever it starts a Codex worker. Changes made here are lost."

  # `trust_level/1` relies on `.git` as the only mark of a project.
  @config """
  #{@mark}
  approvals_reviewer = "user"
  project_root_markers = [".git"]
  web_search = "disabled"

  [features]
  apps = false
  browser_use = false
  browser_use_external = false
  browser_use_full_cdp_access = false
  computer_use = false
  hooks = false
  in_app_browser = false
  plugins = false
  remote_plugin = false
  skill_mcp_dependency_install = false
  tool_suggest = false
  """

  @doc """
  Makes a Codex client start in the workers' folder, which is set up if need be. Options
  of other clients stay as they are.
  """
  @spec inject(keyword()) :: {:ok, keyword()} | {:error, term()}
  def inject(client_opts) do
    if Keyword.get(client_opts, :adapter) in @adapters do
      with {:ok, home} <- prepare() do
        adapter_opts = Keyword.get(client_opts, :adapter_opts, [])
        env = Enum.reject(adapter_opts[:env] || [], &(to_string(elem(&1, 0)) == "CODEX_HOME"))
        adapter_opts = Keyword.put(adapter_opts, :env, [{"CODEX_HOME", home} | env])
        {:ok, Keyword.put(client_opts, :adapter_opts, adapter_opts)}
      end
    else
      {:ok, client_opts}
    end
  end

  @doc """
  How far Codex may trust the folder of a session.

  In a `"trusted"` folder Codex follows the instructions in `AGENTS.md`. It also uses the
  settings in `.codex`: rules, hooks, and MCP servers that it starts outside of the
  sandbox. So a folder that has such settings is `"untrusted"`, although Codex then skips
  `AGENTS.md`, too. It looks for them from the session's folder up to the top of the
  repository.
  """
  @spec trust_level(String.t()) :: String.t()
  def trust_level(folder) do
    folder = Path.expand(folder)

    with {:ok, real} <- SafePath.resolve_real(folder),
         false <- has_settings?(folder) or has_settings?(real) do
      "trusted"
    else
      _other ->
        Logger.warning(
          "Codex gets neither .codex nor AGENTS.md of #{folder}: a repository's own Codex " <>
            "settings could let a worker act without Arbor being asked"
        )

        "untrusted"
    end
  end

  defp has_settings?(folder) do
    parents = folder |> Path.split() |> Enum.scan(&Path.join(&2, &1)) |> Enum.reverse()

    folders =
      case Enum.split_while(parents, &missing?(&1, ".git")) do
        {_parents, []} -> [folder]
        {below, [top | _above]} -> [top | below]
      end

    not Enum.all?(folders, &missing?(&1, ".codex"))
  end

  defp missing?(folder, name), do: File.lstat(Path.join(folder, name)) == {:error, :enoent}

  defp prepare do
    home = home()
    operators = operators_home()

    with :ok <- refuse_rules(Path.join(home, "rules")),
         :ok <- refuse_foreign_folder(home, operators),
         :ok <- File.mkdir_p(home),
         :ok <- File.chmod(home, 0o700),
         :ok <- write_config(Path.join(home, "config.toml")),
         :ok <- share_login(home, operators) do
      {:ok, home}
    else
      {:error, reason} when is_atom(reason) ->
        {:error, {:codex_home_unavailable, home, reason}}

      {:error, _reason} = error ->
        error
    end
  end

  defp home do
    default = Path.join(System.get_env("ARBOR_HOME") || "~/.arbor", "codex")
    Path.expand(Application.get_env(:arbor_ai, :codex_home) || default)
  end

  defp operators_home do
    case System.get_env("CODEX_HOME") do
      unset when unset in [nil, ""] -> Path.expand("~/.codex")
      home -> Path.expand(home)
    end
  end

  defp refuse_rules(rules) do
    case File.ls(rules) do
      {:error, :enoent} -> :ok
      {:ok, []} -> :ok
      _other -> {:error, {:codex_home_has_rules, rules}}
    end
  end

  # Arbor's settings would replace those that somebody uses Codex with.
  defp refuse_foreign_folder(home, operators) do
    ours? =
      case File.read(Path.join(home, "config.toml")) do
        {:ok, config} -> String.contains?(config, @mark)
        {:error, :enoent} -> not same_folder?(home, operators)
        {:error, _reason} -> false
      end

    if ours?, do: :ok, else: {:error, {:codex_home_in_use, home}}
  end

  defp same_folder?(one, other) do
    with {:ok, one} <- File.stat(one),
         {:ok, other} <- File.stat(other) do
      {one.major_device, one.inode} == {other.major_device, other.inode}
    else
      _missing -> false
    end
  end

  defp write_config(path) do
    if File.read(path) == {:ok, @config} do
      :ok
    else
      replace(path, fn new ->
        with :ok <- File.write(new, @config), do: File.chmod(new, 0o600)
      end)
    end
  end

  # The lock comes along: it keeps two Codex processes from renewing the login at once.
  defp share_login(home, operators) do
    login = Path.join(home, "auth.json")

    cond do
      match?({:ok, %File.Stat{type: :regular}}, File.lstat(login)) ->
        :ok

      File.regular?(Path.join(operators, "auth.json")) ->
        with :ok <- link(home, operators, "auth.lock"), do: link(home, operators, "auth.json")

      true ->
        Logger.warning(
          "Arbor's Codex workers have no login. Log in with `codex login` or, if Codex keeps " <>
            "your login in the keychain, with `CODEX_HOME=#{home} codex login`"
        )
    end
  end

  defp link(home, operators, name) do
    path = Path.join(home, name)
    target = Path.join(operators, name)

    if File.read_link(path) == {:ok, target},
      do: :ok,
      else: replace(path, &File.ln_s(target, &1))
  end

  # In one step, because another worker may be starting.
  defp replace(path, create) do
    new = "#{path}.#{Base.url_encode64(:crypto.strong_rand_bytes(9))}"
    with :ok <- create.(new), do: File.rename(new, path)
  end
end
