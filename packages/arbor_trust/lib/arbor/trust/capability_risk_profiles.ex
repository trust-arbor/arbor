defmodule Arbor.Trust.CapabilityRiskProfiles do
  @moduledoc """
  Capability risk profiles used by trust policy projections.

  A host supplies the passive high-risk and low-friction profile specifications.
  Trust validates them before either startup profile binds a policy claim.
  Direct projection helpers re-read host data and operator overrides on each
  call; an active policy claim remains frozen for its VM lifetime.

  Operator profile overrides live in:

      config :arbor_trust, :capability_profile_overrides, %{
        "arbor://fs/write" => %{default_approval: :forbid}
      }

  The older `:security_ceilings` config still layers over the projected ceiling
  map in `ProfileResolver`; this module owns the profile-shaped default truth.
  """

  alias Arbor.Contracts.Security.CapabilityProfile
  alias Arbor.Contracts.Security.CapabilityUri

  @type risk_profile :: CapabilityProfile.t()
  @type ceiling_mode :: :block | :ask | :allow | :auto
  @type graduation_threshold :: non_neg_integer() | :never
  @type passive_catalogue :: %{
          high_risk: [risk_profile()],
          low_friction: [risk_profile()],
          profiles: [risk_profile()]
        }

  @doc "Validate host specifications and resolve operator overrides without raising."
  @spec admit_passive_profile_specs(term(), term()) ::
          {:ok, passive_catalogue()} | {:error, :malformed_policy_snapshot}
  def admit_passive_profile_specs(specs, overrides \\ %{})

  def admit_passive_profile_specs(
        %{high_risk: high_risk, low_friction: low_friction} = specs,
        overrides
      )
      when map_size(specs) == 2 do
    with {:ok, high_risk} <- admit_spec_group(high_risk),
         {:ok, low_friction} <- admit_spec_group(low_friction),
         :ok <- require_nonempty(high_risk, low_friction),
         :ok <- require_unique_uris(high_risk ++ low_friction),
         {:ok, resolved} <- apply_overrides_safely(high_risk ++ low_friction, overrides) do
      {resolved_high_risk, resolved_low_friction} = Enum.split(resolved, length(high_risk))

      admit_passive_profile_catalogue(%{
        high_risk: resolved_high_risk,
        low_friction: resolved_low_friction
      })
    end
  end

  def admit_passive_profile_specs(_specs, _overrides),
    do: {:error, :malformed_policy_snapshot}

  @doc "Revalidate a frozen passive catalogue without consulting live configuration."
  @spec admit_passive_profile_catalogue(term()) ::
          {:ok, passive_catalogue()} | {:error, :malformed_policy_snapshot}
  def admit_passive_profile_catalogue(%{high_risk: high_risk, low_friction: low_friction} = data)
      when map_size(data) == 2 do
    with {:ok, high_risk} <- admit_resolved_group(high_risk),
         {:ok, low_friction} <- admit_resolved_group(low_friction),
         :ok <- require_nonempty(high_risk, low_friction),
         :ok <- require_unique_uris(high_risk ++ low_friction) do
      {:ok,
       %{
         high_risk: high_risk,
         low_friction: low_friction,
         profiles: high_risk ++ low_friction
       }}
    end
  end

  def admit_passive_profile_catalogue(_data),
    do: {:error, :malformed_policy_snapshot}

  @doc "Return host-supplied URI profiles before operator overrides."
  @spec inline_profiles() :: [risk_profile()]
  def inline_profiles do
    admitted_base!().profiles
  end

  @doc "Return declared URI profiles with operator overrides applied."
  @spec profiles() :: [risk_profile()]
  def profiles do
    admitted_base!().profiles |> apply_profile_overrides(profile_overrides())
  end

  @doc """
  Return declared high-risk URI profiles.

  Kept for the Ring A public API. Low-friction read profiles are intentionally
  excluded because they do not require independent hard-gate rows.
  """
  @spec high_risk_profiles() :: [risk_profile()]
  def high_risk_profiles do
    base = admitted_base!()
    high_risk_uris = MapSet.new(base.high_risk, & &1.uri_prefix)

    base.profiles
    |> apply_profile_overrides(profile_overrides())
    |> Enum.filter(&MapSet.member?(high_risk_uris, &1.uri_prefix))
  end

  @doc """
  Project capability profiles into security ceilings.
  """
  @spec security_ceilings() :: %{String.t() => ceiling_mode()}
  def security_ceilings, do: security_ceilings(profiles())

  @spec security_ceilings([risk_profile()]) :: %{String.t() => ceiling_mode()}
  def security_ceilings(profiles) when is_list(profiles) do
    profiles
    |> Enum.flat_map(fn profile ->
      case ceiling_mode(profile) do
        nil -> []
        mode -> [{profile.uri_prefix, mode}]
      end
    end)
    |> Map.new()
  end

  @doc "Project capability profiles into graduation thresholds."
  @spec graduation_thresholds() :: %{String.t() => graduation_threshold()}
  def graduation_thresholds do
    profiles()
    |> Map.new(fn profile -> {profile.uri_prefix, graduation_threshold(profile)} end)
  end

  @doc "Project capability profiles into default capability constraints."
  @spec default_constraints() :: %{String.t() => map()}
  def default_constraints do
    profiles()
    |> Map.new(fn profile -> {profile.uri_prefix, profile.default_constraints} end)
  end

  @doc "Project capability profiles into delegation defaults."
  @spec delegation_defaults() :: %{String.t() => boolean()}
  def delegation_defaults do
    profiles()
    |> Map.new(fn profile -> {profile.uri_prefix, profile.delegable} end)
  end

  @doc "Project capability profiles into approval defaults."
  @spec approval_defaults() :: %{String.t() => CapabilityProfile.default_approval()}
  def approval_defaults do
    profiles()
    |> Map.new(fn profile -> {profile.uri_prefix, profile.default_approval} end)
  end

  @doc """
  Derive the ceiling mode from a capability risk profile.
  """
  @spec ceiling_mode(risk_profile() | %{required(:default_approval) => atom()}) ::
          ceiling_mode() | nil
  def ceiling_mode(%{default_approval: :forbid}), do: :block
  def ceiling_mode(%{default_approval: :require_human}), do: :ask
  def ceiling_mode(%{default_approval: :notify}), do: :allow
  def ceiling_mode(%{default_approval: :auto}), do: nil

  @doc """
  Derive the confirmation threshold from a capability risk profile.

  Profiles opt into graduation explicitly via `graduation_eligible`. Mutating
  governance, trust, identity, and financial effects never graduate even if
  misconfigured as eligible. Egress and process-spawn profiles require a longer
  evidence streak than local writes.
  """
  @spec graduation_threshold(risk_profile()) :: graduation_threshold()
  def graduation_threshold(%CapabilityProfile{graduation_eligible: false}), do: :never
  def graduation_threshold(%CapabilityProfile{default_approval: :forbid}), do: :never
  def graduation_threshold(%CapabilityProfile{default_approval: :auto}), do: 0
  def graduation_threshold(%CapabilityProfile{effect_class: :governance}), do: :never
  def graduation_threshold(%CapabilityProfile{effect_class: :trust_mutating}), do: :never
  def graduation_threshold(%CapabilityProfile{effect_class: :identity_mutating}), do: :never
  def graduation_threshold(%CapabilityProfile{effect_class: :financial}), do: :never
  def graduation_threshold(%CapabilityProfile{reversibility: :irreversible}), do: :never
  def graduation_threshold(%CapabilityProfile{blast_radius: :critical}), do: :never
  def graduation_threshold(%CapabilityProfile{effect_class: :network_egress}), do: 5
  def graduation_threshold(%CapabilityProfile{effect_class: :process_spawn}), do: 5
  def graduation_threshold(%CapabilityProfile{blast_radius: :high}), do: 3
  def graduation_threshold(%CapabilityProfile{blast_radius: :medium}), do: 2
  def graduation_threshold(%CapabilityProfile{blast_radius: :low}), do: 1

  defp admitted_base! do
    case admit_passive_profile_specs(Application.get_env(:arbor_trust, :passive_profile_specs)) do
      {:ok, catalogue} ->
        catalogue

      {:error, _reason} ->
        raise ArgumentError, ":passive_profile_specs must be a valid nonempty catalogue"
    end
  end

  defp admit_spec_group(group), do: admit_spec_group(group, [])
  defp admit_spec_group([], acc), do: {:ok, Enum.reverse(acc)}

  defp admit_spec_group([spec | rest], acc) do
    with {:ok, profile} <- profile_from_spec(spec) do
      admit_spec_group(rest, [profile | acc])
    end
  end

  defp admit_spec_group(_group, _acc), do: {:error, :malformed_policy_snapshot}

  defp profile_from_spec(
         {uri_prefix, owner, blast_radius, reversibility, effect_class, data_class, arg_dependent,
          default_approval, graduation_eligible, cost_class}
       ) do
    profile_from_spec({
      uri_prefix,
      owner,
      blast_radius,
      reversibility,
      effect_class,
      data_class,
      arg_dependent,
      default_approval,
      graduation_eligible,
      cost_class,
      %{}
    })
  end

  defp profile_from_spec(
         {uri_prefix, owner, blast_radius, reversibility, effect_class, data_class, arg_dependent,
          default_approval, graduation_eligible, cost_class, default_constraints}
       ) do
    if valid_owner?(owner) do
      case CapabilityProfile.new(%{
             uri_prefix: uri_prefix,
             owner: owner,
             blast_radius: blast_radius,
             reversibility: reversibility,
             effect_class: effect_class,
             data_class: data_class,
             arg_dependent: arg_dependent,
             default_approval: default_approval,
             default_constraints: default_constraints,
             delegable: false,
             cost_class: cost_class,
             graduation_eligible: graduation_eligible
           }) do
        {:ok, profile} -> {:ok, profile}
        {:error, _reason} -> {:error, :malformed_policy_snapshot}
      end
    else
      {:error, :malformed_policy_snapshot}
    end
  end

  defp profile_from_spec(_spec), do: {:error, :malformed_policy_snapshot}

  defp admit_resolved_group(group), do: admit_resolved_group(group, [])
  defp admit_resolved_group([], acc), do: {:ok, Enum.reverse(acc)}

  defp admit_resolved_group([%CapabilityProfile{} = profile | rest], acc) do
    case CapabilityProfile.new(Map.from_struct(profile)) do
      {:ok, ^profile} -> admit_resolved_group(rest, [profile | acc])
      _ -> {:error, :malformed_policy_snapshot}
    end
  end

  defp admit_resolved_group(_group, _acc), do: {:error, :malformed_policy_snapshot}

  defp valid_owner?(owner), do: is_atom(owner) and owner not in [nil, true, false]

  defp require_nonempty([], []), do: {:error, :malformed_policy_snapshot}
  defp require_nonempty(_high_risk, _low_friction), do: :ok

  defp require_unique_uris(profiles) do
    uris = MapSet.new(profiles, & &1.uri_prefix)
    if MapSet.size(uris) == length(profiles), do: :ok, else: {:error, :malformed_policy_snapshot}
  end

  defp apply_overrides_safely(profiles, overrides) do
    overrides = if is_nil(overrides), do: %{}, else: overrides

    try do
      {:ok, apply_profile_overrides(profiles, canonicalize_override_keys(overrides))}
    rescue
      ArgumentError -> {:error, :malformed_policy_snapshot}
    end
  end

  defp apply_profile_overrides(profiles, overrides) do
    profile_uris = MapSet.new(profiles, & &1.uri_prefix)
    unknown_uris = overrides |> Map.keys() |> Enum.reject(&MapSet.member?(profile_uris, &1))

    if unknown_uris != [] do
      raise ArgumentError,
            "capability profile overrides reference unknown profile URIs: " <>
              inspect(Enum.sort(unknown_uris))
    end

    Enum.map(profiles, fn profile ->
      case Map.get(overrides, profile.uri_prefix) do
        nil -> profile
        attrs -> CapabilityProfile.merge!(profile, attrs)
      end
    end)
  end

  defp profile_overrides do
    :arbor_trust
    |> Application.get_env(:capability_profile_overrides, %{})
    |> Kernel.||(%{})
    |> canonicalize_override_keys()
  end

  defp canonicalize_override_keys(overrides) when is_map(overrides) do
    Map.new(overrides, fn {uri_prefix, attrs} ->
      {canonicalize_prefix!(uri_prefix), attrs}
    end)
  end

  defp canonicalize_override_keys(_overrides) do
    raise ArgumentError, ":capability_profile_overrides must be a map"
  end

  defp canonicalize_prefix!(uri_prefix) when is_binary(uri_prefix) do
    case CapabilityUri.parse(uri_prefix) do
      {:ok, %CapabilityUri{wildcard: :none, segments: segments} = parsed} ->
        if ".." in segments do
          raise ArgumentError,
                "invalid capability profile override URI #{inspect(uri_prefix)}: " <>
                  "traversal-like segments are not allowed"
        end

        CapabilityUri.canonical(parsed)

      {:ok, _parsed} ->
        raise ArgumentError,
              "invalid capability profile override URI #{inspect(uri_prefix)}: " <>
                "wildcards are not allowed"

      {:error, reason} ->
        raise ArgumentError,
              "invalid capability profile override URI #{inspect(uri_prefix)}: #{inspect(reason)}"
    end
  end

  defp canonicalize_prefix!(uri_prefix) do
    raise ArgumentError,
          "capability profile override URI must be a string: #{inspect(uri_prefix)}"
  end
end
