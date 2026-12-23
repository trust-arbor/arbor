defmodule Arbor.Security.McpServerAdmissionCore do
  @moduledoc """
  Pure: whether an operator may approve an MCP server config for an agent.

  An approval covers the command as written (`McpServerApprovalCore`). That is
  not enough when the command fetches its program: `npx @scope/server` stays the
  same, but each start runs whatever the registry serves at that moment, with
  the agent's environment. Such a command must name an exact version.

  ## Package runners

  - npm: `npx`, `npm exec`, `npm x`, `pnpm dlx`, `pnpx`, `pnx`, `yarn dlx`,
    `bunx`, `bun x`. The exact form is `server@1.2.3`.
  - PyPI: `uvx`, `uv tool run`, `pipx run`, and the packages that `uv run --with`
    adds. The exact form is `server==1.2.3` or `server@1.2.3`.

  A runner is recognized by its base name, so `/usr/local/bin/npx` and `npx.cmd`
  count. Every package that the command names is checked. A local path needs no
  version, except that `bunx` has none: it looks `./server` up in the registry.
  An unknown option in front of the package is refused, because it may take the
  next word, and then a later word is the package. The archived reference servers,
  such as `@modelcontextprotocol/server-github`, are refused at any version.

  ## Environment

  A variable can make the command run other code: `NODE_OPTIONS=--require x.js`,
  `LD_PRELOAD`, `BASH_ENV`. With `npm_config_package=other`, `npx server@1.2.3`
  runs `other`. Such names are refused for every server, in upper or lower case.

  `PATH` is admitted. The stdio transport looks the command up in it, and `npx`
  finds `node` with it when the daemon's own `PATH` is short. The approval covers
  its value.

  ## Limits

  This is a guard against copied examples, not against a hostile operator. It
  admits:

  - a shell or wrapper that starts a runner: `sh -c "npx ..."`, `env npx ...`
  - any other command, even one that fetches code: a container image without a
    version tag, `uv run https://...`, `deno run npm:...`, `npm init ...`
  - a registry or another package that the runner's own configuration selects, in
    a file or in a variable that is not refused: `.npmrc`, `UV_INDEX_URL`
  - the dependencies of a pinned package or a local project, which the runner
    resolves itself
  - any other variable that a program obeys, and one that the command itself sets:
    `env NAME=value ...`, `docker run -e NAME=value ...`
  """

  # What an option in front of the package does, in the runner versions of 2026-12:
  #
  #   :package  names the package; the first argument is then a program in it
  #   :extra    names one more package
  #   :value    takes a value that is not a package
  #   :flag     takes no value
  @npx [package: ~w(-p --package), flag: ~w(-y --yes -q --quiet -s --silent)]
  # `npm exec -p` is `--parseable`.
  @npm_exec [package: ~w(--package), flag: ~w(-y --yes -q --quiet -s --silent)]
  @pnpm_dlx [package: ~w(--package), flag: ~w(-s --silent)]
  @yarn_dlx [package: ~w(-p --package), flag: ~w(-q --quiet)]
  @bunx [package: ~w(-p --package), flag: ~w(-y --yes --bun --silent)]
  @uvx [
    package: ~w(--from),
    extra: ~w(-w --with --with-editable),
    value: ~w(-p --python),
    flag: ~w(-q --quiet --isolated --no-cache --refresh)
  ]
  @pipx_run [
    package: ~w(--spec),
    extra: ~w(--with),
    value: ~w(--python),
    flag: ~w(-q --quiet --no-cache)
  ]

  # Base name => registry, the words of the subcommand that fetches, options.
  # npm also takes `exe`, an abbreviation, and uv has a hidden `uv tool uvx`.
  @runners %{
    "npx" => {:npm, [], @npx},
    "npm" => {:npm, [~w(exec exe x)], @npm_exec},
    "pnpm" => {:npm, [~w(dlx)], @pnpm_dlx},
    "pnpx" => {:npm, [], @pnpm_dlx},
    "pnx" => {:npm, [], @pnpm_dlx},
    "yarn" => {:npm, [~w(dlx)], @yarn_dlx},
    "bun" => {:npm, [~w(x)], @bunx},
    "bunx" => {:npm, [], @bunx},
    "uv" => {:pypi, [~w(tool), ~w(run uvx)], @uvx},
    "uvx" => {:pypi, [], @uvx},
    "pipx" => {:pypi, [~w(run)], @pipx_run}
  }

  # The archived reference servers and the replacement that their authors name.
  # https://github.com/modelcontextprotocol/servers#archived, read 2026-12-22.
  @archived %{
    npm: %{
      "@modelcontextprotocol/server-aws-kb-retrieval" => nil,
      "@modelcontextprotocol/server-brave-search" => "@brave/brave-search-mcp-server",
      "@modelcontextprotocol/server-everart" => nil,
      "@modelcontextprotocol/server-gdrive" => nil,
      "@modelcontextprotocol/server-github" =>
        "the container image ghcr.io/github/github-mcp-server",
      "@modelcontextprotocol/server-gitlab" => nil,
      "@modelcontextprotocol/server-google-maps" => nil,
      "@modelcontextprotocol/server-postgres" => nil,
      "@modelcontextprotocol/server-puppeteer" => nil,
      "@modelcontextprotocol/server-redis" => nil,
      "@modelcontextprotocol/server-sentry" => nil,
      "@modelcontextprotocol/server-slack" => "https://github.com/zencoderai/slack-mcp-server",
      "@modelcontextprotocol/server-sqlite" => nil
    },
    pypi: %{"mcp-server-sentry" => nil, "mcp-server-sqlite" => nil}
  }

  # Variables that make an interpreter, git or a package runner run other code. So
  # does every `LD_` and `DYLD_` variable, for the dynamic loader. npm reads its
  # option `--x-y` from `npm_config_x_y` and from `npm_config_x-y`.
  @code_variables ~w(
    NODE_OPTIONS PYTHONPATH PYTHONSTARTUP PYTHONHOME BASH_ENV ENV PERL5OPT PERL5LIB
    RUBYOPT RUBYLIB JAVA_TOOL_OPTIONS _JAVA_OPTIONS GIT_SSH_COMMAND GIT_EXTERNAL_DIFF
    BUN_OPTIONS UV_OVERRIDE NPM_CONFIG_PACKAGE NPM_CONFIG_CALL NPM_CONFIG_NODE_OPTIONS
    NPM_CONFIG_SCRIPT_SHELL
  )

  @type reason ::
          :invalid_mcp_server
          | {:unpinned_mcp_package | :archived_mcp_package | :forbidden_mcp_env, String.t()}

  @spec admit(term()) :: :ok | {:error, reason()}
  def admit(config) when is_map(config) do
    with :ok <- config |> fetch(:command) |> admit_command(),
         do: config |> fetch(:env) |> admit_env()
  end

  def admit(_config), do: {:error, :invalid_mcp_server}

  @spec admit_env(term()) :: :ok | {:error, {:forbidden_mcp_env, String.t()}}
  def admit_env(env) when env in [nil, []], do: :ok

  def admit_env(env) when is_map(env) and not is_struct(env),
    do: env |> Map.to_list() |> admit_env()

  def admit_env([variable | env]) do
    with :ok <- variable |> variable_name() |> admit_variable(), do: admit_env(env)
  end

  def admit_env(_env), do: unreadable_env()

  # The entry of a map, or of the list in an ACP `mcpServers` entry.
  defp variable_name({name, _value}) when is_atom(name), do: Atom.to_string(name)
  defp variable_name({name, _value}), do: name

  defp variable_name(%{} = entry) do
    case entry |> Map.take(["name", :name]) |> Map.values() do
      [name] -> name
      _none_or_two -> nil
    end
  end

  defp variable_name(_entry), do: nil

  defp admit_variable(name) when is_binary(name) and name != "" do
    canonical = name |> String.upcase(:ascii) |> String.replace("-", "_")

    cond do
      # A program passes a variable on as the text `name=value`.
      String.contains?(name, ["=", <<0>>]) -> unreadable_env()
      String.starts_with?(canonical, ["LD_", "DYLD_"]) -> code_variable(name)
      canonical in @code_variables -> code_variable(name)
      true -> :ok
    end
  end

  defp admit_variable(_name), do: unreadable_env()

  defp unreadable_env do
    refuse(
      :forbidden_mcp_env,
      "the environment must map names to values, as in " <>
        ~s(%{"NAME" => "value"}, and a name must not contain "=")
    )
  end

  defp code_variable(name) do
    refuse(
      :forbidden_mcp_env,
      "the environment variable #{inspect(name)} can make the command run other code. " <>
        "Remove it. If the server needs it, use a script of your own as the command, " <>
        "which sets the variable and starts the server"
    )
  end

  # The same precedence as in `McpServerApprovalCore`: what is checked is what
  # the approval covers.
  defp fetch(config, field) do
    case Map.fetch(config, field) do
      {:ok, value} -> value
      :error -> Map.get(config, Atom.to_string(field))
    end
  end

  defp admit_command(command) when command in [nil, []], do: :ok

  # The gateway starts a string as one program, so a whole command line in it only
  # fails there. It is judged here as the command that it stands for.
  defp admit_command(command) when is_binary(command),
    do: command |> String.split() |> admit_command()

  defp admit_command([program | args] = command) do
    if Enum.all?(command, &is_binary/1),
      do: admit_program(base_name(program), args),
      else: {:error, :invalid_mcp_server}
  end

  defp admit_command(_command), do: {:error, :invalid_mcp_server}

  defp base_name(program) do
    program
    |> String.split(["/", "\\"])
    |> List.last()
    |> String.downcase()
    |> String.replace(~r/\.(?:cmd|exe|bat|ps1)\z/, "")
  end

  # Examples for Windows start the runner with `cmd /c`, which splits the line anew.
  defp admit_program("cmd", [option | command]) when option in ["/c", "/C"],
    do: command |> Enum.join(" ") |> admit_command()

  defp admit_program(program, args) do
    with {:ok, {registry, subcommand, options}} <- Map.fetch(@runners, program),
         {:ok, packages} <- named_packages(program, subcommand, options, args) do
      Enum.find_value(packages, :ok, fn package ->
        with :ok <- admit_package(registry, program, package), do: nil
      end)
    else
      :error -> :ok
      {:error, option} -> hidden_package(program, option)
    end
  end

  # Every package that the command line names, or the option that hides them.
  defp named_packages(program, subcommand, options, args) do
    cond do
      fetches?(subcommand, args) -> fetched_packages(program, subcommand, options, args)
      program == "uv" -> {:ok, added_packages(args)}
      true -> {:ok, []}
    end
  end

  # Whether `args` may use the subcommand that fetches a package. An option in
  # front may take a value, so in that case the words count anywhere.
  defp fetches?([], _args), do: true

  defp fetches?(subcommand, ["-" <> _ | _] = args),
    do: Enum.all?(subcommand, fn words -> Enum.any?(args, &(&1 in words)) end)

  defp fetches?([words | deeper], [word | args]), do: word in words and fetches?(deeper, args)
  defp fetches?(_subcommand, []), do: false

  # `uv run` starts a local script or project. `--with` adds packages to it.
  defp added_packages(["run" | args]), do: added_packages(args)

  defp added_packages(["-" <> _ = option | args]) when option != "--" do
    case Regex.run(~r/\A(?:--with(?:-editable)?(?:=|\z)|-[A-Za-z]*?w=?)(.*)\z/s, option) do
      [_option, ""] -> Enum.take(args, 1) ++ (args |> Enum.drop(1) |> added_packages())
      [_option, package] -> [package | added_packages(args)]
      nil -> args |> skip_value() |> added_packages()
    end
  end

  # The command starts here. Its own options do not matter.
  defp added_packages(_command), do: []

  # The word after an option that is not known here may be the value of it.
  defp skip_value(["-" <> _ | _] = args), do: args
  defp skip_value(args), do: Enum.drop(args, 1)

  defp fetched_packages(program, subcommand, options, args) do
    with {:ok, found, args} <- read_subcommand(subcommand, options, args, []),
         {:ok, argument} <- first_argument(program, args) do
      extra = Keyword.get_values(found, :extra)

      case Keyword.get_values(found, :package) do
        [] -> {:ok, [argument | extra]}
        packages -> {:ok, packages ++ extra}
      end
    end
  end

  defp read_subcommand([], options, args, found), do: read_options(options, args, found)

  defp read_subcommand([words | deeper], options, args, found) do
    with {:ok, found, [word | args]} <- read_options(options, args, found) do
      if word in words,
        do: read_subcommand(deeper, options, args, found),
        else: {:error, word}
    end
  end

  defp read_options(options, ["-" <> _ = word | args], found) when word != "--" do
    [name | value] = String.split(word, "=", parts: 2)
    kind = Enum.find_value(options, fn {kind, names} -> name in names && kind end)

    case {kind, value ++ args} do
      {:flag, args} when value == [] ->
        read_options(options, args, found)

      {:value, [_value | args]} ->
        read_options(options, args, found)

      {kind, [package | args]} when kind in [:package, :extra] ->
        read_options(options, args, [{kind, package} | found])

      _unknown ->
        {:error, name}
    end
  end

  defp read_options(_options, args, found), do: {:ok, found, args}

  # bunx reads its own options after `--` too.
  defp first_argument(_program, ["--", "-" <> _ = option | _args]), do: {:error, option}
  defp first_argument(_program, ["--" | args]), do: {:ok, List.first(args)}

  # npm reads its own options after the package too, up to `--`.
  defp first_argument("npm", [argument | args]) do
    case args |> Enum.take_while(&(&1 != "--")) |> Enum.find(&String.starts_with?(&1, "-")) do
      nil -> {:ok, argument}
      option -> {:error, option}
    end
  end

  defp first_argument(_program, args), do: {:ok, List.first(args)}

  defp admit_package(_registry, program, nil) do
    refuse(
      :unpinned_mcp_package,
      "#{program} names no package. Write the whole command line in :command, " <>
        "as in #{example(program)}"
    )
  end

  defp admit_package(registry, program, package) do
    {name, version} = split_version(registry, package)
    archived = Map.fetch(@archived[registry], canonical_name(registry, name))

    cond do
      local_path?(program, package) -> :ok
      match?({:ok, _replacement}, archived) -> archived_package(name, elem(archived, 1))
      exact_version?(registry, version) -> :ok
      true -> unpinned_package(registry, name)
    end
  end

  # bunx looks `./server` up in the registry.
  defp local_path?(program, _package) when program in ["bun", "bunx"], do: false

  # npm fetches `./x@example.com:repo` with git, and `uvx --with ./x,server` also
  # fetches `server`.
  defp local_path?(_program, package),
    do: package =~ ~r"\A(?:\.{1,2}|(?:~|\.{1,2})?/[^:,]*)\z"

  # Only a name in the registry has a version here. A URL, a git repository,
  # `owner/repo` and an alias have none.
  defp split_version(registry, package) do
    case Regex.run(package_pattern(registry), package, capture: :all_but_first) do
      [name, version] -> {name, version}
      [name] -> {name, ""}
      nil -> {nil, ""}
    end
  end

  # npm takes a version of more than 256 characters for a tag, which can move.
  defp package_pattern(:npm), do: ~r"\A((?:@[\w-][\w.-]*/)?\w[\w.-]*)(?:@([^:/]{0,100}))?\z"

  defp package_pattern(:pypi),
    do: ~r"\A([A-Za-z0-9][\w.-]*)(?:\[[\w.,-]*\])?(?:(?:==|@)([^:/]*)|[<>=~!][^:/]*)?\z"

  # npm also takes a number above 2^53 for a tag, so the digits are limited.
  defp exact_version?(:npm, version) do
    version =~
      ~r/\A\d{1,15}\.\d{1,15}\.\d{1,15}(?:-[\dA-Za-z-]+(?:\.[\dA-Za-z-]+)*)?(?:\+[\dA-Za-z-]+(?:\.[\dA-Za-z-]+)*)?\z/
  end

  defp exact_version?(:pypi, version) do
    version =~
      ~r/\A\d+\.\d+\.\d+(?:\.\d+)*(?:(?:a|b|rc)\d+)?(?:\.post\d+)?(?:\.dev\d+)?(?:\+[\da-z]+(?:\.[\da-z]+)*)?\z/
  end

  defp canonical_name(_registry, nil), do: nil
  defp canonical_name(:npm, name), do: String.downcase(name)

  defp canonical_name(:pypi, name),
    do: name |> String.downcase() |> String.replace(~r/[-_.]+/, "-")

  defp unpinned_package(registry, name) do
    refuse(
      :unpinned_mcp_package,
      "the command must name the exact version of each package that it fetches, " <>
        "or every start may run different code. Write #{exact_form(registry, name || "<package>")}"
    )
  end

  defp archived_package(name, nil) do
    refuse(
      :archived_mcp_package,
      "#{name} is archived and gets no security fixes. Use a maintained server instead."
    )
  end

  defp archived_package(name, replacement) do
    refuse(
      :archived_mcp_package,
      "#{name} is archived and gets no security fixes. Use #{replacement} instead."
    )
  end

  # Only the name of the option is repeated. `--registry=https://...` can hold a
  # credential.
  defp hidden_package(program, option) do
    [name] = Regex.run(~r/\A[\w.-]*/, option)

    refuse(
      :unpinned_mcp_package,
      "#{name} is not supported here, because it can hide which package #{program} runs. " <>
        "Write the command as #{example(program)}"
    )
  end

  defp example("npx"), do: inspect(["npx", "-y", "<package>@x.y.z", "<arguments>"])
  defp example("npm"), do: inspect(["npm", "exec", "--", "<package>@x.y.z", "<arguments>"])

  defp example(program) do
    {registry, subcommand, _options} = Map.fetch!(@runners, program)
    words = Enum.map(subcommand, &hd/1)
    inspect([program | words] ++ [exact_form(registry, "<package>"), "<arguments>"])
  end

  defp exact_form(:npm, name), do: name <> "@x.y.z"
  defp exact_form(:pypi, name), do: name <> "==x.y.z"

  defp refuse(kind, message), do: {:error, {kind, message}}
end
