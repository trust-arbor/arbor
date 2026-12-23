defmodule Arbor.Trust.Config do
  @moduledoc """
  Central configuration reader for the trust system.

  All trust modules call this instead of using hardcoded module attributes.
  Configuration is read from application env. Canonical domain owners and
  passive capability profiles and baseline capability templates must be
  supplied by the host before either startup profile can bind a policy claim.

  ## Configuration

      # config/config.exs
      config :arbor_trust,
        pubsub: MyApp.PubSub,
        action_profile_provider: Arbor.Actions,
        circuit_breaker: %{
          rapid_failure_threshold: 5,
          rapid_failure_window_seconds: 60,
          security_violation_threshold: 3,
          security_violation_window_seconds: 3600,
          rollback_threshold: 3,
          rollback_window_seconds: 3600,
          test_failure_threshold: 5,
          test_failure_window_seconds: 300,
          freeze_duration_seconds: 86_400,
          half_open_duration_seconds: 3600
        }
  """

  alias Arbor.Contracts.Security.{Capability, CapabilityUri, Classification}
  alias Arbor.Trust.{CapabilityRiskProfiles, PolicyHost}

  @max_domain_owners 128
  @max_domain_bytes 64
  @known_constraint_keys [
    :time_window,
    :allowed_paths,
    :rate_limit,
    :requires_approval,
    :taint_policy
  ]

  @egress_mode_defaults Map.new(Classification.egress_tiers(), fn tier ->
                          {tier,
                           if(Classification.external_egress?(tier), do: :ask, else: :allow)}
                        end)

  @default_capability_templates %{}

  @default_circuit_breaker %{
    rapid_failure_threshold: 5,
    rapid_failure_window_seconds: 60,
    security_violation_threshold: 3,
    security_violation_window_seconds: 3600,
    rollback_threshold: 3,
    rollback_window_seconds: 3600,
    test_failure_threshold: 5,
    test_failure_window_seconds: 300,
    freeze_duration_seconds: 86_400,
    half_open_duration_seconds: 3600
  }

  @doc "Get the PubSub module to use."
  @spec pubsub() :: module() | nil
  def pubsub, do: get(:pubsub, nil)

  @doc "Optional event log target as a provider, backend and registered name."
  @spec event_log() :: {module(), module(), atom()} | nil
  def event_log, do: get(:event_log, nil)

  @doc "Owner-read adapter for answered approval evidence; absent standalone wiring denies recording."
  @spec approval_evidence_provider() :: module() | nil
  def approval_evidence_provider, do: get(:approval_evidence_provider, nil)

  @doc "Get capability templates."
  @spec capability_templates() :: map()
  def capability_templates, do: get(:capability_templates, @default_capability_templates)

  @doc "Get circuit breaker configuration."
  @spec circuit_breaker_config() :: map()
  def circuit_breaker_config, do: get(:circuit_breaker, @default_circuit_breaker)

  @doc """
  Trust policy module used by policy-layer authorization.
  """
  @spec policy_module() :: module()
  def policy_module do
    get(:policy_module, Arbor.Trust.Policy)
  end

  @doc "Whether trust-policy JIT capability minting is enabled; Trust owns this setting."
  @spec policy_enforcer_enabled?() :: boolean()
  def policy_enforcer_enabled?, do: get(:policy_enforcer_enabled, true)

  @doc "Whether trust-policy approval gating is enabled; Trust owns this setting."
  @spec approval_guard_enabled?() :: boolean()
  def approval_guard_enabled?, do: get(:approval_guard_enabled, true)

  @doc """
  Runtime provider for generated action-namespace capability profiles.

  There is no Trust default. Full-profile action contribution is explicit
  and upward-owned. Returns the configured module atom, or `nil` when unset.

  This function only reads application env. Callers other than full-profile
  snapshot projection must not `Code.ensure_loaded?/1` the atom; activation_only
  must neither invoke nor load the provider.
  """
  @spec action_profile_provider() :: module() | nil
  def action_profile_provider do
    case Application.fetch_env(:arbor_trust, :action_profile_provider) do
      {:ok, provider} when is_atom(provider) and not is_nil(provider) -> provider
      _ -> nil
    end
  end

  @doc """
  Required canonical domain ownership supplied by the host and frozen at startup.

  Keys are canonical URI domain names, not URI prefixes. Values are application
  atoms used only as data: admitting an owner never loads or invokes it.
  """
  @spec canonical_domain_owners() :: term()
  def canonical_domain_owners, do: get(:canonical_domain_owners, nil)

  @doc false
  @spec admit_canonical_domain_owners(term()) ::
          {:ok, %{String.t() => atom()}} | {:error, :malformed_policy_snapshot}
  def admit_canonical_domain_owners(owners)
      when is_map(owners) and map_size(owners) > 0 and map_size(owners) <= @max_domain_owners do
    admit_domain_owners(owners)
  end

  def admit_canonical_domain_owners(_owners), do: {:error, :malformed_policy_snapshot}

  @doc """
  Trusted feature-domain ownership annotations, frozen by the policy host.

  The library default is empty. Keys are canonical domain names (not URI
  prefixes), and values are application atoms. This is data only: admitting an
  owner never loads or invokes it. Canonical domain owners retain precedence.
  """
  @spec feature_domain_owners() :: map()
  def feature_domain_owners, do: get(:feature_domain_owners, %{})

  @doc false
  @spec admit_feature_domain_owners(term()) ::
          {:ok, %{String.t() => atom()}} | {:error, :malformed_policy_snapshot}
  def admit_feature_domain_owners(owners)
      when is_map(owners) and map_size(owners) <= @max_domain_owners do
    admit_domain_owners(owners)
  end

  def admit_feature_domain_owners(_owners), do: {:error, :malformed_policy_snapshot}

  @doc """
  Required host-supplied URI prefixes whose unmatched standing defaults to auto.

  A prefix covers itself and its descendants by whole URI segment.
  An explicit empty list means the host grants no infrastructure-auto standing.
  """
  @spec infrastructure_auto_prefixes() :: term()
  def infrastructure_auto_prefixes, do: get(:infrastructure_auto_prefixes, nil)

  @doc false
  @spec admit_infrastructure_auto_prefixes(term()) ::
          {:ok, [String.t()]} | {:error, :malformed_policy_snapshot}
  def admit_infrastructure_auto_prefixes(prefixes) when is_list(prefixes) do
    if proper_list?(prefixes) and Enum.all?(prefixes, &canonical_reason_prefix?/1) and
         length(Enum.uniq(prefixes)) == length(prefixes) do
      {:ok, prefixes}
    else
      {:error, :malformed_policy_snapshot}
    end
  end

  def admit_infrastructure_auto_prefixes(_prefixes),
    do: {:error, :malformed_policy_snapshot}

  @doc false
  @spec admit_not_profileable_reasons(term()) ::
          {:ok, %{String.t() => String.t()}} | {:error, :malformed_policy_snapshot}
  def admit_not_profileable_reasons(reasons) when is_map(reasons) do
    if Enum.all?(reasons, fn {uri, reason} ->
         canonical_reason_prefix?(uri) and is_binary(reason) and String.valid?(reason) and
           String.trim(reason) != ""
       end) do
      {:ok, reasons}
    else
      {:error, :malformed_policy_snapshot}
    end
  end

  def admit_not_profileable_reasons(_reasons), do: {:error, :malformed_policy_snapshot}

  defp canonical_reason_prefix?(uri) when is_binary(uri) do
    if String.valid?(uri) do
      case CapabilityUri.parse(uri) do
        {:ok, %CapabilityUri{wildcard: :none} = parsed} -> CapabilityUri.canonical(parsed) == uri
        _ -> false
      end
    else
      false
    end
  end

  defp canonical_reason_prefix?(_uri), do: false

  defp admit_domain_owners(owners) do
    if Enum.all?(owners, fn {domain, owner} ->
         canonical_domain?(domain) and is_atom(owner) and owner not in [nil, true, false] and
           Atom.to_string(owner) != ""
       end) do
      {:ok, owners}
    else
      {:error, :malformed_policy_snapshot}
    end
  end

  defp canonical_domain?(domain)
       when is_binary(domain) and byte_size(domain) in 1..@max_domain_bytes do
    String.valid?(domain) and
      match?(
        {:ok, %CapabilityUri{segments: [^domain], wildcard: :none}},
        CapabilityUri.parse("arbor://" <> domain)
      )
  end

  defp canonical_domain?(_domain), do: false

  @doc """
  Library default egress standing used when a profile omits a tier.
  """
  @spec egress_mode_defaults() :: %{atom() => :block | :ask | :allow | :auto}
  def egress_mode_defaults, do: @egress_mode_defaults

  @doc """
  Validated immutable policy snapshot for the given closed start profile.
  """
  @spec startup_policy_snapshot(:full | :activation_only) ::
          {:ok, map()} | {:error, :malformed_policy_snapshot}
  def startup_policy_snapshot(start_profile)
      when start_profile in [:full, :activation_only] do
    with {:ok, canonical_domain_owners} <-
           admit_canonical_domain_owners(canonical_domain_owners()),
         {:ok, base_capability_templates} <-
           admit_base_capability_templates(get(:base_capability_templates, nil)),
         {:ok, infrastructure_auto_prefixes} <-
           admit_infrastructure_auto_prefixes(infrastructure_auto_prefixes()),
         {:ok, passive_catalogue} <-
           CapabilityRiskProfiles.admit_passive_profile_specs(
             get(:passive_profile_specs, nil),
             get(:capability_profile_overrides, %{}) || %{}
           ),
         {:ok, security_ceilings} <- merge_security_ceilings(passive_catalogue.profiles),
         {:ok, default_egress_modes} <- merge_egress_defaults(),
         {:ok, feature_domain_owners} <- admit_feature_domain_owners(feature_domain_owners()),
         {:ok, not_profileable_reasons} <-
           admit_not_profileable_reasons(get(:not_profileable_reasons, %{})) do
      include_action_provider? = start_profile == :full and not is_nil(action_profile_provider())

      {:ok,
       %{
         start_profile: start_profile,
         security_ceilings: security_ceilings,
         allow_permissive_baseline: get(:allow_permissive_baseline, false) == true,
         default_egress_modes: default_egress_modes,
         canonical_domain_owners: canonical_domain_owners,
         base_capability_templates: base_capability_templates,
         infrastructure_auto_prefixes: infrastructure_auto_prefixes,
         feature_domain_owners: feature_domain_owners,
         not_profileable_reasons: not_profileable_reasons,
         passive_profile_catalogue: Map.take(passive_catalogue, [:high_risk, :low_friction]),
         capability_profiles:
           Arbor.Trust.CapabilityProfileRegistry.project_profiles(
             passive_profiles: passive_catalogue.profiles,
             include_action_provider: include_action_provider?
           ),
         action_profiles_admitted: include_action_provider?
       }}
    end
  end

  defp merge_security_ceilings(passive_profiles) do
    case get(:security_ceilings, %{}) || %{} do
      overrides when is_map(overrides) ->
        admit_mode_map(
          Map.merge(CapabilityRiskProfiles.security_ceilings(passive_profiles), overrides),
          :binary
        )

      _invalid ->
        {:error, :malformed_policy_snapshot}
    end
  end

  defp merge_egress_defaults do
    case get(:default_egress_modes, %{}) || %{} do
      overrides when is_map(overrides) ->
        Enum.reduce_while(overrides, {:ok, @egress_mode_defaults}, fn {key, value}, {:ok, acc} ->
          case {normalize_egress_key(key), normalize_mode(value)} do
            {tier, mode} when not is_nil(tier) and not is_nil(mode) ->
              {:cont, {:ok, Map.put(acc, tier, mode)}}

            _ ->
              {:halt, {:error, :malformed_policy_snapshot}}
          end
        end)

      _invalid ->
        {:error, :malformed_policy_snapshot}
    end
  end

  defp admit_mode_map(map, key_kind) when is_map(map) do
    valid? =
      Enum.all?(map, fn {key, value} ->
        valid_mode_key?(key, key_kind) and value in [:block, :ask, :allow, :auto]
      end)

    if valid?, do: {:ok, map}, else: {:error, :malformed_policy_snapshot}
  end

  defp admit_mode_map(_map, _key_kind), do: {:error, :malformed_policy_snapshot}

  defp valid_mode_key?(key, :binary), do: is_binary(key) and byte_size(key) > 0
  defp valid_mode_key?(key, :atom), do: is_atom(key) and key != nil

  defp normalize_egress_key(key) when is_atom(key) do
    if key in Classification.egress_tiers(), do: key, else: nil
  end

  defp normalize_egress_key(key) when is_binary(key) do
    Enum.find(Classification.egress_tiers(), &(Atom.to_string(&1) == key))
  end

  defp normalize_egress_key(_key), do: nil

  defp normalize_mode(mode) when mode in [:block, :ask, :allow, :auto], do: mode
  defp normalize_mode("block"), do: :block
  defp normalize_mode("ask"), do: :ask
  defp normalize_mode("allow"), do: :allow
  defp normalize_mode("auto"), do: :auto
  defp normalize_mode(_mode), do: nil

  # ===========================================================================
  # Capabilities
  # ===========================================================================

  @doc false
  @spec admit_base_capability_templates(term()) ::
          {:ok, [map()]} | {:error, :malformed_policy_snapshot}
  def admit_base_capability_templates(templates) when is_list(templates) do
    if templates != [] and proper_list?(templates) do
      case Enum.reduce_while(templates, {[], MapSet.new()}, fn template, {acc, seen} ->
             case admit_base_template(template) do
               {:ok, %{resource_uri: uri} = admitted} ->
                 if MapSet.member?(seen, uri) do
                   {:halt, :invalid}
                 else
                   {:cont, {[admitted | acc], MapSet.put(seen, uri)}}
                 end

               :error ->
                 {:halt, :invalid}
             end
           end) do
        :invalid -> {:error, :malformed_policy_snapshot}
        {admitted, _seen} -> {:ok, Enum.reverse(admitted)}
      end
    else
      {:error, :malformed_policy_snapshot}
    end
  end

  def admit_base_capability_templates(_templates), do: {:error, :malformed_policy_snapshot}

  defp admit_base_template(%{resource_uri: uri, constraints: constraints} = template)
       when map_size(template) == 2 and is_binary(uri) and is_map(constraints) and
              not is_struct(constraints) do
    if String.valid?(uri) and canonical_template_uri?(uri) do
      case admit_template_constraints(constraints) do
        {:ok, admitted} -> {:ok, %{resource_uri: uri, constraints: admitted}}
        :error -> :error
      end
    else
      :error
    end
  end

  defp admit_base_template(_template), do: :error

  defp canonical_template_uri?(uri) do
    case CapabilityUri.parse(uri) do
      {:ok, parsed} -> CapabilityUri.canonical(parsed) == uri
      _ -> false
    end
  end

  defp admit_template_constraints(constraints) do
    Enum.reduce_while(@known_constraint_keys, {:ok, constraints}, fn key, {:ok, acc} ->
      string_key = Atom.to_string(key)

      case {Map.fetch(acc, key), Map.fetch(acc, string_key)} do
        {{:ok, _atom_value}, {:ok, _string_value}} ->
          {:halt, :error}

        {:error, {:ok, value}} ->
          {:cont, {:ok, acc |> Map.delete(string_key) |> Map.put(key, value)}}

        _ ->
          {:cont, {:ok, acc}}
      end
    end)
    |> case do
      {:ok, admitted} ->
        if valid_constraint_shapes?(admitted), do: {:ok, admitted}, else: :error

      :error ->
        :error
    end
  end

  defp valid_constraint_shapes?(constraints) do
    Enum.all?(Map.keys(constraints), &(&1 in @known_constraint_keys)) and
      Enum.all?(@known_constraint_keys, fn key ->
        case Map.fetch(constraints, key) do
          :error -> true
          {:ok, value} -> valid_constraint_value?(key, value)
        end
      end)
  end

  defp valid_constraint_value?(:rate_limit, value), do: is_integer(value) and value > 0

  defp valid_constraint_value?(:allowed_paths, paths) when is_list(paths) do
    proper_list?(paths) and Enum.all?(paths, &(is_binary(&1) and String.valid?(&1)))
  end

  defp valid_constraint_value?(:allowed_paths, _paths), do: false

  defp valid_constraint_value?(
         :time_window,
         %{start_hour: start_hour, end_hour: end_hour} = window
       )
       when map_size(window) == 2 and not is_struct(window) do
    is_integer(start_hour) and start_hour in 0..24 and is_integer(end_hour) and
      end_hour in 0..24
  end

  defp valid_constraint_value?(:time_window, _window), do: false
  defp valid_constraint_value?(:requires_approval, value), do: is_boolean(value)
  defp valid_constraint_value?(:taint_policy, value), do: Capability.valid_taint_policy?(value)

  defp proper_list?([]), do: true
  defp proper_list?([_head | tail]), do: proper_list?(tail)
  defp proper_list?(_other), do: false

  @doc """
  Get the validated universal baseline capability templates. An active policy
  claim supplies the frozen list; a VM without a claim reads current host data.
  Self-scoped URIs are expanded by the grant path.
  """
  @spec base_capabilities() :: {:ok, [map()]} | {:error, :unavailable}
  def base_capabilities do
    case PolicyHost.snapshot_or_unclaimed() do
      {:ok, %{base_capability_templates: templates}} ->
        {:ok, templates}

      :unclaimed ->
        case admit_base_capability_templates(get(:base_capability_templates, nil)) do
          {:ok, templates} -> {:ok, templates}
          {:error, _reason} -> {:error, :unavailable}
        end

      _ ->
        {:error, :unavailable}
    end
  end

  @doc """
  Generate the universal baseline capability maps for an agent, expanding
  self-scoped (`/self/`) URIs to the agent's id.
  """
  @spec generate_capabilities(String.t()) :: {:ok, [map()]} | {:error, :unavailable}
  def generate_capabilities(agent_id) do
    with {:ok, templates} <- base_capabilities() do
      {:ok,
       Enum.map(templates, fn template ->
         resource_uri =
           template.resource_uri
           |> String.replace("/self/", "/#{agent_id}/")
           |> String.replace(~r"/self$", "/#{agent_id}")

         %{
           resource_uri: resource_uri,
           principal_id: agent_id,
           constraints: template.constraints,
           metadata: %{
             source: :trust_baseline,
             generated_at: DateTime.utc_now()
           }
         }
       end)}
    end
  end

  # Private helpers

  defp get(key, default), do: Application.get_env(:arbor_trust, key, default)
end
