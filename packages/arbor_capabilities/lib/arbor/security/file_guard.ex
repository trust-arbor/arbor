defmodule Arbor.Security.FileGuard do
  @moduledoc """
  Capability-based file access authorization with path traversal protection.

  FileGuard provides defense-in-depth for filesystem operations by combining:
  1. **Capability verification** - Agent must hold a valid fs capability
  2. **Path resolution** - SafePath ensures paths stay within allowed roots
  3. **Pattern matching** - Optional file pattern constraints (e.g., `*.ex` only)
  4. **Reflexes** - No grant reaches a path that a blocking reflex protects,
     such as `~/.aws/credentials`
  5. **Approval** - A grant marked `requires_approval` opens nothing here, except
     for an action a person has approved, while it runs and within the address
     that was approved. FileGuard cannot ask; `Arbor.Security.authorize/4` can

  ## Resource URI Format

  Filesystem capabilities use URIs like:
  - `arbor://fs/read/project/src` - Read access to /project/src
  - `arbor://fs/write/workspace` - Write access to /workspace
  - `arbor://fs/execute/scripts` - Execute access to /scripts

  ## Constraint Options

  Capabilities can include constraints in their `constraints` map:

  - `:patterns` - List of allowed file patterns (e.g., `["*.ex", "*.exs"]`)
  - `:max_depth` - Maximum directory depth allowed
  - `:exclude` - List of excluded patterns (e.g., `[".env", "*.secret"]`)

  ## Usage

      # Authorize and atomically read through the Security facade
      case Arbor.Security.read_authorized_file("agent_001", "/project/src/main.ex") do
        {:ok, content, opened_path} -> use_file(content, opened_path)
        {:error, reason} -> handle_denial(reason)
      end

      # Fast boolean check
      if FileGuard.can?("agent_001", "/project/src/main.ex", :read) do
        # proceed
      end

  ## Security Model

  FileGuard enforces the principle of least privilege:
  - Agents can only access paths within their capability's root
  - Path traversal attempts (../) are resolved and checked
  - Symlinks are followed and verified to stay within bounds
  - Pattern constraints provide fine-grained control
  """

  alias Arbor.Common.SafePath
  alias Arbor.Contracts.Security.Capability
  alias Arbor.Security.ApprovedInvocation
  alias Arbor.Security.CapabilityStore
  alias Arbor.Security.Config
  alias Arbor.Security.Reflex

  @type operation :: :read | :write | :execute | :delete | :list
  @type authorize_result ::
          {:ok, String.t()}
          | {:error, :no_capability | :path_traversal | :pattern_mismatch | :expired | term()}

  @fs_operations [:read, :write, :execute, :delete, :list]

  # The constraint keys FileGuard enforces, as atoms and as the string keys a
  # JSON-authored grant keeps.
  @path_constraint_keys [:patterns, :exclude, :max_depth, "patterns", "exclude", "max_depth"]

  @doc """
  Authorize a file operation for an agent.

  Returns the resolved safe path if authorized, or an error describing why
  access was denied.

  ## Parameters

  - `agent_id` - The agent requesting access
  - `requested_path` - The filesystem path the agent wants to access
  - `operation` - The operation type (:read, :write, :execute, :delete, :list)

  ## Returns

  - `{:ok, resolved_path}` - Access granted, use this resolved path
  - `{:error, :no_capability}` - Agent has no fs capability for this path/operation
  - `{:error, :path_traversal}` - Path escapes the allowed root
  - `{:error, :pattern_mismatch}` - File doesn't match allowed patterns
  - `{:error, {:invalid_constraint, key}}` - The grant carries a path constraint
    of the wrong type
  - `{:error, :expired}` - Capability has expired
  - `{:error, :approval_required}` - The grant is marked `requires_approval` and
    nobody has approved this use of it
  - `{:error, {:reflex_blocked, id, message}}` - A reflex blocks this path for
    every agent, unless `Arbor.Security.Config.reflex_checking_enabled?/0` is off

  ## Examples

      iex> FileGuard.authorize("agent_001", "/workspace/project/file.ex", :read)
      {:ok, "/workspace/project/file.ex"}

      iex> FileGuard.authorize("agent_001", "/workspace/../etc/passwd", :read)
      {:error, :path_traversal}

      iex> FileGuard.authorize("agent_002", "/workspace/secret.env", :read)
      {:error, :pattern_mismatch}
  """
  @spec authorize(String.t(), String.t(), operation()) :: authorize_result()
  def authorize(agent_id, requested_path, operation) when operation in @fs_operations do
    with {:ok, resolved, _capability} <-
           authorize_with_capability(agent_id, requested_path, operation) do
      {:ok, resolved}
    end
  end

  @doc """
  Fast boolean check for file access authorization.

  It records nothing. To ask about many files, authorize their directory once and
  use `path_check/2`.

  ## Examples

      iex> FileGuard.can?("agent_001", "/workspace/file.ex", :read)
      true
  """
  @spec can?(String.t(), String.t(), operation()) :: boolean()
  def can?(agent_id, requested_path, operation) do
    case authorize(agent_id, requested_path, operation) do
      {:ok, _} -> true
      {:error, _} -> false
    end
  end

  @doc """
  Authorize and return the capability that grants access.

  Useful when you need to inspect the capability's constraints or metadata.

  ## Examples

      iex> {:ok, path, cap} = FileGuard.authorize_with_capability("agent_001", "/workspace/file.ex", :read)
      iex> cap.constraints[:patterns]
      ["*.ex", "*.exs"]
  """
  @spec authorize_with_capability(String.t(), String.t(), operation()) ::
          {:ok, String.t(), Capability.t()} | {:error, term()}
  def authorize_with_capability(agent_id, requested_path, operation) do
    authorize_path(requested_path, operation, reflex_check(), fn ->
      find_fs_capability(agent_id, operation, requested_path)
    end)
  end

  @doc """
  Check whether a capability that the caller already holds allows an operation.

  The answer is the one that `authorize_with_capability/3` gives for this
  capability and path, but nothing is looked up, recorded or counted. A search can
  authorize its directory once and then ask about each file, even if that took the
  last use of the grant.

  This does not check revocation, the signature, whose capability it is, its
  session or task scope, or its remaining uses. Pass only a capability that
  `authorize_with_capability/3` has just returned for the agent.

  Like that function, this lets a grant for a directory cover everything below it,
  even if the grant is exact or ends in `/*`. `Arbor.Security.authorize/4` does not.

  Pass the absolute path that will be opened: a relative one is taken from the root
  of the grant, not from the working directory. Malformed input is `false`.

  ## Examples

      iex> {:ok, _path, cap} = FileGuard.authorize_with_capability("agent_001", "/workspace", :read)
      iex> FileGuard.allows?(cap, "/workspace/file.ex", :read)
      true
      iex> FileGuard.allows?(cap, "/workspace/file.ex", :write)
      false
  """
  @spec allows?(Capability.t(), String.t(), operation()) :: boolean()
  def allows?(capability, path, operation), do: path_check(capability, operation).(path)

  @doc """
  `allows?/3` as a function, for many paths.

  Most of the time that a single check takes goes into finding out where the paths
  lead that a reflex protects. The function has done it, so use it for one task,
  such as one search, and do not keep it.
  """
  @spec path_check(Capability.t(), operation()) :: (String.t() -> boolean())
  def path_check(capability, operation) do
    reflex_check = reflex_check()
    &allowed?(capability, &1, operation, reflex_check)
  end

  defp allowed?(%Capability{constraints: %{}} = capability, path, operation, reflex_check)
       when is_binary(path) and operation in @fs_operations do
    held = fn ->
      if Capability.valid?(capability) and
           path_covered_by_capability?(capability, operation, path),
         do: {:ok, capability},
         else: {:error, :no_capability}
    end

    match?({:ok, _resolved, _capability}, authorize_path(path, operation, reflex_check, held))
  catch
    _kind, _reason -> false
  end

  defp allowed?(_capability, _path, _operation, _reflex_check), do: false

  @type read_mode :: :exact | :within_root
  @type read_plan :: %{
          root_binding: SafePath.root_binding(),
          mode: read_mode()
        }

  @doc false
  @spec prepare_read_for_capability(String.t(), Capability.t()) ::
          {:ok, read_plan()} | {:error, term()}
  def prepare_read_for_capability(requested_path, %Capability{} = capability)
      when is_binary(requested_path) do
    with true <- selected_capability_allows_read?(capability, requested_path),
         {:ok, root} <- extract_read_root_from_capability(capability),
         {:ok, root_binding} <- SafePath.bind_root(root),
         canonical_root <- SafePath.binding_root(root_binding),
         {:ok, checked_path} <- SafePath.resolve_within(requested_path, canonical_root),
         :ok <- check_selected_read_scope(checked_path, canonical_root, capability),
         :ok <- check_read_constraints(checked_path, canonical_root, capability) do
      {:ok,
       %{
         root_binding: root_binding,
         mode: read_mode(capability.resource_uri)
       }}
    else
      false -> {:error, :no_capability}
      {:error, _reason} = error -> error
    end
  end

  def prepare_read_for_capability(_requested_path, _capability),
    do: {:error, :invalid_capability}

  @doc false
  @spec validate_opened_read_for_capability(String.t(), String.t(), Capability.t()) ::
          :ok | {:error, term()}
  def validate_opened_read_for_capability(opened_path, root, %Capability{} = capability)
      when is_binary(opened_path) and is_binary(root) do
    with :ok <- check_selected_read_scope(opened_path, root, capability),
         :ok <- check_read_constraints(opened_path, root, capability) do
      :ok
    else
      {:error, _reason} = error -> error
    end
  end

  def validate_opened_read_for_capability(_opened_path, _root, _capability),
    do: {:error, :invalid_capability}

  @doc """
  Build a filesystem resource URI.

  ## Examples

      iex> FileGuard.resource_uri(:read, "/workspace/project")
      "arbor://fs/read/workspace/project"

      iex> FileGuard.resource_uri(:write, "/data")
      "arbor://fs/write/data"
  """
  @spec resource_uri(operation(), String.t()) :: String.t()
  def resource_uri(operation, path) when operation in @fs_operations do
    # Normalize path: remove leading slash for URI format
    normalized = String.trim_leading(path, "/")
    "arbor://fs/#{operation}/#{normalized}"
  end

  @doc """
  Parse a filesystem resource URI into its components.

  ## Examples

      iex> FileGuard.parse_resource_uri("arbor://fs/read/workspace/project")
      {:ok, :read, "/workspace/project"}

      iex> FileGuard.parse_resource_uri("arbor://api/call/service")
      {:error, :not_fs_resource}
  """
  @spec parse_resource_uri(String.t()) :: {:ok, operation(), String.t()} | {:error, term()}
  def parse_resource_uri("arbor://fs/" <> rest) do
    case String.split(rest, "/", parts: 2) do
      [operation_str, path] ->
        case parse_operation(operation_str) do
          {:ok, operation} -> {:ok, operation, "/" <> path}
          error -> error
        end

      [operation_str] ->
        case parse_operation(operation_str) do
          {:ok, operation} -> {:ok, operation, "/"}
          error -> error
        end
    end
  end

  def parse_resource_uri(_), do: {:error, :not_fs_resource}

  @doc """
  Defense-in-depth path normalization for fs:// URIs that have already
  been authorized by the URI matcher.

  This is the "implicit FileGuard" path: `Arbor.Security.authorize/4`
  invokes this for every `arbor://fs/<op>/<path>` URI after the
  capability matcher accepts. The cap re-lookup that the public
  `authorize/3` does is skipped — we already have the matching
  capability from the matcher.

  Adds two defenses beyond the URI matcher's prefix check:

    1. **Symlink-escape detection.** `SafePath.resolve_real/1` follows
       symlinks. A file at the authorized URI path that points outside
       the cap's root yields `{:error, :symlink_escape}`.
    2. **Wildcard-aware root extraction.** Caps like
       `arbor://fs/read/workspace/**` are handled by stripping the
       wildcard suffix to recover the directory root before the
       normalization runs.

  Returns `{:ok, resolved_path}` or `{:error, reason}`. Callers that
  don't care about the resolved path can ignore it.

  Returns `:not_applicable` when the URI isn't an fs URI or the cap
  has no recoverable root — the caller should fall through to whatever
  default behavior it had before this check.
  """
  @spec normalize_uri_path_for_capability(String.t(), Capability.t()) ::
          {:ok, String.t()} | {:error, term()} | :not_applicable
  def normalize_uri_path_for_capability(resource_uri, %Capability{} = cap) do
    with {:ok, _operation, requested_path} <- parse_resource_uri(resource_uri),
         {:ok, root} <- extract_root_for_normalization(cap.resource_uri) do
      safe_normalize_uri_path(requested_path, root)
    else
      # Not an fs URI, or the cap doesn't have a recoverable filesystem
      # root (e.g. wildcard cap with no path part). Skip path
      # normalization; the URI matcher's check stands.
      _ -> :not_applicable
    end
  end

  # Lighter-weight normalization than resolve_and_validate_path/2.
  # Differences:
  #   * For non-existent files (legitimate at URI-authorize time — the
  #     caller may be about to write the file) we trust the SafePath
  #     string check rather than walking parent directories. Walking
  #     parents produces a false positive when the URI's path equals
  #     the cap's root (the parent of the root is by definition
  #     outside the root).
  #   * We don't try to identify whether the target is a symlink before
  #     resolving. Instead we ALWAYS call resolve_real and check
  #     containment — that catches POSIX symlinks, Windows NTFS
  #     symbolic links, NTFS junctions, OneDrive placeholders, and any
  #     other reparse-point variant uniformly. Avoiding the file-type
  #     identification step makes the check cross-platform correct,
  #     since Erlang's File.Stat mapping varies across Windows reparse
  #     point types but resolve_real follows whatever the OS considers
  #     a link.
  defp safe_normalize_uri_path(requested_path, root) do
    with {:ok, normalized} <- SafePath.resolve_within(requested_path, root) do
      case SafePath.resolve_real(normalized) do
        {:ok, real} ->
          # The OS resolved the path. If the real target stays in the
          # cap's root, fine. Otherwise it's a link / junction / mount
          # escaping the cap's scope. (Root is canonicalized too — see
          # real_within_root?/2 — so platform ancestor symlinks like macOS
          # /var -> /private/var don't read as escapes.)
          if real_within_root?(real, root) do
            {:ok, normalized}
          else
            {:error, :symlink_escape}
          end

        {:error, :not_found} ->
          # Target doesn't exist yet (legitimate at URI-authorize time
          # — the caller may be about to write/create the file). But
          # we still need to catch the case where an INTERMEDIATE
          # directory on the path is a symlink/junction escaping the
          # root. Without this, an agent with `arbor://fs/write/safe/`
          # could authorize `arbor://fs/write/safe/sublink/new.txt`
          # where `safe/sublink` is a symlink to `/etc`, and the
          # eventual write lands at `/etc/new.txt`.
          #
          # NOTE: we deliberately do NOT check the cap's root itself.
          # If the operator granted a cap on a directory that they
          # set up to be a symlink, that's their choice and the cap
          # grants what it says it grants. We only check directories
          # BETWEEN the root and the requested path.
          verify_ancestor_chain(normalized, root, normalized)

        {:error, _} ->
          # Other resolution failure (permission, broken link target,
          # etc.). Trust the string check; downstream I/O will see the
          # real error.
          {:ok, normalized}
      end
    end
  end

  # Walk upward from the path's parent, checking each existing
  # ancestor's real path stays within root. Stops at the cap root
  # itself (we never check root's own symlink resolution; see
  # safe_normalize_uri_path/2 comment for rationale).
  #
  # Returns {:ok, normalized} or {:error, :symlink_escape}.
  defp verify_ancestor_chain(path, root, normalized) do
    parent = Path.dirname(path)

    cond do
      # Reached filesystem root without hitting cap root — shouldn't
      # happen if SafePath.resolve_within already verified containment,
      # but trust the string check if we get here.
      parent == path ->
        {:ok, normalized}

      # Reached the cap root. By design, we don't check root's symlink
      # resolution — it's the operator's responsibility what the
      # logical name points to.
      parent == root ->
        {:ok, normalized}

      # Path traversal somehow took us outside root. Belt and
      # suspenders; resolve_within should have caught this earlier.
      not String.starts_with?(parent, root <> "/") ->
        {:ok, normalized}

      # This ancestor doesn't exist either — walk up to find one that
      # does.
      not File.exists?(parent) ->
        verify_ancestor_chain(parent, root, normalized)

      true ->
        # Ancestor exists. Resolve its real path and confirm it stays
        # within root.
        case SafePath.resolve_real(parent) do
          {:ok, real} ->
            if real_within_root?(real, root) do
              # This ancestor is fine; continue walking up. We can't
              # short-circuit here because an OUTER ancestor could
              # still be a symlink escaping root.
              verify_ancestor_chain(parent, root, normalized)
            else
              {:error, :symlink_escape}
            end

          {:error, _} ->
            # Resolution failure on existing dir — trust the string
            # check.
            {:ok, normalized}
        end
    end
  end

  # Recover a filesystem root from a capability URI for path normalization.
  # Handles intermediate wildcards (the existing `extract_root_from_capability/1`
  # doesn't — it would return "/workspace/**" as the root, which SafePath
  # can't bound-check).
  defp extract_root_for_normalization("arbor://fs/**"), do: {:ok, "/"}

  defp extract_root_for_normalization(uri) do
    # Strip trailing wildcards before parsing — "/workspace/**" → "/workspace",
    # "/data/*" → "/data". The matcher already validated that the URI
    # structurally covers the request; we just need the directory root for
    # SafePath to bound-check against.
    cleaned =
      uri
      |> String.trim_trailing("/**")
      |> String.trim_trailing("/*")
      |> String.trim_trailing("/")

    case parse_resource_uri(cleaned) do
      {:ok, _operation, path} when path != "/" -> {:ok, path}
      _ -> :not_applicable
    end
  end

  @doc """
  List all filesystem capabilities for an agent.

  Returns capabilities filtered to only fs:// resources.
  """
  @spec list_fs_capabilities(String.t()) :: {:ok, [Capability.t()]} | {:error, term()}
  def list_fs_capabilities(agent_id) do
    case CapabilityStore.list_for_principal(agent_id) do
      {:ok, caps} ->
        fs_caps = Enum.filter(caps, &fs_capability?/1)
        {:ok, fs_caps}

      error ->
        error
    end
  end

  # ===========================================================================
  # Private Functions
  # ===========================================================================

  # Shared by `authorize_with_capability/3` and `allows?/3`, so that their answers
  # cannot drift apart. Only the way to the capability differs: looked up for an
  # agent, or already held.
  defp authorize_path(requested_path, operation, reflex_check, fetch_capability) do
    with :ok <- reflex_check.(requested_path),
         {:ok, capability} <- fetch_capability.(),
         :ok <- check_expiration(capability),
         {:ok, resolved} <- resolve_authorized_path(requested_path, capability),
         :ok <- check_resolved_reflexes(requested_path, resolved, reflex_check),
         :ok <- check_approval(capability, operation, resolved) do
      {:ok, resolved, capability}
    end
  end

  # A marked grant opens what a person approved and no more, so the approved
  # address is the root here, as the grant's own address is in
  # `resolve_authorized_path/2`: a link cannot lead out of it either.
  defp check_approval(capability, operation, resolved) do
    if Capability.requires_approval?(capability) do
      with {:ok, approved_uri} <- ApprovedInvocation.approved_uri(capability.principal_id),
           {:ok, ^operation, approved_root} <- parse_resource_uri(approved_uri),
           {:ok, _path} <- resolve_and_validate_path(resolved, approved_root) do
        :ok
      else
        _not_approved -> {:error, :approval_required}
      end
    else
      :ok
    end
  end

  # `Arbor.Security.authorize/4` runs the reflexes too, before it comes here. The
  # second run is the price of having no function that skips it: this module is
  # called directly as well, and such a function would be open to every caller.
  defp reflex_check do
    if Config.reflex_checking_enabled?() do
      check = Reflex.blocking_check()
      &check_reflexes(&1, check)
    else
      fn _path -> :ok end
    end
  catch
    _kind, _reason -> fn _path -> {:error, {:reflex_check_failed, :exception}} end
  end

  defp check_reflexes(path, check) do
    case check.(%{path: path}) do
      :ok -> :ok
      {:blocked, reflex, message} -> {:error, {:reflex_blocked, reflex.id, message}}
    end
  catch
    _kind, _reason -> {:error, {:reflex_check_failed, :exception}}
  end

  # A relative request can start at the root of the grant, so only the resolved
  # path tells which file it names. The reflexes resolve an absolute one.
  defp check_resolved_reflexes(requested_path, resolved, reflex_check) do
    if SafePath.absolute?(requested_path), do: :ok, else: reflex_check.(resolved)
  end

  defp find_fs_capability(agent_id, operation, requested_path) do
    resource_uri = resource_uri(operation, requested_path)

    case CapabilityStore.find_authorizing(agent_id, resource_uri) do
      {:ok, cap} ->
        {:ok, cap}

      {:error, :not_found} ->
        # Try to find a parent capability that covers this path
        find_parent_capability(agent_id, operation, requested_path)
    end
  end

  defp find_parent_capability(agent_id, operation, requested_path) do
    # Look for capabilities that cover parent directories
    case CapabilityStore.list_valid_for_principal(agent_id) do
      {:ok, caps} ->
        # Only verified, currently valid capabilities may participate in the
        # parent-directory fallback. The primary lookup applies the same trust
        # gates; falling back must never turn a stored unsigned record into
        # authority.
        matching =
          Enum.filter(caps, fn cap ->
            fs_capability?(cap) and path_covered_by_capability?(cap, operation, requested_path)
          end)

        case matching do
          [cap | _] -> {:ok, cap}
          [] -> {:error, :no_capability}
        end

      error ->
        error
    end
  end

  defp check_expiration(%Capability{expires_at: nil}), do: :ok

  defp check_expiration(%Capability{expires_at: expires_at}) do
    if DateTime.compare(expires_at, DateTime.utc_now()) == :gt do
      :ok
    else
      {:error, :expired}
    end
  end

  defp extract_root_from_capability(%Capability{resource_uri: "arbor://fs/**"}), do: {:ok, "/"}

  defp extract_root_from_capability(%Capability{resource_uri: uri}) do
    case parse_resource_uri(uri) do
      {:ok, _operation, path} -> {:ok, strip_uri_wildcards(path)}
      error -> error
    end
  end

  defp extract_read_root_from_capability(%Capability{resource_uri: "arbor://fs/**"}),
    do: {:ok, "/"}

  defp extract_read_root_from_capability(%Capability{resource_uri: uri}) do
    with {:ok, :read, path} <- parse_resource_uri(uri) do
      if String.ends_with?(uri, ["/**", "/*"]) do
        {:ok, strip_uri_wildcards(path)}
      else
        {:ok, Path.dirname(path)}
      end
    end
  end

  defp selected_capability_allows_read?(capability, requested_path) do
    Capability.grants_access?(capability, resource_uri(:read, requested_path))
  end

  defp read_mode("arbor://fs/**"), do: :within_root

  defp read_mode(uri) when is_binary(uri) do
    if String.ends_with?(uri, ["/**", "/*"]), do: :within_root, else: :exact
  end

  defp check_selected_read_scope(path, root, %Capability{resource_uri: uri}) do
    canonical_root = canonical_root(root)

    cond do
      uri == "arbor://fs/**" or String.ends_with?(uri, "/**") ->
        :ok

      String.ends_with?(uri, "/*") ->
        if relative_depth(path, canonical_root) == 1,
          do: :ok,
          else: {:error, :no_capability}

      true ->
        with {:ok, :read, exact_path} <- parse_resource_uri(uri),
             {:ok, canonical_exact_path} <- SafePath.resolve_within(exact_path, canonical_root),
             true <- canonical_exact_path == path do
          :ok
        else
          _ -> {:error, :no_capability}
        end
    end
  end

  defp relative_depth(path, root) do
    path
    |> Path.relative_to(root)
    |> Path.split()
    |> Enum.reject(&(&1 in ["", "."]))
    |> length()
  end

  # Cap URIs use `/**` and `/*` as wildcard markers on the path-pattern.
  # The literal markers must NOT appear in the path-root we hand to
  # SafePath — `/Users/x/.arbor/reports/**` isn't a real directory, so
  # SafePath would reject every requested path within it as traversal.
  # Strip the wildcards to recover the actual directory bound.
  defp strip_uri_wildcards(path) do
    case path
         |> String.replace_suffix("/**", "")
         |> String.replace_suffix("/*", "") do
      "" -> "/"
      root -> root
    end
  end

  defp canonical_root(root) do
    case SafePath.resolve_real(root) do
      {:ok, resolved} -> resolved
      {:error, _reason} -> root
    end
  end

  defp check_read_constraints(path, root, %Capability{} = capability) do
    # The descriptor root for an exact grant is the file's parent so the leaf
    # can be opened with openat/O_NOFOLLOW. Constraint depth, however, is
    # measured from the capability's scope. An exact file is depth zero in its
    # own scope, matching authorize_with_capability/3 semantics.
    constraint_root =
      if read_mode(capability.resource_uri) == :exact,
        do: path,
        else: canonical_root(root)

    constraints = capability.constraints

    with :ok <- check_pattern_constraints(path, constraints),
         :ok <- check_exclude_constraints(path, constraints),
         :ok <- check_depth_constraints(path, constraint_root, constraints) do
      :ok
    end
  end

  # Single resolver behind authorize/3 and authorize_with_capability/3, so the
  # capability's pattern, exclude and depth constraints run on every branch.
  #
  # A bare `arbor://fs/**` grant has no directory root to bound-check against,
  # so its request is only expanded to an absolute path, and that path is what
  # it returns. That is all the grant's breadth excuses: it still carries
  # constraints, and returning the expanded path without checking them let
  # `exclude: [".env"]` authorize `.env`. Depth for the bare wildcard is counted
  # from the filesystem root, the root that extract_root_from_capability/1 and
  # the descriptor-bound read path use.
  defp resolve_authorized_path(requested_path, capability) do
    if wildcard_capability?(capability) do
      resolved = Path.expand(requested_path)
      constraints = capability.constraints

      with :ok <- check_path_constraints(resolved, "/", constraints),
           :ok <- check_link_target_constraints(requested_path, resolved, constraints) do
        {:ok, resolved}
      end
    else
      with {:ok, root} <- extract_root_from_capability(capability),
           {:ok, resolved} <- resolve_and_validate_path(requested_path, root),
           :ok <- check_path_constraints(resolved, root, capability.constraints) do
        {:ok, resolved}
      end
    end
  end

  defp check_path_constraints(resolved_path, root, constraints) do
    with :ok <- check_pattern_constraints(resolved_path, constraints),
         :ok <- check_exclude_constraints(resolved_path, constraints) do
      check_depth_constraints(resolved_path, root, constraints)
    end
  end

  # The expanded path is only a name. A scoped grant checks its constraints
  # against the path SafePath resolves through symlinks, so a link with an
  # innocent name cannot reach an excluded target; hold the bare wildcard to the
  # same standard. Both spellings are resolved because they can lead to
  # different files when `..` follows a link: the expanded path is what
  # authorize/3 returns, and the request as written is what a caller that keeps
  # its own path will open. A path that cannot be resolved is denied.
  #
  # A grant with none of these constraints skips this entirely, so an
  # unconstrained wildcard never touches the filesystem and behaves as before.
  defp check_link_target_constraints(requested_path, expanded_path, constraints) do
    if path_constrained?(constraints) do
      [expanded_path, absolute_as_written(requested_path)]
      |> Enum.uniq()
      |> Enum.reduce_while(:ok, fn path, :ok ->
        with {:ok, target} <- normalize_or_traversal(path, "/"),
             :ok <- check_path_constraints(target, "/", constraints) do
          {:cont, :ok}
        else
          {:error, _reason} = error -> {:halt, error}
        end
      end)
    else
      :ok
    end
  end

  # Key presence, not a usable value: a grant someone tried to constrain gets
  # the full check, and so does anything that is not a plain constraints map.
  defp path_constrained?(constraints) when is_map(constraints) do
    Enum.any?(@path_constraint_keys, &Map.has_key?(constraints, &1))
  end

  defp path_constrained?(_constraints), do: true

  # Absolute, but with `.` and `..` left for SafePath to walk in filesystem order.
  defp absolute_as_written(path) do
    if SafePath.absolute?(path), do: path, else: Path.join(File.cwd!(), path)
  end

  defp resolve_and_validate_path(requested_path, root) do
    # H2: pre-fix, FileGuard relied only on SafePath.resolve_within/2 — string
    # normalization that does NOT follow symlinks. A symlink inside the
    # authorized root could point outside the root, and authorization would
    # pass on the normalized path while the actual I/O happened against the
    # symlink target. Now we first normalize, then resolve the real path
    # (or its parent for non-existent targets) and verify it's still within
    # the authorized root.
    with {:ok, normalized} <- normalize_or_traversal(requested_path, root),
         {:ok, real} <- real_path_within(normalized, root) do
      {:ok, real}
    end
  end

  defp normalize_or_traversal(requested_path, root) do
    case SafePath.resolve_within(requested_path, root) do
      {:ok, resolved} -> {:ok, resolved}
      {:error, :path_traversal} -> {:error, :path_traversal}
      {:error, reason} -> {:error, {:invalid_path, reason}}
    end
  end

  defp real_path_within(normalized, root) do
    case SafePath.resolve_real(normalized) do
      {:ok, real} ->
        check_real_within(real, root, normalized)

      {:error, :not_found} ->
        # Target doesn't exist yet (legitimate for write/create). Walk the
        # full ancestor chain so a missing immediate parent cannot hide a
        # higher symlink that redirects the future file outside the root.
        verify_ancestor_chain(normalized, root, normalized)
    end
  end

  defp check_real_within(real, root, fallback) do
    if real_within_root?(real, root) do
      {:ok, fallback}
    else
      {:error, :symlink_escape}
    end
  end

  # Compare an already symlink-resolved path against the cap root, canonicalizing
  # the ROOT the same way (resolve_real) before the containment check.
  #
  # Why: `SafePath.resolve_real/1` now resolves symlinks at every component
  # (the ancestor-symlink fix). On platforms where an ancestor of the workspace
  # is itself a symlink — notably macOS, where `/var` -> `/private/var` and tmp
  # dirs live under `/var/folders` — the resolved path gains a `/private`
  # prefix the lexical root lacks. Comparing resolved-path against lexical-root
  # would then flag every legitimate in-root file as an escape. Resolving both
  # sides keeps the comparison apples-to-apples. Falls back to the lexical root
  # when it can't be resolved (e.g. the root doesn't exist yet).
  defp real_within_root?(real, root) do
    canonical_root =
      case SafePath.resolve_real(root) do
        {:ok, resolved_root} -> resolved_root
        _ -> root
      end

    match?({:ok, _}, SafePath.resolve_within(real, canonical_root))
  end

  defp check_pattern_constraints(resolved_path, constraints) do
    with {:ok, patterns} <- name_patterns(constraints, :patterns) do
      if patterns == [] or matches_any?(resolved_path, patterns),
        do: :ok,
        else: {:error, :pattern_mismatch}
    end
  end

  defp check_exclude_constraints(resolved_path, constraints) do
    with {:ok, patterns} <- name_patterns(constraints, :exclude) do
      # The volume may ignore letter case, and then `KEY.PEM` opens `key.pem`.
      patterns = Enum.map(patterns, &SafePath.fold_case/1)

      if matches_any?(SafePath.fold_case(resolved_path), patterns),
        do: {:error, :excluded_pattern},
        else: :ok
    end
  end

  defp check_depth_constraints(resolved_path, root, constraints) do
    case path_constraint(constraints, :max_depth) do
      nil ->
        :ok

      max_depth when is_integer(max_depth) ->
        # Calculate depth relative to root
        depth =
          resolved_path
          |> Path.relative_to(root)
          |> Path.split()
          |> Enum.reject(&(&1 in ["", "."]))
          |> length()

        if depth <= max_depth do
          :ok
        else
          {:error, :max_depth_exceeded}
        end

      _unreadable ->
        {:error, {:invalid_constraint, :max_depth}}
    end
  end

  # A constraint that cannot be read refuses the path. To skip it would grant what
  # somebody meant to withhold, for example with `exclude: "*.key"`.
  defp name_patterns(constraints, key) do
    patterns = path_constraint(constraints, key)

    cond do
      is_nil(patterns) -> {:ok, []}
      is_list(patterns) and Enum.all?(patterns, &is_binary/1) -> {:ok, patterns}
      true -> {:error, {:invalid_constraint, key}}
    end
  end

  defp path_constraint(constraints, key) do
    case constraints[key] do
      nil -> constraints[Atom.to_string(key)]
      value -> value
    end
  end

  defp matches_any?(path, patterns),
    do: Enum.any?(patterns, &pattern_matches?(Path.basename(path), &1))

  defp pattern_matches?(filename, pattern) do
    # Convert glob pattern to regex
    regex_pattern =
      pattern
      |> Regex.escape()
      |> String.replace("\\*", ".*")
      |> String.replace("\\?", ".")

    Regex.match?(~r/^#{regex_pattern}$/, filename)
  end

  defp fs_capability?(%Capability{resource_uri: "arbor://fs/" <> _}), do: true
  defp fs_capability?(_), do: false

  defp wildcard_capability?(%Capability{resource_uri: "arbor://fs/**"}), do: true
  defp wildcard_capability?(_), do: false

  defp path_covered_by_capability?(
         %Capability{resource_uri: "arbor://fs/**"},
         _operation,
         _requested_path
       ) do
    # Coverage only: the bare wildcard matches every fs operation and path.
    # Its constraints are still enforced by resolve_authorized_path/2.
    true
  end

  defp path_covered_by_capability?(cap, operation, requested_path) do
    case parse_resource_uri(cap.resource_uri) do
      {:ok, ^operation, cap_path} ->
        cap_root = strip_uri_wildcards(cap_path)

        # Use the shared path boundary so `/workspace` never covers the
        # sibling `/workspace_evil`, and terminal URI wildcards are treated as
        # syntax rather than literal directory names.
        match?({:ok, _resolved}, SafePath.resolve_within(requested_path, cap_root))

      _ ->
        false
    end
  end

  defp parse_operation("read"), do: {:ok, :read}
  defp parse_operation("write"), do: {:ok, :write}
  defp parse_operation("execute"), do: {:ok, :execute}
  defp parse_operation("delete"), do: {:ok, :delete}
  defp parse_operation("list"), do: {:ok, :list}
  defp parse_operation(other), do: {:error, {:unknown_operation, other}}
end
