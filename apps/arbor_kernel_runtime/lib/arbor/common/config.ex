defmodule Arbor.Common.Config do
  @moduledoc """
  Owner-scoped application env for Common.

  Values live under `config :arbor_kernel, common: [...]`. Skill
  hybrid-search, telemetry persistence, action URI, and skill-import security
  seams default to `nil` (disabled). Umbrella runtime or tests inject concrete
  modules; this library never hardcodes those providers.
  """

  @doc "Module implementing `Arbor.Contracts.API.Embedding`, or `nil`."
  @spec skill_embedding_module() :: module() | nil
  def skill_embedding_module, do: get(:skill_embedding_module, nil)

  @doc """
  Module exposing skill persistence facade callbacks, or `nil`.

  Expected callbacks when configured:
  `skill_search_capability/0`, `hybrid_search_skills/3`,
  `hybrid_search_skills_with_meta/3`, `upsert_skills/1`, `upsert_skill/1`,
  `get_skill_record/1`.
  """
  @spec skill_persistence_module() :: module() | nil
  def skill_persistence_module, do: get(:skill_persistence_module, nil)

  @doc """
  Module implementing `Arbor.Common.AgentTelemetry.Persistence`, or `nil`.

  Expected callbacks when configured: `persist_event/3`, `load_lifetime/1`,
  `query_events/2`.
  """
  @spec telemetry_persistence_module() :: module() | nil
  def telemetry_persistence_module, do: get(:telemetry_persistence_module, nil)

  @doc """
  Module implementing `Arbor.Common.CapabilityProviders.ActionCapabilityURI`, or `nil`.
  """
  @spec action_capability_uri_module() ::
          Arbor.Common.CapabilityProviders.ActionCapabilityURI.provider() | nil
  def action_capability_uri_module, do: get(:action_capability_uri_module, nil)

  @doc """
  Module implementing `Arbor.Common.SkillImporter.Security`, or `nil`.
  """
  @spec skill_import_security_module() :: module() | nil
  def skill_import_security_module, do: get(:skill_import_security_module, nil)

  @doc "Public Security facade for exact version approvals; nil fails closed."
  def skill_security_module, do: get(:skill_security_module, nil)

  @doc "Operator-owned name => exact version digest pins for privileged builtin prompts."
  def trusted_skill_versions, do: get(:trusted_skill_versions, %{})

  @doc "Expected embedding dimensionality (default 768). Always a positive integer."
  @spec skill_embedding_dimensions() :: pos_integer()
  def skill_embedding_dimensions do
    case get(:skill_embedding_dimensions, 768) do
      n when is_integer(n) and n > 0 -> n
      _ -> 768
    end
  end

  @doc "Initial delay before first startup skill-store sync attempt (ms)."
  @spec skill_sync_initial_delay_ms() :: non_neg_integer()
  def skill_sync_initial_delay_ms do
    non_negative_ms(:skill_sync_initial_delay_ms, 1_000)
  end

  @doc "Delay between startup skill-store sync retries while persistence is unavailable (ms)."
  @spec skill_sync_retry_delay_ms() :: pos_integer()
  def skill_sync_retry_delay_ms do
    positive_ms(:skill_sync_retry_delay_ms, 500)
  end

  @doc "Max startup skill-store sync attempts (including the first)."
  @spec skill_sync_max_attempts() :: pos_integer()
  def skill_sync_max_attempts do
    case get(:skill_sync_max_attempts, 30) do
      n when is_integer(n) and n >= 1 -> n
      _ -> 30
    end
  end

  @doc "Whether Common starts its optional supervised children (default true)."
  @spec start_children?() :: term()
  def start_children?, do: get(:start_children, true)

  @doc "Configured skill search directories, or `nil` when unset."
  @spec skill_dirs() :: term()
  def skill_dirs, do: get(:skill_dirs, nil)

  @doc "Trust-zone map, or `:disabled` (default)."
  @spec trust_zones() :: term()
  def trust_zones, do: get(:trust_zones, :disabled)

  @doc """
  Trusted remote registry policy (default `Arbor.Common.NodeRegistry`).

  The provider exposes `local_zone/0`, `trust_zone/1`, and `can_resolve?/2`.
  Remote lookup requires valid zones and an explicit `true` decision; a missing
  or unavailable provider denies remote lookup. Local lookup is unaffected.
  """
  @spec registry_distribution_policy() :: module() | nil
  def registry_distribution_policy,
    do: get(:registry_distribution_policy, Arbor.Common.NodeRegistry)

  @doc "Current registry core-lock call timeout (default 60_000 ms)."
  @spec registry_lock_core_timeout() :: timeout()
  def registry_lock_core_timeout,
    do: Application.get_env(:arbor_kernel_runtime, :registry_lock_core_timeout, 60_000)

  @doc "OAuth HTTP adapter module (default `Arbor.Common.OAuth.HttpClient.Req`)."
  @spec oauth_http_client() :: term()
  defdelegate oauth_http_client, to: Arbor.Common.OAuth.Config, as: :http_client

  @doc "Whether project-context auto-load is enabled (default false)."
  @spec project_context_enabled?() :: term()
  def project_context_enabled?, do: get(:project_context_enabled, false)

  @doc """
  Approved filesystem roots for trusted instruction and context files.

  Combined with the agent's config directory (`ARBOR_HOME` or `~/.arbor`)
  when loading `AGENTS.md`, `CLAUDE.md`, and skill prompt files. Default
  is `[]` — fail closed to the agent config directory only. Non-binary
  entries are ignored.
  """
  @spec instruction_trusted_roots() :: [String.t()]
  def instruction_trusted_roots do
    case get(:instruction_trusted_roots, []) do
      roots when is_list(roots) -> Enum.filter(roots, &is_binary/1)
      _ -> []
    end
  end

  @doc "Whether the skill catalog is enabled (default false)."
  @spec skill_catalog_enabled?() :: term()
  def skill_catalog_enabled?, do: get(:skill_catalog_enabled, true)

  @doc "Whether the tool catalog is enabled (default false)."
  @spec tool_catalog_enabled?() :: term()
  def tool_catalog_enabled?, do: get(:tool_catalog_enabled, false)

  @doc "Capability-resolver keyword options (default `[]`)."
  @spec capability_resolver() :: term()
  def capability_resolver, do: get(:capability_resolver, [])

  @doc "Hands Mix-task keyword options (default `[]`)."
  @spec hands() :: term()
  def hands, do: get(:hands, [])

  @namespace :common

  defp get(key, default) when is_atom(key) do
    case Application.fetch_env(:arbor_kernel, @namespace) do
      :error -> default
      {:ok, config} -> fetch_namespace_key(config, key, default)
    end
  end

  defp fetch_namespace_key(config, key, default) when is_list(config) do
    if Keyword.keyword?(config) do
      Keyword.get(config, key, default)
    else
      raise ArgumentError, malformed_namespace_message()
    end
  end

  defp fetch_namespace_key(%{__struct__: _}, _key, _default) do
    raise ArgumentError, malformed_namespace_message()
  end

  defp fetch_namespace_key(%{} = config, key, default) do
    Map.get(config, key, default)
  end

  defp fetch_namespace_key(_config, _key, _default) do
    raise ArgumentError, malformed_namespace_message()
  end

  defp malformed_namespace_message do
    "Arbor.Common.Config malformed :arbor_kernel :common namespace"
  end

  defp positive_ms(key, default) do
    case get(key, default) do
      n when is_integer(n) and n > 0 -> n
      _ -> default
    end
  end

  defp non_negative_ms(key, default) do
    case get(key, default) do
      n when is_integer(n) and n >= 0 -> n
      _ -> default
    end
  end
end
