defmodule Arbor.Actions.File do
  @moduledoc """
  File system operations as Jido actions.

  This module provides Jido-compatible actions for common file operations
  with proper error handling and observability through Arbor.Signals.

  ## Path Safety

  When the context includes a `:workspace` key, all paths are validated
  using `Arbor.Common.SafePath.resolve_within/2` to prevent path traversal
  attacks. Without a workspace, paths are used as-is — callers are
  responsible for validation.

  ## Actions

  | Action | Description |
  |--------|-------------|
  | `Read` | Read content from a file |
  | `Write` | Write content to a file |
  | `List` | List directory contents |
  | `Glob` | Find files matching a pattern |
  | `Exists` | Check if a file or directory exists |

  ## Examples

      # Read a file within a workspace
      {:ok, result} = Arbor.Actions.File.Read.run(
        %{path: "lib/my_module.ex"},
        %{workspace: "/opt/arbor/workspace"}
      )
  """

  alias Arbor.Common.SafePath
  alias Arbor.Security.FileGuard

  @doc false
  def validate_path(path, context) do
    case Map.get(context, :workspace) do
      nil ->
        {:ok, path}

      workspace ->
        case SafePath.resolve_within(path, workspace) do
          {:ok, safe_path} -> {:ok, safe_path}
          {:error, _reason} -> {:error, "Path traversal denied: #{path}"}
        end
    end
  end

  @doc false
  def validate_read_path(path, context) do
    named_path = named_path(path, context)
    with {:ok, _real_path} <- validate_path(named_path, context), do: {:ok, named_path}
  end

  @doc """
  The absolute path that a call names. Links in it are not followed.

  A relative path starts at the workspace, or at the current directory if there is
  none. `Arbor.Actions` authorizes this path before the action runs, and the action
  asks about the same one again, so that the approval of the first covers the
  second. The spelling stays the one of the caller, because grants are written for
  the workspace as it was named: `/var` and not `/private/var` on macOS.

  Without a workspace and an agent, the path is returned as it is. So is an empty
  one, which names nothing and is refused later.
  """
  @spec named_path(String.t(), map()) :: String.t()
  def named_path(path, context) do
    workspace = Map.get(context, :workspace)

    cond do
      path == "" -> path
      is_nil(workspace) and is_nil(context[:agent_id]) -> path
      SafePath.absolute?(path) -> SafePath.normalize(path)
      true -> SafePath.normalize(Path.join(workspace || File.cwd!(), path))
    end
  end

  @doc """
  Check that `path` is in the workspace and that the agent may use it.

  Returns the path to work on.
  """
  @spec authorize_path(map(), String.t(), atom()) :: {:ok, String.t()} | {:error, term()}
  def authorize_path(context, path, operation) do
    with {:ok, named_path} <- validate_read_path(path, context),
         {:ok, authorized_path} <- authorize_file_op(context, named_path, operation) do
      validate_path(authorized_path, context)
    end
  end

  @doc """
  Authorize a file operation via Security.authorize + FileGuard.

  When an `agent_id` is in context, checks the agent's capabilities
  and validates the path via FileGuard (integrated into Security.authorize).
  Returns `{:ok, resolved_path}` on success or `{:error, reason}` on denial.

  A path that the trust profile blocks is refused, so a rule about a path also
  holds for an action with another address that opens files, like `skill_compile`.

  When no agent_id (system-level calls), passes through.
  """
  @spec authorize_file_op(map(), String.t(), atom()) ::
          {:ok, String.t()} | {:error, term()}
  def authorize_file_op(context, path, operation) do
    if context[:agent_id] do
      # Facade-level auth: check capability for the specific file operation.
      # Identity was already verified at the action layer — skip re-verification
      # to avoid nonce replay on signed_request.
      resource_uri = "arbor://fs/#{operation}"

      # If AuthContext is available and identity is verified, we can be explicit
      # about why we skip identity verification. Either way, facade auth never
      # re-verifies identity (that's the action layer's job).
      auth_opts =
        context
        |> Arbor.Actions.auth_scope()
        |> Keyword.merge(file_path: path, verify_identity: false)

      with :ok <- check_path_rules(context, path, operation) do
        case security_module().authorize(
               context[:agent_id],
               resource_uri,
               :execute,
               auth_opts
             ) do
          {:ok, :authorized, resolved_path} ->
            {:ok, resolved_path}

          {:ok, :authorized} ->
            {:ok, path}

          # Escalation: the op needs human approval and is NOT yet authorized.
          # This facade has no approval-wait, so DENY — never let it through.
          {:ok, :pending_approval, proposal_id} ->
            {:error, {:unauthorized, {:requires_approval, proposal_id}}}

          {:error, reason} ->
            {:error, {:unauthorized, reason}}

          # FAIL CLOSED on any unexpected shape. The previous `_ -> {:ok, path}`
          # default swallowed {:ok, :pending_approval, _} (and anything else) into
          # an allow — an approval bypass (2026-06-09 Sentinel finding).
          other ->
            {:error, {:unauthorized, {:unexpected_authz_result, other}}}
        end
      end
    else
      # No agent_id — system-level call, pass through
      {:ok, path}
    end
  end

  @doc false
  def read_validated_path(path, context) do
    case Map.get(context, :workspace) do
      workspace when is_binary(workspace) ->
        SafePath.read_within(path, workspace)

      _trusted_system_context ->
        case File.read(path) do
          {:ok, content} -> {:ok, content, path}
          {:error, reason} -> {:error, reason}
        end
    end
  end

  @doc false
  def read_authorized_file(context, path) do
    case Map.get(context, :agent_id) do
      agent_id when is_binary(agent_id) and agent_id != "" ->
        security = security_module()

        opts =
          context
          |> Arbor.Actions.auth_scope()
          |> Keyword.put(:verify_identity, false)

        with :ok <- check_path_rules(context, path, :read),
             true <- function_exported?(security, :read_authorized_file, 3) do
          case security.read_authorized_file(agent_id, path, opts) do
            {:ok, content, opened_path}
            when is_binary(content) and is_binary(opened_path) ->
              {:ok, content, opened_path}

            {:ok, :pending_approval, proposal_id} ->
              {:error, {:unauthorized, {:requires_approval, proposal_id}}}

            {:error, reason} ->
              {:error, {:unauthorized, reason}}

            other ->
              {:error, {:unauthorized, {:unexpected_authz_result, other}}}
          end
        else
          false -> {:error, {:unauthorized, :file_read_boundary_unavailable}}
          {:error, _reason} = error -> error
        end

      _trusted_system_context ->
        read_validated_path(path, context)
    end
  end

  @doc """
  Authorize a search below `path`, and return a check for what it comes across.

  Only `path` itself was authorized. A link can lead out of it, the grant can
  exclude a file, and the trust profile can have a stricter rule for a part of it.
  A person who approved `path` has approved that part too, unless a rule blocks it.
  """
  @spec authorize_search(map(), String.t()) ::
          {:ok, String.t(), (String.t() -> boolean())} | {:error, term()}
  def authorize_search(context, path) do
    # Looked up first, because the authorization spends a grant for one use.
    grant = read_grant(context, path)

    with {:ok, safe_path} <- authorize_path(context, path, :read) do
      # Without a grant, the authorization can have minted one.
      grant = grant || read_grant(context, path)
      allowed? = if grant, do: FileGuard.path_check(grant, :read), else: fn _path -> false end
      named_path = named_path(path, context)

      readable? = fn found ->
        match?({:ok, _path}, validate_path(found, context)) and
          (is_nil(context[:agent_id]) or
             (allowed?.(found) and
                rules_permit?(context, grant, renamed(found, safe_path, named_path))))
      end

      {:ok, safe_path, readable?}
    end
  end

  @doc false
  def read_grant(context, path) do
    with agent_id when agent_id != nil <- context[:agent_id],
         {:ok, _path, capability} <-
           FileGuard.authorize_with_capability(agent_id, named_path(path, context), :read) do
      capability
    else
      _none -> nil
    end
  end

  # An approval holds for the path as the call named it.
  defp renamed(found, safe_path, named_path) do
    case Path.relative_to(found, safe_path) do
      "." -> named_path
      relative -> Path.join(named_path, relative)
    end
  end

  # Whether `path` may be read under `grant` without asking anybody.
  @doc false
  def rules_permit?(_context, nil, _path), do: false

  def rules_permit?(context, grant, path) do
    uri = FileGuard.resource_uri(:read, path)
    Arbor.Trust.permits?(grant, context[:agent_id], uri, Arbor.Actions.auth_scope(context))
  end

  @doc "Refuse a path that the trust profile of the agent blocks."
  @spec check_path_rules(map(), String.t(), atom()) :: :ok | {:error, term()}
  def check_path_rules(context, path, operation) do
    uri = FileGuard.resource_uri(operation, named_path(path, context))

    if Arbor.Trust.denied?(context[:agent_id], uri, Arbor.Actions.auth_scope(context)) do
      Arbor.Security.record_authorization(context[:agent_id], uri, {:denied, :policy_denied})
      {:error, {:unauthorized, :policy_denied}}
    else
      :ok
    end
  end

  # Security module, overridable via config for tests / deployment swaps.
  defp security_module, do: Application.get_env(:arbor_actions, :security_module, Arbor.Security)

  defmodule Read do
    alias Arbor.Actions.Observations, as: ActionObservations

    @moduledoc """
    Read content from a file.

    ## Parameters

    | Name | Type | Required | Description |
    |------|------|----------|-------------|
    | `path` | string | yes | Path to the file to read |
    | `encoding` | atom | no | File encoding (default: :utf8) |

    ## Returns

    - `path` - The file path
    - `content` - The file content
    - `size` - File size in bytes
    """

    use Jido.Action,
      name: "file_read",
      description: "Read content from a file",
      category: "file",
      tags: ["file", "read", "io"],
      schema: [
        path: [
          type: :string,
          required: true,
          doc: "Path to the file to read"
        ],
        encoding: [
          type: {:in, [:utf8, :latin1, :binary]},
          default: :utf8,
          doc: "File encoding"
        ]
      ]

    @doc """
    Declares taint roles for File.Read parameters.

    Control parameters:
    - `path` - Which file to read affects security boundary

    Data parameters:
    - `encoding` - Just affects how content is decoded
    """
    @spec taint_roles() :: %{atom() => Arbor.Actions.Taint.role()}
    def taint_roles do
      %{
        path: {:control, requires: [:path_traversal]},
        encoding: :data
      }
    end

    # Provenance (taint-tracking-rebuild Phase 1): file content is untrusted when
    # read from a foreign/shared/sensitive location (/tmp, downloads, secrets);
    # workspace reads assert no provenance (nil) rather than laundering to trusted.
    # Params may arrive with string OR atom keys (pre/post schema atomization).
    @doc false
    def output_taint(params),
      do: Arbor.Actions.Taint.path_provenance(params[:path] || params["path"])

    @impl true
    @spec run(map(), map()) :: {:ok, map()} | {:error, String.t()}
    def run(params, context) when is_map(params) do
      path = params[:path] || params["path"]
      encoding = params[:encoding] || params["encoding"] || :utf8

      if is_binary(path) and path != "" do
        case Arbor.Actions.File.validate_read_path(path, context) do
          {:ok, safe_path} ->
            ActionObservations.emit_started(__MODULE__, params)

            case Arbor.Actions.File.read_authorized_file(context, safe_path) do
              {:ok, content, opened_path} ->
                content = maybe_decode_content(content, encoding)

                result = %{
                  path: opened_path,
                  content: content,
                  size: byte_size(content)
                }

                ActionObservations.emit_completed(__MODULE__, %{
                  path: opened_path,
                  size: byte_size(content)
                })

                {:ok, result}

              {:error, reason} ->
                ActionObservations.emit_failed(__MODULE__, reason)
                {:error, "Failed to read file '#{path}': #{format_posix_error(reason)}"}
            end

          {:error, reason} ->
            ActionObservations.emit_failed(__MODULE__, reason)
            {:error, "Failed to read file '#{path}': #{format_posix_error(reason)}"}
        end
      else
        {:error, "File.Read requires a path"}
      end
    end

    defp maybe_decode_content(content, :binary), do: content

    defp maybe_decode_content(content, _encoding) do
      case :unicode.characters_to_binary(content, :utf8) do
        {:error, _, _} -> content
        {:incomplete, _, _} -> content
        binary -> binary
      end
    end

    defp format_posix_error(:enoent), do: "file not found"
    defp format_posix_error(:eacces), do: "permission denied"
    defp format_posix_error(:eisdir), do: "is a directory"
    defp format_posix_error(:enomem), do: "not enough memory"
    defp format_posix_error(reason), do: inspect(reason)
  end

  defmodule Write do
    alias Arbor.Actions.Observations, as: ActionObservations

    @moduledoc """
    Write content to a file.

    ## Parameters

    | Name | Type | Required | Description |
    |------|------|----------|-------------|
    | `path` | string | yes | Path to the file to write |
    | `content` | string | yes | Content to write |
    | `create_dirs` | boolean | no | Create parent directories if needed (default: false) |
    | `mode` | atom | no | Write mode: :write or :append (default: :write) |

    ## Returns

    - `path` - The file path
    - `bytes_written` - Number of bytes written
    """

    use Jido.Action,
      name: "file_write",
      description: "Write content to a file",
      category: "file",
      tags: ["file", "write", "io"],
      schema: [
        path: [
          type: :string,
          required: true,
          doc: "Path to the file to write"
        ],
        content: [
          type: :string,
          required: true,
          doc: "Content to write to the file"
        ],
        create_dirs: [
          type: :boolean,
          default: false,
          doc: "Create parent directories if they don't exist"
        ],
        mode: [
          type: {:in, [:write, :append]},
          default: :write,
          doc: "Write mode - :write overwrites, :append adds to end"
        ]
      ]

    @doc """
    Declares taint roles for File.Write parameters.

    Control parameters:
    - `path` - Which file to write affects security boundary
    - `mode` - Write mode affects how file is modified

    Data parameters:
    - `content` - Just the data being written
    - `create_dirs` - Boolean flag, doesn't affect security
    """
    @spec taint_roles() :: %{atom() => Arbor.Actions.Taint.role()}
    def taint_roles do
      %{
        path: {:control, requires: [:path_traversal]},
        mode: :control,
        content: :data,
        create_dirs: :data
      }
    end

    @impl true
    @spec run(map(), map()) :: {:ok, map()} | {:error, String.t()}
    def run(%{path: path, content: content} = params, context) do
      with {:ok, safe_path} <- Arbor.Actions.File.authorize_path(context, path, :write) do
        ActionObservations.emit_started(__MODULE__, %{
          path: safe_path,
          size: byte_size(content)
        })

        create_dirs = params[:create_dirs] || false
        mode = params[:mode] || :write

        # Create parent directories if requested
        if create_dirs do
          File.mkdir_p(Path.dirname(safe_path))
        end

        result =
          case mode do
            :write -> File.write(safe_path, content)
            :append -> File.write(safe_path, content, [:append])
          end

        case result do
          :ok ->
            result = %{
              path: safe_path,
              bytes_written: byte_size(content)
            }

            ActionObservations.emit_completed(__MODULE__, result)
            {:ok, result}

          {:error, reason} ->
            ActionObservations.emit_failed(__MODULE__, reason)
            {:error, "Failed to write file '#{safe_path}': #{format_posix_error(reason)}"}
        end
      end
    end

    defp format_posix_error(:enoent), do: "directory not found"
    defp format_posix_error(:eacces), do: "permission denied"
    defp format_posix_error(:enospc), do: "no space left on device"
    defp format_posix_error(:erofs), do: "read-only file system"
    defp format_posix_error(reason), do: inspect(reason)
  end

  defmodule List do
    alias Arbor.Actions.Observations, as: ActionObservations

    @moduledoc """
    List directory contents.

    ## Parameters

    | Name | Type | Required | Description |
    |------|------|----------|-------------|
    | `path` | string | yes | Path to the directory to list |
    | `include_hidden` | boolean | no | Include hidden files (default: false) |
    | `include_dirs` | boolean | no | Include directories in results (default: true) |

    ## Returns

    - `path` - The directory path
    - `entries` - List of entry names
    - `count` - Number of entries
    """

    use Jido.Action,
      name: "file_list",
      description: "List directory contents",
      category: "file",
      tags: ["file", "directory", "list"],
      schema: [
        path: [
          type: :string,
          required: true,
          doc: "Path to the directory to list"
        ],
        include_hidden: [
          type: :boolean,
          default: false,
          doc: "Include hidden files (starting with .)"
        ],
        include_dirs: [
          type: :boolean,
          default: true,
          doc: "Include directories in results"
        ]
      ]

    @impl true
    @spec run(map(), map()) :: {:ok, map()} | {:error, String.t()}
    def run(%{path: path} = params, context) do
      with {:ok, safe_path} <- Arbor.Actions.File.authorize_path(context, path, :list) do
        ActionObservations.emit_started(__MODULE__, params)

        include_hidden = params[:include_hidden] || false
        include_dirs = Map.get(params, :include_dirs, true)

        case File.ls(safe_path) do
          {:ok, entries} ->
            entries =
              entries
              |> maybe_filter_hidden(include_hidden)
              |> maybe_filter_dirs(safe_path, include_dirs)
              |> Enum.sort()

            result = %{
              path: safe_path,
              entries: entries,
              count: length(entries)
            }

            ActionObservations.emit_completed(__MODULE__, %{
              path: safe_path,
              count: length(entries)
            })

            {:ok, result}

          {:error, reason} ->
            ActionObservations.emit_failed(__MODULE__, reason)
            {:error, "Failed to list directory '#{safe_path}': #{format_posix_error(reason)}"}
        end
      end
    end

    defp maybe_filter_hidden(entries, true), do: entries

    defp maybe_filter_hidden(entries, false) do
      Enum.reject(entries, &String.starts_with?(&1, "."))
    end

    defp maybe_filter_dirs(entries, _path, true), do: entries

    defp maybe_filter_dirs(entries, path, false) do
      Enum.reject(entries, fn entry ->
        File.dir?(Path.join(path, entry))
      end)
    end

    defp format_posix_error(:enoent), do: "directory not found"
    defp format_posix_error(:eacces), do: "permission denied"
    defp format_posix_error(:enotdir), do: "not a directory"
    defp format_posix_error(reason), do: inspect(reason)
  end

  defmodule Glob do
    alias Arbor.Actions.Observations, as: ActionObservations

    @moduledoc """
    Find files matching a glob pattern.

    ## Parameters

    | Name | Type | Required | Description |
    |------|------|----------|-------------|
    | `pattern` | string | yes | Glob pattern (e.g., "**/*.ex") |
    | `base_path` | string | no | Base directory for relative patterns |
    | `match_dot` | boolean | no | Match hidden files (default: false) |

    ## Returns

    - `pattern` - The glob pattern used
    - `matches` - List of matching file paths
    - `count` - Number of matches
    """

    use Jido.Action,
      name: "file_glob",
      description: "Find files matching a glob pattern",
      category: "file",
      tags: ["file", "glob", "search"],
      schema: [
        pattern: [
          type: :string,
          required: true,
          doc: "Glob pattern to match (e.g., '**/*.ex')"
        ],
        base_path: [
          type: :string,
          doc: "Base directory for relative patterns"
        ],
        match_dot: [
          type: :boolean,
          default: false,
          doc: "Match hidden files and directories"
        ]
      ]

    @impl true
    @spec run(map(), map()) :: {:ok, map()} | {:error, String.t()}
    def run(%{pattern: pattern} = params, context) do
      base_path = base_path(params, context)

      # Agent calls must bind the pattern to an authorized directory. System-level
      # calls retain the legacy base-less behavior for internal utilities.
      with :ok <- require_authorized_base(context, base_path),
           {:ok, safe_base, readable?} <- authorize_glob(context, base_path),
           :ok <- reject_pattern_escape(pattern, safe_base) do
        ActionObservations.emit_started(__MODULE__, params)
        match_dot = params[:match_dot] || false

        full_pattern =
          if safe_base do
            Path.join(safe_base, pattern)
          else
            pattern
          end

        opts = if match_dot, do: [match_dot: true], else: []

        matches =
          full_pattern
          |> Path.wildcard(opts)
          |> in_readable_directories(readable?)
          |> Enum.sort()

        result = %{
          pattern: full_pattern,
          matches: matches,
          count: length(matches)
        }

        ActionObservations.emit_completed(__MODULE__, %{
          pattern: full_pattern,
          count: length(matches)
        })

        {:ok, result}
      end
    end

    @doc "The directory that the pattern starts at, or nil."
    @spec base_path(map(), map()) :: String.t() | nil
    def base_path(params, context) do
      case Map.get(params, :base_path) || Map.get(params, "base_path") do
        nil -> Map.get(context, :workspace) || Map.get(context, "workspace")
        "" -> Map.get(context, :workspace) || Map.get(context, "workspace")
        base_path -> base_path
      end
    end

    defp require_authorized_base(context, nil) do
      case Map.get(context, :agent_id) || Map.get(context, "agent_id") do
        agent_id when is_binary(agent_id) and agent_id != "" ->
          {:error, "Agent file_glob requires an authorized base_path or workspace"}

        _ ->
          :ok
      end
    end

    defp require_authorized_base(_context, _base_path), do: :ok

    defp authorize_glob(_context, nil), do: {:ok, nil, fn _directory -> true end}

    defp authorize_glob(context, base_path),
      do: Arbor.Actions.File.authorize_search(context, base_path)

    # To see the name of a file is to read its directory.
    defp in_readable_directories(matches, readable?) do
      matches
      |> Enum.group_by(&Path.dirname/1)
      |> Enum.filter(fn {directory, _matches} -> readable?.(directory) end)
      |> Enum.flat_map(fn {_directory, matches} -> matches end)
    end

    # SECURITY (codex path-traversal.file-glob-pattern-base-escape): when a base
    # directory is authorized, the glob PATTERN must not climb out of it. Pre-fix,
    # `Path.join(safe_base, "../sibling/**/*.ex")` enumerated files outside the
    # authorized base — the base was capability-checked but the pattern wasn't.
    # A `..` segment or absolute glob pattern is never legitimate when a base is
    # in play (patterns descend from the base), so reject it. Agent calls are
    # required to have a base; the nil clause remains for trusted system calls.
    defp reject_pattern_escape(_pattern, nil), do: :ok

    defp reject_pattern_escape(pattern, _safe_base) do
      cond do
        Path.type(pattern) == :absolute ->
          {:error, "Glob pattern must be relative when a base_path or workspace is set"}

        ".." in Path.split(pattern) ->
          {:error, "Glob pattern may not contain '..' path traversal"}

        true ->
          :ok
      end
    end
  end

  defmodule Exists do
    alias Arbor.Actions.Observations, as: ActionObservations

    @moduledoc """
    Check if a file or directory exists.

    ## Parameters

    | Name | Type | Required | Description |
    |------|------|----------|-------------|
    | `path` | string | yes | Path to check |

    ## Returns

    - `path` - The checked path
    - `exists` - Whether the path exists
    - `type` - Type if exists: :file, :directory, or :other
    - `size` - File size in bytes (only if regular file)
    """

    use Jido.Action,
      name: "file_exists",
      description: "Check if a file or directory exists",
      category: "file",
      tags: ["file", "exists", "check"],
      schema: [
        path: [
          type: :string,
          required: true,
          doc: "Path to check for existence"
        ]
      ]

    @impl true
    @spec run(map(), map()) :: {:ok, map()} | {:error, String.t()}
    def run(%{path: path} = params, context) do
      with {:ok, safe_path} <- Arbor.Actions.File.authorize_path(context, path, :read) do
        ActionObservations.emit_started(__MODULE__, params)

        result =
          case File.stat(safe_path) do
            {:ok, %{type: :regular, size: size}} ->
              %{path: safe_path, exists: true, type: :file, size: size}

            {:ok, %{type: :directory}} ->
              %{path: safe_path, exists: true, type: :directory, size: nil}

            {:ok, %{type: type}} ->
              %{path: safe_path, exists: true, type: :other, file_type: type, size: nil}

            {:error, :enoent} ->
              %{path: safe_path, exists: false, type: nil, size: nil}

            {:error, _reason} ->
              %{path: safe_path, exists: true, type: :unknown, size: nil}
          end

        ActionObservations.emit_completed(__MODULE__, %{
          path: safe_path,
          exists: result.exists
        })

        {:ok, result}
      end
    end
  end

  defmodule Edit do
    alias Arbor.Actions.Observations, as: ActionObservations

    @moduledoc """
    Targeted string replacement in a file.

    Unlike Write which does a full overwrite, Edit performs targeted find-and-replace
    operations. This is the essential action for code-modifying agents.

    ## Parameters

    | Name | Type | Required | Description |
    |------|------|----------|-------------|
    | `path` | string | yes | Path to the file |
    | `old_string` | string | yes | String to find and replace |
    | `new_string` | string | yes | Replacement string |
    | `replace_all` | boolean | no | Replace all occurrences (default: false) |

    ## Returns

    - `path` - The file path
    - `replacements_made` - Number of replacements made
    - `preview` - Preview of the modified content (first 100 chars around first change)

    ## Examples

        {:ok, result} = Arbor.Actions.File.Edit.run(
          %{path: "/tmp/code.ex", old_string: "foo", new_string: "bar"},
          %{}
        )
        result.replacements_made  # => 1
    """

    use Jido.Action,
      name: "file_edit",
      description: "Targeted string replacement in a file",
      category: "file",
      tags: ["file", "edit", "replace"],
      schema: [
        path: [
          type: :string,
          required: true,
          doc: "Path to the file to edit"
        ],
        old_string: [
          type: :string,
          required: true,
          doc: "String to find and replace"
        ],
        new_string: [
          type: :string,
          required: true,
          doc: "Replacement string"
        ],
        replace_all: [
          type: :boolean,
          default: false,
          doc: "Replace all occurrences (default: replace first only)"
        ]
      ]

    @impl true
    @spec run(map(), map()) :: {:ok, map()} | {:error, String.t()}
    def run(%{path: path, old_string: old_string, new_string: new_string} = params, context) do
      replace_all = params[:replace_all] || false

      with {:ok, safe_path} <- Arbor.Actions.File.authorize_path(context, path, :write),
           :ok <-
             (
               ActionObservations.emit_started(__MODULE__, %{path: safe_path})
               :ok
             ),
           {:ok, content} <- read_file(safe_path),
           {:ok, new_content, count} <-
             perform_replacement(content, old_string, new_string, replace_all),
           :ok <- write_file(safe_path, new_content) do
        result = %{
          path: safe_path,
          replacements_made: count,
          preview: generate_preview(new_content, new_string)
        }

        ActionObservations.emit_completed(__MODULE__, %{
          path: safe_path,
          replacements_made: count
        })

        {:ok, result}
      else
        {:error, reason} ->
          ActionObservations.emit_failed(__MODULE__, reason)
          {:error, reason}
      end
    end

    defp read_file(path) do
      case File.read(path) do
        {:ok, content} ->
          {:ok, content}

        {:error, :enoent} ->
          {:error, "File not found: #{path}"}

        {:error, :eacces} ->
          {:error, "Permission denied: #{path}"}

        {:error, :eisdir} ->
          {:error, "Path is a directory: #{path}"}

        {:error, reason} ->
          {:error, "Failed to read file '#{path}': #{format_posix_error(reason)}"}
      end
    end

    defp perform_replacement(_content, old_string, _new_string, _replace_all)
         when not is_binary(old_string) or old_string == "" do
      {:error, "old_string must be a non-empty string"}
    end

    defp perform_replacement(content, old_string, new_string, _replace_all)
         when content == old_string do
      # Special case: entire content matches
      {:ok, new_string, 1}
    end

    defp perform_replacement(content, old_string, new_string, replace_all) do
      if String.contains?(content, old_string) do
        {new_content, count} =
          if replace_all do
            count = count_occurrences(content, old_string)
            {String.replace(content, old_string, new_string), count}
          else
            {String.replace(content, old_string, new_string, global: false), 1}
          end

        {:ok, new_content, count}
      else
        {:error, "String not found in file: #{truncate(old_string, 50)}"}
      end
    end

    defp count_occurrences(content, substring) do
      # Count non-overlapping occurrences
      content
      |> String.split(substring)
      |> length()
      |> Kernel.-(1)
    end

    defp write_file(path, content) do
      case File.write(path, content) do
        :ok ->
          :ok

        {:error, :eacces} ->
          {:error, "Permission denied: #{path}"}

        {:error, :enospc} ->
          {:error, "No space left on device"}

        {:error, :erofs} ->
          {:error, "Read-only file system"}

        {:error, reason} ->
          {:error, "Failed to write file '#{path}': #{format_posix_error(reason)}"}
      end
    end

    defp generate_preview(content, new_string) do
      # Find first occurrence of new_string and show context
      case :binary.match(content, new_string) do
        {start, _len} ->
          preview_start = max(0, start - 20)
          preview_length = min(100, byte_size(content) - preview_start)
          String.slice(content, preview_start, preview_length)

        :nomatch ->
          String.slice(content, 0, 100)
      end
    end

    defp truncate(string, max_len) when byte_size(string) > max_len do
      String.slice(string, 0, max_len - 3) <> "..."
    end

    defp truncate(string, _max_len), do: string

    defp format_posix_error(:enoent), do: "file not found"
    defp format_posix_error(:eacces), do: "permission denied"
    defp format_posix_error(:eisdir), do: "is a directory"
    defp format_posix_error(:enospc), do: "no space left on device"
    defp format_posix_error(:erofs), do: "read-only file system"
    defp format_posix_error(:enomem), do: "not enough memory"
    defp format_posix_error(reason), do: inspect(reason)
  end

  defmodule Search do
    alias Arbor.Actions.Observations, as: ActionObservations

    @moduledoc """
    Search file contents by pattern.

    Searches for a pattern (regex or literal string) within files. Can search
    a single file or recursively search a directory with glob filtering.

    A match shows text of the file, so files that the agent may not read are
    left out, and the result does not mention them.

    ## Parameters

    | Name | Type | Required | Description |
    |------|------|----------|-------------|
    | `pattern` | string | yes | Search pattern (regex or literal) |
    | `path` | string | yes | File or directory to search |
    | `glob` | string | no | File filter pattern (e.g., "*.ex") |
    | `max_results` | integer | no | Maximum matches to return (default: 50) |
    | `context_lines` | integer | no | Lines of context around match (default: 2) |
    | `regex` | boolean | no | Treat pattern as regex (default: false) |

    ## Returns

    - `matches` - List of matches, each with `file`, `line`, `content`
    - `count` - Total number of matches found

    ## Examples

        {:ok, result} = Arbor.Actions.File.Search.run(
          %{pattern: "defmodule", path: "/path/to/project", glob: "*.ex"},
          %{}
        )
        result.matches  # => [%{file: "lib/foo.ex", line: 1, content: "defmodule Foo do"}]
    """

    use Jido.Action,
      name: "file_search",
      description: "Search file contents by pattern",
      category: "file",
      tags: ["file", "search", "grep"],
      schema: [
        pattern: [
          type: :string,
          required: true,
          doc: "Search pattern (regex or literal string)"
        ],
        path: [
          type: :string,
          required: true,
          doc: "File or directory to search"
        ],
        glob: [
          type: :string,
          doc: "File filter pattern (e.g., '*.ex')"
        ],
        max_results: [
          type: :integer,
          default: 50,
          doc: "Maximum number of matches to return"
        ],
        context_lines: [
          type: :integer,
          default: 2,
          doc: "Lines of context to include around matches"
        ],
        regex: [
          type: :boolean,
          default: false,
          doc: "Treat pattern as a regular expression"
        ]
      ]

    # Provenance (taint-tracking-rebuild Phase 1): search matches are file
    # content from disk — untrusted when the searched path is foreign/shared.
    @doc false
    def output_taint(params),
      do: Arbor.Actions.Taint.path_provenance(params[:path] || params["path"])

    @impl true
    @spec run(map(), map()) :: {:ok, map()} | {:error, String.t()}
    def run(%{pattern: pattern, path: path} = params, context) do
      max_results = params[:max_results] || 50
      ctx_lines = params[:context_lines] || 2
      glob_pattern = params[:glob]
      use_regex = params[:regex] || false

      with {:ok, safe_path, readable?} <- Arbor.Actions.File.authorize_search(context, path),
           :ok <-
             (
               ActionObservations.emit_started(__MODULE__, %{
                 path: safe_path,
                 pattern: pattern
               })

               :ok
             ),
           {:ok, search_pattern} <- compile_pattern(pattern, use_regex),
           {:ok, files} <- get_files_to_search(safe_path, glob_pattern),
           select = &readable_matches(&1, readable?, max_results),
           {:ok, matches} <-
             search_files(files, pattern, search_pattern, use_regex, ctx_lines, select) do
        result = %{
          matches: matches,
          count: length(matches)
        }

        ActionObservations.emit_completed(__MODULE__, %{
          path: path,
          count: length(matches)
        })

        {:ok, result}
      else
        {:error, reason} ->
          ActionObservations.emit_failed(__MODULE__, reason)
          {:error, reason}
      end
    end

    # Refused matches must not count towards the limit: whether other matches still
    # fit would tell what the refused file contains.
    defp readable_matches(matches, readable?, max_results) do
      matches
      |> Stream.chunk_by(& &1.file)
      |> Stream.filter(fn [%{file: file} | _] -> readable?.(file) end)
      |> Stream.concat()
      |> Enum.take(max_results)
    end

    @max_pattern_length 500

    defp compile_pattern(pattern, false) do
      if String.length(pattern) > @max_pattern_length do
        {:error, "Pattern too long (max #{@max_pattern_length} characters)"}
      else
        # Literal string search - escape regex special characters
        escaped = Regex.escape(pattern)
        # credo:disable-for-next-line Credo.Check.Security.UnsafeRegexCompile
        {:ok, Regex.compile!(escaped)}
      end
    end

    defp compile_pattern(pattern, true) do
      if String.length(pattern) > @max_pattern_length do
        {:error, "Pattern too long (max #{@max_pattern_length} characters)"}
      else
        # credo:disable-for-next-line Credo.Check.Security.UnsafeRegexCompile
        case Regex.compile(pattern) do
          {:ok, regex} -> {:ok, regex}
          {:error, _} -> {:error, "Invalid regex pattern: #{pattern}"}
        end
      end
    end

    defp get_files_to_search(path, glob_pattern) do
      cond do
        File.regular?(path) ->
          {:ok, [path]}

        File.dir?(path) ->
          pattern =
            if glob_pattern,
              do: Path.join(path, "**/" <> glob_pattern),
              else: Path.join(path, "**/*")

          files = Path.wildcard(pattern) |> Enum.filter(&File.regular?/1)
          {:ok, files}

        true ->
          {:error, "Path does not exist: #{path}"}
      end
    end

    # Search dispatcher — picks the fastest available scanner:
    #   ripgrep > grep > BEAM-native
    #
    # ripgrep and grep do the scanning in native code (fast on large
    # codebases). They return file:line matches; we re-read each
    # matched file once in BEAM to extract the `context_lines`-style
    # multi-line content so the output shape is identical regardless
    # of strategy.
    #
    # BEAM-native stays as the fallback for environments without rg or
    # grep, and is also used when the file list is empty (no point
    # shelling out for nothing). It's also the most portable path —
    # no dependency on external binaries.
    #
    # Each strategy passes its matches to `select`, which picks the ones to
    # return.
    defp search_files([], _pattern, _regex, _use_regex, _ctx, _select), do: {:ok, []}

    defp search_files(files, pattern, regex, use_regex, ctx_lines, select) do
      strategy =
        case Process.get(:__arbor_file_search_force_strategy__) do
          nil -> detect_strategy()
          forced -> forced
        end

      case strategy do
        :ripgrep ->
          ripgrep_search(files, pattern, use_regex, ctx_lines, select)

        # grep's `-E` engine is POSIX ERE, which does NOT understand
        # PCRE escapes (`\d`, `\w`, `\b`, lookarounds, …). The compiled
        # `regex` we validated up front is PCRE (Elixir `Regex`), so
        # handing a PCRE pattern to grep silently mis-matches — e.g.
        # `foo\d+bar` matches a literal `d` under ERE and finds nothing.
        # ripgrep happens to be PCRE-compatible; grep is not. So in
        # regex mode never use grep — run the BEAM path, which uses the
        # already-compiled PCRE `regex` and keeps semantics identical to
        # ripgrep and to the action's documented behavior.
        :grep when use_regex ->
          beam_search(files, regex, ctx_lines, select)

        :grep ->
          grep_search(files, pattern, use_regex, ctx_lines, select)

        :beam ->
          beam_search(files, regex, ctx_lines, select)
      end
    end

    # Cheap detection on each call. `System.find_executable/1` is a
    # PATH walk, ~microseconds. No need for caching that introduces
    # staleness when an operator installs rg mid-session.
    defp detect_strategy do
      cond do
        System.find_executable("rg") -> :ripgrep
        System.find_executable("grep") -> :grep
        true -> :beam
      end
    end

    # ── ripgrep strategy ───────────────────────────────────────────

    defp ripgrep_search(files, pattern, use_regex, ctx_lines, select) do
      # `-N --no-heading` → uniform `file:line:content` output
      # `--color=never`   → no ANSI noise
      # `-F`              → literal instead of regex matching
      # `-e`              → the next argument is the pattern. Without it, a
      #                     pattern like `--pre=/bin/sh` is an option, and
      #                     ripgrep runs that command on every file.
      literal = if use_regex, do: [], else: ["-F"]

      args =
        ["-n", "--no-heading", "--color=never", "--with-filename"] ++
          literal ++ ["-e", pattern, "--" | files]

      try do
        case System.cmd("rg", args, stderr_to_stdout: false) do
          {output, 0} ->
            {:ok, parse_tool_output_and_context(output, ctx_lines, select)}

          {_output, 1} ->
            # rg's "no matches" exit code
            {:ok, []}

          {error, _code} ->
            # rg ran but failed (bad pattern, etc.). Fall back to BEAM
            # so the search still returns something useful.
            require Logger
            Logger.debug("[File.Search] rg returned non-zero, falling back: #{error}")
            beam_search_from_files(files, pattern, use_regex, ctx_lines, select)
        end
      rescue
        e ->
          require Logger
          Logger.debug("[File.Search] rg raised, falling back: #{Exception.message(e)}")
          beam_search_from_files(files, pattern, use_regex, ctx_lines, select)
      end
    end

    # ── grep strategy ──────────────────────────────────────────────

    defp grep_search(files, pattern, use_regex, ctx_lines, select) do
      # `-n -H` → line numbers + filename on every line, even for
      #           single-file searches (consistent parse path).
      # `-F` literal, `-E` extended-regex, default basic-regex. Use `-E`
      # for regex mode so character classes / alternation work without
      # backslash-escaping.
      pattern_flag = if use_regex, do: "-E", else: "-F"

      args = ["-n", "-H", pattern_flag, "--", pattern | files]

      try do
        case System.cmd("grep", args, stderr_to_stdout: false) do
          {output, 0} ->
            {:ok, parse_tool_output_and_context(output, ctx_lines, select)}

          {_output, 1} ->
            # grep's "no matches"
            {:ok, []}

          {error, _code} ->
            require Logger
            Logger.debug("[File.Search] grep returned non-zero, falling back: #{error}")
            beam_search_from_files(files, pattern, use_regex, ctx_lines, select)
        end
      rescue
        e ->
          require Logger
          Logger.debug("[File.Search] grep raised, falling back: #{Exception.message(e)}")
          beam_search_from_files(files, pattern, use_regex, ctx_lines, select)
      end
    end

    # ── Output parsing (shared by rg + grep) ───────────────────────

    # Both rg and grep emit `file:line:content` on stdout, one match
    # per line. Parse into match records, group by file, re-read each
    # file in BEAM to extract `context_lines`-style multi-line content
    # so the output shape is identical to the BEAM-native path.
    defp parse_tool_output_and_context(output, ctx_lines, select) do
      output
      |> String.split("\n", trim: true)
      |> Stream.flat_map(&parse_match_line/1)
      |> select.()
      |> attach_context(ctx_lines)
    end

    # `file:line:content` — file may contain colons on Windows paths,
    # so we split only on the first two. The content can also contain
    # colons; preserve them verbatim.
    defp parse_match_line(line) do
      case String.split(line, ":", parts: 3) do
        [file, line_str, _content] ->
          case Integer.parse(line_str) do
            {line_num, ""} -> [%{file: file, line: line_num}]
            _ -> []
          end

        _ ->
          []
      end
    end

    # Group matches by file; for each file, read once and assemble
    # context for each match. Preserves source order.
    defp attach_context(matches, ctx_lines) do
      file_lines_cache =
        matches
        |> Enum.map(& &1.file)
        |> Enum.uniq()
        |> Map.new(&{&1, read_lines_safe(&1)})

      Enum.flat_map(matches, fn %{file: file, line: line_num} ->
        case Map.fetch(file_lines_cache, file) do
          {:ok, nil} ->
            []

          {:ok, lines} ->
            [
              %{
                file: file,
                line: line_num,
                content: get_context(lines, line_num, ctx_lines)
              }
            ]

          :error ->
            []
        end
      end)
    end

    defp read_lines_safe(file) do
      case File.read(file) do
        {:ok, content} -> String.split(content, ~r/\r?\n/)
        {:error, _} -> nil
      end
    end

    # ── BEAM-native strategy (fallback) ────────────────────────────

    defp beam_search(files, pattern, ctx_lines, select) do
      {:ok, files |> Stream.flat_map(&search_file(&1, pattern, ctx_lines)) |> select.()}
    end

    # Used when a shell strategy fails mid-search — compile the regex
    # fresh from `pattern + use_regex` so the BEAM fallback can take
    # over without the caller knowing.
    defp beam_search_from_files(files, pattern, use_regex, ctx_lines, select) do
      case compile_pattern(pattern, use_regex) do
        {:ok, regex} -> beam_search(files, regex, ctx_lines, select)
        {:error, _} = err -> err
      end
    end

    defp search_file(file, pattern, context_lines) do
      case File.read(file) do
        {:ok, content} ->
          lines = String.split(content, ~r/\r?\n/)

          lines
          |> Enum.with_index(1)
          |> Enum.filter(fn {line, _idx} -> Regex.match?(pattern, line) end)
          |> Enum.map(fn {_line, idx} ->
            %{
              file: file,
              line: idx,
              content: get_context(lines, idx, context_lines)
            }
          end)

        {:error, _} ->
          []
      end
    end

    defp get_context(lines, line_idx, context_lines) do
      # line_idx is 1-based
      start_idx = max(0, line_idx - 1 - context_lines)
      end_idx = min(length(lines) - 1, line_idx - 1 + context_lines)

      lines
      |> Enum.slice(start_idx..end_idx)
      |> Enum.with_index(start_idx + 1)
      |> Enum.map_join("\n", fn {line, idx} ->
        prefix = if idx == line_idx, do: "> ", else: "  "
        "#{prefix}#{idx}: #{line}"
      end)
    end
  end
end
