defmodule Arbor.Actions.Catalog do
  @moduledoc "Action enumeration, exposure and name resolution for a configured host catalogue."
  alias Arbor.Actions.Runtime.Config

  def list_actions, do: Config.module!(:catalogue).list_actions()
  def action_module_to_name(module), do: Config.module!(:catalogue).action_module_to_name(module)

  @doc """
  Get all action modules as a flat list (includes pipeline-internal).

  Prefer `exposed_actions/0` for ordinary tool enumeration surfaces.
  """
  @spec all_actions() :: [module()]
  def all_actions do
    list_actions()
    |> Map.values()
    |> List.flatten()
  end

  @doc """
  True when the action is tagged `pipeline_internal` (graph syscall only).

  Central exposure/list/bridge boundary uses this — not only Tool.FindTools.
  """
  @spec pipeline_internal_action?(module()) :: boolean()
  def pipeline_internal_action?(module) when is_atom(module) do
    # function_exported?/3 is false for not-yet-loaded modules; ensure load first
    # so catalog/exposure checks do not silently treat valid pipeline_internal
    # actions (e.g. DesignCheckpoint.Load) as ordinary tools.
    case Code.ensure_loaded(module) do
      {:module, ^module} ->
        tags =
          if function_exported?(module, :tags, 0) do
            module.tags()
          else
            []
          end

        "pipeline_internal" in Enum.map(List.wrap(tags), &to_string/1)

      _ ->
        false
    end
  rescue
    _ -> false
  end

  def pipeline_internal_action?(_), do: false

  @doc """
  Action catalog with pipeline-internal modules removed.

  Used by MCP `arbor_actions` / help enumeration and agent tool generation.
  Engine registry registration continues to use `list_actions/0` (full set).
  """
  @spec list_exposed_actions() :: %{atom() => [module()]}
  def list_exposed_actions do
    list_actions()
    |> Enum.map(fn {category, modules} ->
      {category, Enum.reject(modules, &pipeline_internal_action?/1)}
    end)
    |> Enum.reject(fn {_cat, modules} -> modules == [] end)
    |> Map.new()
  end

  @doc """
  Flat list of actions safe to expose as ordinary tools (no pipeline_internal).
  """
  @spec exposed_actions() :: [module()]
  def exposed_actions do
    list_exposed_actions()
    |> Map.values()
    |> List.flatten()
  end

  @doc """
  Get exposed actions as LLM tool schemas (pipeline_internal excluded).
  """
  @spec all_tools() :: [map()]
  def all_tools do
    exposed_actions()
    |> Enum.map(& &1.to_tool())
  end

  @doc """
  Tool names the agent could obtain through discovery: policy-mintable for this
  agent (`:auto` or `:ask` — the approval gate decides), not already held, and
  not blocked. Pipeline-internal actions are excluded via `exposed_actions/0`.

  "Held" is segment-aware in both directions (exact/ancestor-wildcard via the
  Trust snapshot's `held`, scoped-descendant via `CapabilityUri.prefix_match?/2`),
  matching `Arbor.Orchestrator.Session.ToolDisclosure`. This is the single
  source for both the disclosure layer and `tool_find_tools`, so what discovery
  returns is always something the agent can actually run (2026-08-25).

  Returns `{:ok, names}` or `{:error, reason}` when Trust is unavailable.
  """
  @spec discoverable_tool_names(String.t() | nil) :: {:ok, [String.t()]} | {:error, term()}
  def discoverable_tool_names(agent_id) when is_binary(agent_id) and agent_id != "" do
    with :ok <- Config.check([:catalogue, :resources, :trust, :uri_comparison]) do
      do_discoverable_tool_names(agent_id)
    end
  end

  def discoverable_tool_names(_), do: {:ok, []}

  defp do_discoverable_tool_names(agent_id) do
    uri_index = action_uri_index()

    case Config.module!(:trust).enumerate_authority(agent_id, Map.keys(uri_index)) do
      {:ok, snapshot} ->
        entries_by_uri = Map.new(snapshot.candidate_entries, &{&1.uri, &1})
        held_uris = snapshot.held_uris

        names =
          uri_index
          |> Enum.filter(fn {uri, _mods} ->
            entry = Map.get(entries_by_uri, uri)

            match?(%{policy_mintable: true}, entry) and not match?(%{mode: :block}, entry) and
              not held_for_disclosure?(entry, uri, held_uris)
          end)
          |> Enum.flat_map(fn {_uri, mods} -> Enum.map(mods, &to_string(&1.name())) end)
          |> Enum.uniq()
          |> Enum.sort()

        {:ok, names}

      {:error, _} = error ->
        error
    end
  rescue
    e -> {:error, e}
  catch
    :exit, reason -> {:error, {:exit, reason}}
  end

  defp held_for_disclosure?(%{held: true}, _uri, _held_uris), do: true

  defp held_for_disclosure?(_entry, uri, held_uris) do
    Enum.any?(held_uris, &Config.module!(:uri_comparison).prefix_match?(uri, &1))
  end

  @doc """
  Filter exposed actions to modules the given agent has capability to execute.

  Used by the ACP runtime's tool exposure path (`Runtime.Acp`'s
  `tool_modules` checkout opt → `AcpPool.ToolServer`) so the CLI
  subprocess sees only tools the agent could actually run — avoiding
  red-herring suggestions and pre-filtering at exposure time instead
  of relying on `authorize_and_execute/4` to reject every disallowed
  call after the fact.

  Pipeline-internal actions are never exposed here even when capability
  grants exist; Engine pinned execution still resolves them via registry.

  Exposure uses the read-only trust authority snapshot for each action's
  canonical base URI (parameterless form, e.g. `"arbor://fs/read"`). Held
  capabilities and profile-mintable `:ask`/`:allow`/`:auto` URIs are included;
  outright `:block` candidates are excluded.

  Returns `[]` for `nil`/empty agent ids.
  """
  @spec tool_modules_for_agent(String.t() | nil) :: [module()]
  def tool_modules_for_agent(nil), do: []
  def tool_modules_for_agent(""), do: []

  def tool_modules_for_agent(agent_id) when is_binary(agent_id) do
    Config.module!(:resources)
    uri_index = action_uri_index()

    case Config.module!(:trust).enumerate_authority(agent_id, Map.keys(uri_index)) do
      {:ok, snapshot} ->
        snapshot.candidate_entries
        |> Enum.filter(fn entry -> Config.module!(:trust).effective_authority_entry?(entry) end)
        |> Enum.flat_map(fn entry -> Map.get(uri_index, entry.uri, []) end)
        |> Enum.uniq()
        |> Enum.reject(&pipeline_internal_action?/1)

      {:error, _reason} ->
        []
    end
  end

  defp action_uri_index do
    # Exposure index excludes pipeline_internal so capability grants alone
    # cannot surface graph syscalls as ordinary tools.
    exposed_actions()
    |> Enum.flat_map(fn action_module ->
      try do
        [{Arbor.Actions.canonical_uri_for(action_module, %{}), action_module}]
      rescue
        # Defensive: if a single action's URI lookup blows up (bad
        # parameterize_uri input, malformed metadata), skip it rather than
        # taking down the whole exposure list.
        _ -> []
      end
    end)
    |> Enum.reduce(%{}, fn {uri, action_module}, acc ->
      Map.update(acc, uri, [action_module], &[action_module | &1])
    end)
    |> Map.new(fn {uri, modules} -> {uri, Enum.reverse(modules)} end)
  end

  @doc """
  Resolve an action name string to its module.

  Handles both dot-separated names (e.g. `"file.read"`) and underscore-separated
  names (e.g. `"file_read"`) by normalizing underscores to dots when no dots are present.

  ## Examples

      iex> Arbor.Actions.Catalog.name_to_module("file.read")
      {:ok, Arbor.Actions.File.Read}

      iex> Arbor.Actions.Catalog.name_to_module("shell_execute")
      {:ok, Arbor.Actions.Shell.Execute}

      iex> Arbor.Actions.Catalog.name_to_module("nonexistent")
      {:error, :unknown_action}
  """
  @spec name_to_module(String.t()) :: {:ok, module()} | {:error, :unknown_action}
  def name_to_module(name) when is_binary(name) do
    with :ok <- Config.check([:catalogue, :registry]) do
      do_name_to_module(name)
    end
  end

  defp do_name_to_module(name) do
    case registered_action_module(name) do
      {:ok, module} ->
        {:ok, module}

      :error ->
        case Map.get(name_to_module_map(), name) ||
               Map.get(name_to_module_map(), normalize_name(name)) do
          nil -> {:error, :unknown_action}
          module -> {:ok, module}
        end
    end
  end

  defp registered_action_module(name) do
    with {:ok, registry} <- Config.module(:registry),
         {:ok, module} <- registry.resolve(name),
         do: {:ok, module},
         else: (_ -> :error)
  end

  # Build a reverse lookup map from action/tool name -> module.
  # Includes the canonical dot name (`security.run_dependency_scan`), the
  # flattened canonical name (`security_run_dependency_scan`), and the Jido tool
  # name exported by the action module (`run_dependency_scan`).
  defp name_to_module_map do
    all_actions()
    |> Enum.flat_map(fn module ->
      canonical = action_module_to_name(module)

      [
        canonical,
        String.replace(canonical, ".", "_"),
        jido_action_name(module)
      ]
      |> Enum.reject(&is_nil/1)
      |> Enum.map(&{&1, module})
    end)
    |> Map.new()
  end

  defp normalize_name(name) do
    if String.contains?(name, ".") do
      name
    else
      String.replace(name, "_", ".")
    end
  end

  defp jido_action_name(module) do
    if Code.ensure_loaded?(module) and function_exported?(module, :name, 0) do
      to_string(module.name())
    end
  end

  @doc """
  Get tools for a specific category.
  """
  @spec tools_for_category(atom()) :: [map()]
  def tools_for_category(category) do
    list_actions()
    |> Map.get(category, [])
    |> Enum.map(& &1.to_tool())
  end

  @doc """
  Resolve an LLM tool name string to its canonical authorization URI.

  Tool names are strings like `"file_read"` (Jido underscore format) or
  `"file.read"` (canonical dot format). Resolves to the action module,
  then returns `canonical_uri_for/2`.

  ## Examples

      iex> Arbor.Actions.Catalog.tool_name_to_canonical_uri("file_read")
      {:ok, "arbor://fs/read"}

      iex> Arbor.Actions.Catalog.tool_name_to_canonical_uri("shell_execute")
      {:ok, "arbor://shell/exec"}

      iex> Arbor.Actions.Catalog.tool_name_to_canonical_uri("nonexistent")
      :error
  """
  @spec tool_name_to_canonical_uri(String.t()) :: {:ok, String.t()} | :error
  def tool_name_to_canonical_uri(tool_name) when is_binary(tool_name) do
    Config.module!(:catalogue)
    Config.module!(:registry)

    case resolve_module_by_tool_name(tool_name) do
      {:ok, module} -> {:ok, Arbor.Actions.canonical_uri_for(module, %{})}
      {:error, _} -> :error
    end
  end

  defp resolve_module_by_tool_name(tool_name), do: name_to_module(tool_name)
end
