defmodule Arbor.AI.AcpSession.ToolClass do
  @moduledoc """
  Pure classification of native ACP tools: those that run commands and those
  that work on files.

  Execution kind takes precedence over a non-execution display/name field.
  Opaque provider capabilities (`kiro`/`codex`), subagent dispatch (`task`) and
  wider permissions for Codex's sandbox (`permissions`) cover execution too, so
  they must not confer weaker authority than shell.
  Command input must be structured; descriptive titles never supply it.

  The file tools are the only place where their names are kept. Grants and trust
  rules for a coding agent are made from them (`Arbor.AI.acp_tool_uris/1`), and a
  test compares the agent templates with them. A tool that is on neither list
  (web access, MCP, deleting and moving files) needs a grant of its own.
  """

  @shell_tools ~w(
    bash execute shell terminal run_terminal_cmd run_terminal_command
    exec_command run_shell_command shell_command local_shell commandexecution
    run_in_terminal terminal_exec kiro codex permissions task write_stdin
  )

  # A provider names a tool in two places. `kind` is the tool kind of the ACP
  # specification: Claude Code, Codex and other providers that send no tool name
  # are asked about under it. `claude` and `grok` are the names these two offer to
  # their model; Claude Code also takes them as the tool list of a launch.
  @file_tools [
    %{class: :read, kind: "read", claude: ~w(Read), grok: ~w(read_file)},
    %{class: :read, kind: "search", claude: ~w(Glob Grep), grok: ~w(grep list_dir)},
    %{
      class: :edit,
      kind: "edit",
      claude: ~w(Edit MultiEdit NotebookEdit Write),
      grok: ~w(search_replace)
    }
  ]

  # Claude Code can be started with the read tools alone, and Grok gets a profile
  # without the others. Codex reads by running commands in its own sandbox and does
  # not ask, and nothing shows that another provider can be held to a list.
  @read_only_providers [:claude, :grok]

  @type file_class :: :read | :edit

  @doc "Names of the tools that read, list and search files, or of those that change them."
  @spec file_tools(file_class()) :: [String.t()]
  def file_tools(class) when class in [:read, :edit] do
    @file_tools
    |> Enum.filter(&(&1.class == class))
    |> Enum.flat_map(&names/1)
    |> Enum.sort()
  end

  @doc "Providers that can be held to the tools of the class `:read`."
  @spec read_only_providers() :: [atom()]
  def read_only_providers, do: @read_only_providers

  @doc """
  What a tool call does to the files it names, or `nil` if it is no file tool.

  A call that is an edit by any of its names is a `:write`.
  """
  @spec file_operation(String.t(), map()) :: :read | :write | nil
  def file_operation(name, call) do
    identities = identities(name, call)

    cond do
      Enum.any?(file_tools(:edit), &(&1 in identities)) -> :write
      Enum.any?(file_tools(:read), &(&1 in identities)) -> :read
      true -> nil
    end
  end

  @doc """
  The paths a file tool call names: `locations` and diffs, as in the ACP
  specification, and the input fields of Claude Code's tools.
  """
  @spec file_paths(map()) :: {:ok, [String.t()]} | {:error, :unverifiable_acp_file_path}
  def file_paths(call) do
    items = Enum.flat_map(values(call, [:locations, :content]), &List.wrap/1)
    inputs = values(call, [:rawInput])

    paths =
      Enum.flat_map(items, &values(&1, [:path])) ++
        Enum.flat_map(inputs, &values(&1, [:file_path, :path, :notebook_path]))

    paths = Enum.reject(paths, &is_nil/1)

    if Enum.all?(paths, &plain_path?/1),
      do: {:ok, Enum.uniq(paths)},
      else: {:error, :unverifiable_acp_file_path}
  end

  @doc "Whether a launch list of Claude Code can name this tool."
  @spec launch_name?(String.t()) :: boolean()
  def launch_name?(name),
    do: not Enum.any?(@file_tools, &(name == &1.kind or name in &1.grok))

  @doc "The kind under which Claude Code asks to use one of its file tools, or `nil`."
  @spec callback_kind(String.t()) :: String.t() | nil
  def callback_kind(name),
    do: Enum.find_value(@file_tools, fn row -> if name in row.claude, do: row.kind end)

  @spec shell?(term(), map()) :: boolean()
  def shell?(name, call \\ %{}), do: name |> identities(call) |> Enum.any?(&shell_name?/1)

  @doc "Remove shell pre-approvals after all caller and derived adapter options are merged."
  def require_shell_callbacks(client_opts) do
    case Keyword.get(client_opts, :adapter_opts) do
      opts when is_list(opts) ->
        opts =
          case Keyword.fetch(opts, :allowed_tools) do
            {:ok, tools} when is_list(tools) ->
              Keyword.put(opts, :allowed_tools, Enum.filter(tools, &preallow?/1))

            {:ok, _invalid} ->
              Keyword.delete(opts, :allowed_tools)

            :error ->
              opts
          end

        Keyword.put(client_opts, :adapter_opts, opts)

      _ ->
        client_opts
    end
  end

  @doc "Read one unambiguous command and execution directory from ACP rawInput."
  def shell_input(call, workspace_root) do
    with {:ok, input} when is_map(input) <- one_value(call, [:rawInput], nil),
         {:ok, command} <- one_value(input, [:command, :cmd], nil),
         true <- is_binary(command) and command != "",
         {:ok, cwd} <- one_value(input, [:cwd, :workdir], workspace_root),
         {:ok, env} <- one_value(input, [:env], %{}) do
      {:ok, command, [cwd: cwd, env: env]}
    else
      _ -> {:error, :unverifiable_acp_shell_input}
    end
  end

  defp identities(name, call) do
    typed_ids = Enum.map(values(call, [:toolCallId]), &typed_tool_name/1)
    [name | values(call, [:name, :toolName, :tool_name, :kind])] ++ typed_ids
  end

  defp names(row), do: [row.kind | row.claude ++ row.grok]

  # `~` would be read as a directory of that name here and as the home directory
  # by the provider.
  defp plain_path?(path),
    do: is_binary(path) and not String.starts_with?(path, ["~", "file:"])

  defp shell_name?(name) when is_atom(name) and name not in [nil, true, false],
    do: shell_name?(Atom.to_string(name))

  defp shell_name?(name) when is_binary(name), do: String.downcase(name) in @shell_tools
  defp shell_name?(_), do: false

  defp preallow?(name) when is_binary(name) do
    # CLI allow rules support argument patterns and wildcards. A pattern must
    # never turn a removed exact shell pre-approval back into implicit authority.
    base = name |> String.split("(", parts: 2) |> hd()
    not shell_name?(base) and not String.contains?(name, ["*", "?"])
  end

  defp preallow?(_), do: false

  defp one_value(map, keys, default) do
    case values(map, keys) do
      [] -> {:ok, default}
      [value] -> {:ok, value}
      _ -> {:error, :ambiguous_acp_shell_input}
    end
  end

  defp values(map, keys) when is_map(map) do
    for key <- keys,
        form <- [key, Atom.to_string(key)],
        {:ok, value} <- [Map.fetch(map, form)],
        do: value
  end

  defp values(_map, _keys), do: []

  defp typed_tool_name(id) when is_binary(id) do
    case String.split(id, "__", parts: 2) do
      [name, _] -> name
      _ -> nil
    end
  end

  defp typed_tool_name(_id), do: nil
end
