defmodule Arbor.Trust.CapabilityProfileRegistry do
  @moduledoc """
  Resolved capability-profile coverage for registered non-action URI prefixes.

  `Arbor.Security.UriRegistry` owns URI membership. This module projects the
  trust-owned profile defaults over that registry and records an owner/reason
  row for registered prefixes that do not yet have a dedicated profile.

  Generated `arbor://action/...` prefixes are projected by an explicit
  action-profile provider so `arbor_trust` does not depend upward on
  `arbor_actions`. The provider is read through
  `Arbor.Trust.Config.action_profile_provider/0` at snapshot time.
  """

  alias Arbor.Contracts.Security.CapabilityProfile
  alias Arbor.Contracts.Security.CapabilityUri
  alias Arbor.Trust.{CapabilityRiskProfiles, Config, PolicyHost}

  @type coverage_row :: %{
          required(:uri_prefix) => String.t(),
          required(:owner) => atom() | nil,
          required(:profile) => CapabilityProfile.t() | nil,
          required(:not_profileable_reason) => String.t() | nil
        }

  @doc "Return the resolved profiles known to the trust registry."
  @spec profiles() :: [CapabilityProfile.t()]
  def profiles do
    case PolicyHost.snapshot() do
      {:ok, %{capability_profiles: profiles}} when is_list(profiles) ->
        profiles

      _unavailable ->
        project_profiles(include_action_provider: false)
    end
  end

  @doc """
  Project passive capability profiles and, optionally, an explicit action-profile
  provider. A supplied `:passive_profiles` list is the already-admitted startup
  snapshot; without it this helper reads current host configuration.
  """
  @spec project_profiles(keyword()) :: [CapabilityProfile.t()]
  def project_profiles(opts \\ []) do
    passive_profiles =
      case Keyword.fetch(opts, :passive_profiles) do
        {:ok, profiles} -> profiles
        :error -> CapabilityRiskProfiles.profiles()
      end

    action_profiles =
      if Keyword.get(opts, :include_action_provider, false) do
        action_namespace_profiles()
      else
        []
      end

    (passive_profiles ++ action_profiles)
    |> Enum.uniq_by(& &1.uri_prefix)
    |> Enum.sort_by(& &1.uri_prefix)
  end

  @doc "Find the most-specific profile covering a resource URI or registered prefix."
  @spec profile_for(String.t()) :: CapabilityProfile.t() | nil
  def profile_for(uri) when is_binary(uri) do
    profiles()
    |> Enum.filter(&CapabilityUri.prefix_match?(&1.uri_prefix, uri))
    |> Enum.sort_by(
      fn profile -> profile.uri_prefix |> CapabilityUri.parse!() |> length_segments() end,
      :desc
    )
    |> List.first()
  end

  def profile_for(_uri), do: nil

  @doc """
  Return coverage rows for canonical and feature-registered URI prefixes.

  A row is complete when it has a profile, or when it has both an owner and an
  explicit `not_profileable_reason`.
  """
  @spec coverage_rows() :: [coverage_row()]
  def coverage_rows do
    Arbor.Security.registered_uri_prefixes()
    |> Enum.map(&canonicalize_prefix!/1)
    |> Enum.uniq()
    |> Enum.sort()
    |> Enum.map(&coverage_row/1)
  end

  @doc "Rows missing both a profile and a complete owner/reason annotation."
  @spec coverage_gaps() :: [coverage_row()]
  def coverage_gaps do
    Enum.reject(coverage_rows(), &complete_row?/1)
  end

  @doc "True when every registered prefix has a profile or reason row."
  @spec coverage_complete?() :: boolean()
  def coverage_complete?, do: coverage_gaps() == []

  @doc "Return the owner for a canonical registered prefix, when known."
  @spec owner_for(String.t()) :: atom() | nil
  def owner_for(uri_prefix) when is_binary(uri_prefix) do
    with {:ok, parsed} <- CapabilityUri.parse(uri_prefix) do
      owner_for_parsed(parsed)
    else
      _ -> nil
    end
  end

  def owner_for(_uri_prefix), do: nil

  defp coverage_row(uri_prefix) do
    profile = profile_for(uri_prefix)
    owner = if profile, do: profile.owner, else: owner_for(uri_prefix)

    %{
      uri_prefix: uri_prefix,
      owner: owner,
      profile: profile,
      not_profileable_reason: not_profileable_reason(uri_prefix, owner, profile)
    }
  end

  defp complete_row?(%{profile: %CapabilityProfile{}}), do: true

  defp complete_row?(%{owner: owner, not_profileable_reason: reason})
       when is_atom(owner) and is_binary(reason) do
    String.trim(reason) != ""
  end

  defp complete_row?(_row), do: false

  defp not_profileable_reason(_uri_prefix, _owner, %CapabilityProfile{}), do: nil

  # arbor://egress/disclose is deliberately NOT profile-governed. Per
  # .arbor/decisions/2026-08-03-interactive-egress-disclosure-capability.md it is
  # an exact, interactive-human-gated disclosure authority: issued only after an
  # authenticated human entry boundary selects a canonical route, bound to agent
  # + session + turn + human principal with short expiry and zero delegation,
  # and revalidated immediately before every external effect. That decision
  # states plainly that "trust standing and ordinary egress capabilities cannot
  # perform this override".
  #
  # A risk profile expresses a posture trust policy applies to a prefix. Giving
  # this one a profile would imply trust standing can reach it, which is exactly
  # the property the design refuses. The generic reason below would also be
  # wrong: it says no profile is declared "yet", implying one is owed.
  defp not_profileable_reason("arbor://egress/disclose" <> _rest, _owner, nil) do
    "owned by arbor_security; deliberately outside trust-profile governance — an " <>
      "exact interactive-disclosure authority bound to agent/session/turn/human " <>
      "principal and revalidated before every external effect. Trust standing " <>
      "cannot perform this override by design; see " <>
      ".arbor/decisions/2026-08-03-interactive-egress-disclosure-capability.md"
  end

  defp not_profileable_reason(_uri_prefix, nil, nil), do: nil

  defp not_profileable_reason(_uri_prefix, owner, nil) do
    "owned by #{owner}; no dedicated risk profile is declared for this registered " <>
      "prefix yet, so it remains governed by facade authorization and explicit grants"
  end

  defp owner_for_parsed(%CapabilityUri{domain: domain}) do
    case PolicyHost.snapshot() do
      {:ok, %{canonical_domain_owners: canonical, feature_domain_owners: feature}} ->
        Map.get(canonical, domain) || Map.get(feature, domain)

      _unavailable ->
        nil
    end
  end

  defp canonicalize_prefix!(uri_prefix) do
    uri_prefix
    |> CapabilityUri.parse!()
    |> CapabilityUri.canonical()
  end

  defp length_segments(%CapabilityUri{segments: segments}), do: length(segments)

  defp action_namespace_profiles do
    provider = Config.action_profile_provider()

    if is_atom(provider) and not is_nil(provider) and
         Code.ensure_loaded?(provider) and
         function_exported?(provider, :action_namespace_capability_profiles, 0) do
      provider
      |> apply(:action_namespace_capability_profiles, [])
      |> Enum.filter(&match?(%CapabilityProfile{}, &1))
    else
      []
    end
  rescue
    _ -> []
  catch
    :exit, _ -> []
  end
end
