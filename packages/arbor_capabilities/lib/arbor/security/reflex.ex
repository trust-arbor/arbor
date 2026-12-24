defmodule Arbor.Security.Reflex do
  @moduledoc """
  Instant safety checks that fire before capability authorization.

  Reflexes are fast pattern-based checks for obviously dangerous actions.
  They're checked before capabilities to fail fast on dangerous requests.

  ## Design Philosophy

  Reflexes are the first line of defense — they catch obvious mistakes before
  expensive authorization checks. They're:

  - **Fast** — Pattern matching, no database lookups
  - **Simple** — One pattern, one response
  - **Composable** — Multiple reflexes can be combined

  ## Built-in Reflexes

  Built-in reflexes protect against common dangerous patterns:

  | ID | Type | Response | Description |
  |----|------|----------|-------------|
  | `rm_rf_root` | pattern | block | `rm -rf /` and variants |
  | `sudo_su` | pattern | block | `sudo`/`su` commands |
  | `ssh_private_keys` | path | block | `~/.ssh/id_*` access |
  | `aws_credentials`, `netrc`, ... | path | block | `Arbor.Common.HomeCredentialPaths` |
  | `env_files` | path | warn | `.env*` file access |
  | `ssrf_metadata` | pattern | block | Cloud metadata (169.254.x.x) |

  See `Arbor.Security.Reflex.Builtin` for the complete list.

  ## Custom Reflexes

      # Register a project-specific reflex
      {:ok, reflex} = Arbor.Contracts.Security.Reflex.pattern(
        "block_prod_db",
        ~r/production.*database/i,
        :block,
        message: "Cannot access production database"
      )
      :ok = Arbor.Security.Reflex.register(:block_prod_db, reflex)

  ## Check Results

  - `:ok` — No reflex triggered, proceed to capability check
  - `{:blocked, reflex, message}` — Reflex blocked the action
  - `{:warned, warnings}` — Reflexes issued warnings but allowed

  ## Integration

  Reflexes are automatically checked by `Arbor.Security.authorize/3` before
  capability verification. `Arbor.Security.FileGuard` checks the blocking ones
  itself, for callers that ask it directly. You can also check directly:

      case Arbor.Security.Reflex.check(%{command: "rm -rf /"}) do
        :ok -> proceed_with_authorization()
        {:blocked, reflex, msg} -> deny_immediately(msg)
        {:warned, warnings} -> log_warnings_and_proceed(warnings)
      end
  """

  alias Arbor.Contracts.Security.Reflex, as: ReflexContract
  alias Arbor.Common.SafePath
  alias Arbor.Security.Reflex.Registry

  @home_spellings ["~", "$HOME", "${HOME}"]

  @type check_context :: %{
          optional(:command) => String.t(),
          optional(:path) => String.t(),
          optional(:file_path) => String.t(),
          optional(:workspace) => String.t(),
          optional(:resource) => String.t(),
          optional(:action) => atom(),
          optional(:url) => String.t(),
          optional(:data) => term()
        }

  @type check_result ::
          :ok
          | {:blocked, ReflexContract.t(), String.t()}
          | {:warned, [{ReflexContract.t(), String.t()}]}

  # ── Public API ──

  @doc """
  Check all enabled reflexes against a context.

  The context is a map that can contain various fields depending on
  what is being checked:

  - `:command` — Shell command string
  - `:path` — File path being accessed
  - `:file_path` — The same path as the caller spelled it, if that differs
  - `:workspace` — Directory that a relative `:file_path` starts from, or the
    `:path` if there is no `:file_path`
  - `:resource` — Resource URI
  - `:action` — Action being performed
  - `:url` — URL being accessed
  - `:data` — Arbitrary data for custom reflexes

  ## Examples

      # Check a shell command
      Arbor.Security.Reflex.check(%{command: "rm -rf /"})
      #=> {:blocked, %Reflex{id: "rm_rf_root", ...}, "Blocked: recursive delete..."}

      # Check a file path
      Arbor.Security.Reflex.check(%{path: "~/.ssh/id_rsa"})
      #=> {:blocked, %Reflex{id: "ssh_private_keys", ...}, "Blocked: access to SSH..."}

      # Check a URL
      Arbor.Security.Reflex.check(%{url: "http://169.254.169.254/latest/meta-data/"})
      #=> {:blocked, %Reflex{id: "ssrf_metadata", ...}, "Blocked: request to cloud..."}

  """
  @spec check(check_context()) :: check_result()
  def check(context) when is_map(context), do: check_all([context])

  @doc """
  Check all enabled reflexes against several contexts.

  The result is a block if any context is blocked, and otherwise holds the
  warnings of all of them. The reflexes are read once, and the links in their paths
  are followed once, which keeps thousands of contexts affordable.
  """
  @spec check_all([check_context(), ...]) :: check_result()
  def check_all([_ | _] = contexts) do
    reflexes = Registry.list(enabled_only: true)

    reflexes =
      if Enum.any?(contexts, &(named_paths(&1) != [])),
        do: with_globs(reflexes),
        else: Enum.map(reflexes, &{&1, []})

    {blocked, warnings} =
      Enum.reduce(contexts, {nil, []}, &evaluate_reflexes(reflexes, &1, &2))

    build_result(blocked, warnings)
  end

  @doc """
  Check only the enabled reflexes that block.

  Unlike `check/1` this has no side effects: it skips the reflexes that log or
  warn. It suits a caller that needs a yes or no, perhaps once per file.
  """
  @spec check_blocking(check_context()) :: :ok | {:blocked, ReflexContract.t(), String.t()}
  def check_blocking(context) when is_map(context), do: blocking_check().(context)

  @doc """
  `check_blocking/1` as a function, for many contexts.

  To follow the links in all protected paths takes milliseconds. The function has
  done it, so use it for one task, such as one search, and do not keep it.
  """
  @spec blocking_check() ::
          (check_context() -> :ok | {:blocked, ReflexContract.t(), String.t()})
  def blocking_check do
    reflexes =
      [enabled_only: true] |> Registry.list() |> Enum.filter(&(&1.response == :block))

    reflexes = with_globs(reflexes)

    fn context ->
      paths = requested_paths(context)

      reflexes
      |> Enum.find_value(fn {reflex, globs} ->
        if matches?(reflex, globs, context, paths), do: reflex
      end)
      |> build_result([])
    end
  end

  @doc """
  Check if a single reflex matches the given context.

  Useful for testing individual reflexes.

  A path reflex also matches a path that is spelled with `~`, `$HOME` or `..`, or
  that leads to the file through symlinks, whether or not the file exists yet.

  Letter case makes no difference, because the volume may ignore it, see
  `Arbor.Common.SafePath.fold_case/1`. A hard link is not recognized, and a request
  for a directory does not match a reflex for a file in it.
  """
  @spec matches?(ReflexContract.t(), check_context()) :: boolean()
  def matches?(%ReflexContract{} = reflex, context) do
    [{reflex, globs}] = with_globs([reflex])
    matches?(reflex, globs, context, requested_paths(context))
  end

  defp matches?(%ReflexContract{trigger: {:path, _glob}} = reflex, globs, _context, paths) do
    Enum.any?(globs, fn glob ->
      reflex = %{reflex | trigger: {:path, glob}}
      Enum.any?(paths, &ReflexContract.matches?(reflex, %{path: &1}))
    end)
  end

  defp matches?(reflex, _globs, context, _paths), do: ReflexContract.matches?(reflex, context)

  # A resource URI holds a normalized path: `..` is folded, `~/x` has become
  # `/~/x`, and a workspace root is left out. The caller opens the path it
  # spelled, so that one has to be looked at too.
  defp named_paths(context) do
    [Map.get(context, :path), caller_path(context)]
    |> Enum.filter(&is_binary/1)
    |> Enum.uniq()
  end

  defp requested_paths(context) do
    paths = named_paths(context)
    names = names(paths)
    real = SafePath.resolve_all_allow_missing(names)
    comparable(paths ++ names ++ Enum.map(names, &real_path(&1, real)))
  end

  defp caller_path(%{file_path: path, workspace: workspace})
       when is_binary(path) and is_binary(workspace) do
    if SafePath.absolute?(path), do: path, else: Path.join(workspace, path)
  end

  defp caller_path(%{path: path, workspace: workspace})
       when is_binary(path) and is_binary(workspace),
       do: Path.join(workspace, path)

  defp caller_path(context), do: Map.get(context, :file_path)

  # Each reflex with its globs in all spellings. The links of all of them are followed
  # together, because nearly all of these paths lie in the same home directory.
  defp with_globs(reflexes) do
    spelled =
      for reflex <- reflexes, globs = globs(reflex) do
        names = names(globs)
        {reflex, globs ++ names, Enum.map(names, &split_glob/1)}
      end

    real =
      for({_reflex, _names, parts} <- spelled, {fixed, _pattern} <- parts, fixed, do: fixed)
      |> SafePath.resolve_all_allow_missing()

    for {reflex, names, parts} <- spelled do
      real_names =
        for {fixed, pattern} <- parts, fixed, do: Path.join([real_path(fixed, real) | pattern])

      {reflex, comparable(names ++ real_names)}
    end
  end

  # `dir/**` covers `dir` itself as well, as it does in a capability URI.
  defp globs(%ReflexContract{trigger: {:path, glob}}),
    do: Enum.uniq([glob, String.replace_suffix(glob, "/**", "")])

  defp globs(_reflex), do: []

  # With the home directory filled in. A `..` after a link leads elsewhere once it is
  # folded, so the links are followed in both forms.
  defp names(paths) do
    paths
    |> Enum.flat_map(&fill_in_home/1)
    |> Enum.flat_map(&[&1, Path.expand(&1)])
    |> Enum.uniq()
  end

  defp comparable(paths), do: paths |> Enum.map(&SafePath.fold_case/1) |> Enum.uniq()

  defp fill_in_home(path) do
    case path |> String.trim_leading("/") |> Path.split() do
      [home | rest] when home in @home_spellings -> Enum.map(homes(), &Path.join([&1 | rest]))
      _ -> [path]
    end
  end

  # `$HOME` can change while the VM runs. `System.user_home/0` and `Path.expand/1`
  # keep the value it had at boot.
  defp homes do
    [System.get_env("HOME"), System.user_home()]
    |> Enum.filter(&(is_binary(&1) and &1 != ""))
    |> Enum.uniq()
  end

  # The part of a glob before its first wildcard can contain links too.
  defp split_glob(glob) do
    case glob |> Path.split() |> Enum.split_while(&(not String.contains?(&1, ["*", "?"]))) do
      {[], pattern} -> {nil, pattern}
      {fixed, pattern} -> {Path.join(fixed), pattern}
    end
  end

  # Only a path that cannot be followed (a link loop, a directory without
  # access) is left as it is.
  defp real_path(path, real) do
    case real[path] do
      {:ok, real_path} -> real_path
      {:error, :not_found} -> path
    end
  end

  @doc """
  Register a custom reflex.

  ## Options

  - `:force` — Overwrite existing reflex with same ID (default: false)

  ## Examples

      reflex = Reflex.pattern("my_check", ~r/dangerous/, :block)
      :ok = Arbor.Security.Reflex.register(:my_check, reflex)
  """
  @spec register(atom(), ReflexContract.t(), keyword()) ::
          {:error, :reflex_mutation_unauthorized}
  def register(_id, %ReflexContract{}, _opts \\ []),
    do: {:error, :reflex_mutation_unauthorized}

  @doc """
  Unregister a reflex by ID.

  Built-in reflexes can be unregistered if needed, but this is not recommended.

  ## Examples

      :ok = Arbor.Security.Reflex.unregister(:my_check)
  """
  @spec unregister(atom()) :: {:error, :reflex_mutation_unauthorized}
  def unregister(_id), do: {:error, :reflex_mutation_unauthorized}

  @doc """
  List all registered reflexes.

  ## Options

  - `:enabled_only` — Only return enabled reflexes (default: false)
  - `:sorted` — Sort by priority, highest first (default: true)
  """
  @spec list(keyword()) :: [ReflexContract.t()]
  def list(opts \\ []) do
    Registry.list(opts)
  end

  @doc """
  Get a reflex by ID.
  """
  @spec get(atom()) :: {:ok, ReflexContract.t()} | {:error, :not_found}
  def get(id) do
    Registry.get(id)
  end

  @doc """
  Enable or disable a reflex.
  """
  @spec set_enabled(atom(), boolean()) :: {:error, :reflex_mutation_unauthorized}
  def set_enabled(_id, enabled) when is_boolean(enabled),
    do: {:error, :reflex_mutation_unauthorized}

  @doc """
  Get reflex statistics.
  """
  @spec stats() :: map()
  def stats do
    Registry.stats()
  end

  # ── Private Functions ──

  # Evaluate all reflexes against the context, collecting blocks and warnings
  defp evaluate_reflexes(_reflexes, _context, {blocked, warnings}) when blocked != nil do
    {blocked, warnings}
  end

  defp evaluate_reflexes(reflexes, context, acc) do
    paths = requested_paths(context)
    Enum.reduce(reflexes, acc, &evaluate_single_reflex(&1, context, paths, &2))
  end

  # Skip evaluation if already blocked
  defp evaluate_single_reflex(_reflex_and_globs, _context, _paths, {blocked, warnings})
       when blocked != nil do
    {blocked, warnings}
  end

  # Evaluate a single reflex
  defp evaluate_single_reflex({reflex, globs}, context, paths, {nil, warnings}) do
    if matches?(reflex, globs, context, paths) do
      handle_reflex_match(reflex, context, warnings)
    else
      {nil, warnings}
    end
  end

  # Handle a reflex that matched
  defp handle_reflex_match(%{response: :block} = reflex, _context, warnings) do
    {reflex, warnings}
  end

  defp handle_reflex_match(%{response: :warn} = reflex, _context, warnings) do
    message = reflex.message || "Warning: reflex #{reflex.id} triggered"
    {nil, [{reflex, message} | warnings]}
  end

  defp handle_reflex_match(%{response: :log} = reflex, context, warnings) do
    emit_reflex_logged(reflex, context)
    {nil, warnings}
  end

  # Build the final result from evaluation
  defp build_result(blocked, _warnings) when blocked != nil do
    message = blocked.message || "Blocked by reflex: #{blocked.id}"
    {:blocked, blocked, message}
  end

  defp build_result(nil, warnings) when warnings != [] do
    {:warned, Enum.reverse(warnings)}
  end

  defp build_result(nil, []) do
    :ok
  end

  # ── Telemetry Emissions ──

  defp emit_reflex_logged(reflex, context) do
    Arbor.Security.Telemetry.emit(:reflex_logged, %{
      reflex_id: reflex.id,
      reflex_name: reflex.name,
      context: sanitize_context(context)
    })
  end

  # Don't include potentially sensitive data in signals
  defp sanitize_context(context) do
    context
    |> Map.take([:action, :resource])
    |> Map.put(:has_command, Map.has_key?(context, :command))
    |> Map.put(:has_path, Map.has_key?(context, :path))
    |> Map.put(:has_url, Map.has_key?(context, :url))
  end
end
