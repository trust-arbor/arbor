defmodule Arbor.Trust.PolicyEnforcer do
  @moduledoc """
  Trust-layer JIT capability granting.

  This module is the policy-side pre-authorize step from the A1 authorization
  boundary move. It may mint a session-scoped capability from an explicit trust
  policy decision, then the security kernel authorizes that concrete capability.

  `Arbor.Security.AuthDecision` must not call this module. The dependency only
  points policy -> kernel.
  """

  alias Arbor.Contracts.Security.{Capability, CapabilityUri}
  alias Arbor.Trust.ApprovalGuard
  alias Arbor.Trust.CapabilityProfileRegistry
  alias Arbor.Trust.CapabilityGrantOwner
  alias Arbor.Trust.Config

  require Logger

  @source :trust_policy_enforcer
  @legacy_source :policy_enforcer

  @doc """
  Ensure `principal_id` has a capability for `resource_uri`.

  Existing capabilities are returned unchanged. On a miss, the trust policy may
  mint an explicit capability. `:block` denies; `:ask`, `:allow`, and `:auto`
  mint capabilities stamped with policy provenance.

  The policy grants under `:ask` before anyone has been asked, so such a
  capability carries the `requires_approval` constraint. The security kernel and
  `Arbor.Security.FileGuard` then refuse it without an approval too, whether or
  not the caller came through `Arbor.Trust.authorize/4`.
  """
  @spec ensure_capability(String.t(), String.t(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def ensure_capability(principal_id, resource_uri, opts \\ []) do
    with {:ok, resource_uri} <-
           Arbor.Security.normalize_authorization_resource_uri(resource_uri, opts) do
      case find_existing_capability(principal_id, resource_uri, opts) do
        {:ok, cap} -> {:ok, cap}
        {:error, :not_found} -> check(principal_id, resource_uri, opts)
        {:error, _reason} -> {:error, :unauthorized}
      end
    end
  end

  @doc """
  Check trust profile and optionally mint a session-scoped capability.
  """
  @spec check(String.t(), String.t(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def check(principal_id, resource_uri, opts \\ []) do
    if enabled?() do
      with signed_request when not is_nil(signed_request) <-
             Keyword.get(opts, :capability_grant_request),
           {:ok, cap} <- CapabilityGrantOwner.request(signed_request, grant_owner()) do
        if cap.principal_id == principal_id and cap.resource_uri == resource_uri do
          {:ok, cap}
        else
          {:error, :unauthorized}
        end
      else
        _ -> {:error, :unauthorized}
      end
    else
      {:error, :unauthorized}
    end
  end

  @doc false
  @spec grant_spec(String.t(), String.t(), keyword()) ::
          {:ok, %{profile: map(), mode: :ask | :allow | :auto, constraints: map()}}
          | {:error, :unauthorized}
  def grant_spec(principal_id, resource_uri, opts \\ []) do
    # A principal with no stored profile is never minted for. Policy resolution
    # would substitute a stub whose baseline is `:ask`, and `:ask` is a grant
    # decision, so a deleted profile would be minted for again at once.
    if enabled?() and known_trust_profile?(principal_id) do
      mode = get_effective_mode(principal_id, resource_uri, opts)

      case grant_decision(resource_uri, mode) do
        {:grant, profile, grant_mode} ->
          {:ok,
           %{
             profile: profile,
             mode: grant_mode,
             constraints: grant_constraints(profile, resource_uri, mode)
           }}

        {:deny, reason} ->
          log_mint_denial(principal_id, resource_uri, mode, reason)
          {:error, :unauthorized}
      end
    else
      {:error, :unauthorized}
    end
  rescue
    _ -> {:error, :unauthorized}
  catch
    :exit, _ -> {:error, :unauthorized}
  end

  @doc """
  Return whether trust policy may mint a missing capability for a resource.

  This is a read-only mirror of `check/3` for authority enumeration. It does not
  grant capabilities or emit grant signals.

  An unknown principal (no stored trust profile) is never mintable. Policy
  resolution otherwise substitutes a stub profile whose default baseline is
  `:ask`, and `:ask` is a grant decision — that would expose every profiled
  URI to a no-grant agent whenever the enforcer is on (production default).
  """
  @spec mintable?(String.t(), String.t(), keyword()) :: boolean()
  def mintable?(principal_id, resource_uri, opts \\ []) do
    if enabled?() and known_trust_profile?(principal_id) do
      with {:ok, resource_uri} <-
             Arbor.Security.normalize_authorization_resource_uri(resource_uri, opts) do
        mode = get_effective_mode(principal_id, resource_uri, opts)

        case grant_decision(resource_uri, mode) do
          {:grant, _profile, _grant_mode} -> true
          {:deny, _reason} -> false
        end
      else
        _ -> false
      end
    else
      false
    end
  end

  @doc """
  Revoke the trust-minted capabilities a profile change has made stale.

  A capability is stale when the mode it was minted under no longer matches
  the principal's current mode for its resource, when only one of the two says
  that a person has to approve each use, or when it can still be delegated.
  Without a stored profile all of them are stale; if the profile
  store cannot say whether there is one, nothing is revoked and the result is
  `{:error, :trust_profile_unavailable}`. With `scope: :all` every
  trust-minted capability is revoked whatever the current mode says; use it
  when the profile was deleted or disabled. Capabilities granted any other way
  are never touched.

  Requires a caller-owned Security signing authority in `:actor_authority`.
  That actor must have granted the capability or hold a revoke right for the
  principal. Every stale capability is attempted; if any could not be revoked
  the first such failure is returned. Otherwise returns the number revoked.
  """
  @spec sync_capabilities(String.t(), keyword()) :: {:ok, non_neg_integer()} | {:error, term()}
  def sync_capabilities(principal_id, opts \\ []) do
    # Not gated on `enabled?/0`: switching JIT minting off must not keep the
    # capabilities it minted earlier alive.
    with {:ok, actor_authority} <- fetch_actor_authority(opts),
         {:ok, scope} <- sync_scope(opts) do
      do_sync_capabilities(principal_id, actor_authority, scope)
    end
  end

  defp sync_scope(opts) do
    case Keyword.get(opts, :scope, :stale) do
      scope when scope in [:stale, :all] -> {:ok, scope}
      _other -> {:error, :invalid_sync_scope}
    end
  end

  @doc """
  Whether trust policy minted `capability` under `:ask`.

  Nobody has approved such a grant yet. Each use of it has to be approved.
  """
  @spec ask_grant?(map()) :: boolean()
  def ask_grant?(capability),
    do: trust_minted?(capability) and Capability.requires_approval?(capability)

  @doc "Whether trust-policy JIT minting is enabled."
  @spec enabled?() :: boolean()
  def enabled?, do: Config.policy_enforcer_enabled?()

  defp find_existing_capability(principal_id, resource_uri, opts) do
    with {:ok, capabilities} <- Arbor.Security.list_capabilities(principal_id) do
      case Enum.find(capabilities, fn capability ->
             Arbor.Security.capability_authorizes?(capability, resource_uri, opts)
           end) do
        nil -> {:error, :not_found}
        capability -> {:ok, capability}
      end
    end
  rescue
    _ -> {:error, :store_unavailable}
  catch
    :exit, _ -> {:error, :store_unavailable}
  end

  defp do_sync_capabilities(principal_id, actor_authority, scope) do
    case Arbor.Security.list_capabilities(principal_id) do
      {:ok, caps} ->
        minted = Enum.filter(caps, &trust_minted?/1)

        with {:ok, stale_caps} <- select_stale(minted, principal_id, scope) do
          revoke_stale_capabilities(stale_caps, principal_id, actor_authority)
        end

      {:error, reason} ->
        {:error, {:capability_list_failed, reason}}
    end
  rescue
    e ->
      Logger.warning("[Trust.PolicyEnforcer] sync_capabilities crashed: #{inspect(e)}")
      {:error, :capability_sync_failed}
  catch
    :exit, reason -> {:error, {:capability_sync_exit, reason}}
  end

  defp select_stale([], _principal_id, _scope), do: {:ok, []}
  defp select_stale(minted, _principal_id, :all), do: {:ok, minted}

  # No stored profile means nothing would be minted, so everything is stale.
  # That has to be the store's answer and not an outage: a store that is down,
  # or whose backend cannot be read, must not cost every agent its grants.
  defp select_stale(minted, principal_id, :stale) do
    cond do
      known_trust_profile?(principal_id) ->
        {:ok, Enum.filter(minted, &stale?(&1, principal_id))}

      Arbor.Trust.Store.profile_absent?(principal_id) ->
        {:ok, minted}

      true ->
        {:error, :trust_profile_unavailable}
    end
  end

  # A capability is stale when minting it again now would be refused, or
  # would produce a grant of the other approval class, one that differs in
  # whether each use needs an approval (before 2026-12-23 an `:ask` grant did not
  # say so), or one that cannot be delegated: grants minted before 2026-11-22 had
  # a delegation depth of 3, and a delegated copy is out of the owner's reach.
  # Asking `grant_decision/2` and `grant_constraints/3` keeps this in step with
  # minting: a high-risk URI that is minted as `:ask` under an `:auto` rule is not
  # stale, an unprofiled or forbidden URI is, and an unknown mode fails closed.
  defp stale?(cap, principal_id) do
    current_mode = get_effective_mode(principal_id, cap.resource_uri, [])

    case grant_decision(cap.resource_uri, current_mode) do
      {:grant, profile, expected_mode} ->
        expected = %{constraints: grant_constraints(profile, cap.resource_uri, current_mode)}

        cap.delegation_depth > 0 or
          approval_class(expected_mode) != minted_class(cap) or
          Capability.requires_approval?(expected) != Capability.requires_approval?(cap)

      {:deny, _reason} ->
        true
    end
  end

  defp approval_class(:ask), do: :attended
  defp approval_class(mode) when mode in [:allow, :auto], do: :unattended

  # Legacy grants carry no mode; the approval constraint is what they have. A
  # mode that is present but not one this module writes is neither class, so
  # the grant is always stale.
  defp minted_class(cap) do
    case {minted_mode(cap), normalize_minted_mode(minted_mode(cap))} do
      {nil, nil} -> if Capability.requires_approval?(cap), do: :attended, else: :unattended
      {_unrecognised, nil} -> :unrecognised
      {_raw, mode} -> approval_class(mode)
    end
  end

  # Metadata comes back with string values after a round trip through a
  # persistent capability store.
  defp normalize_minted_mode(mode) when mode in [:ask, :allow, :auto], do: mode
  defp normalize_minted_mode("ask"), do: :ask
  defp normalize_minted_mode("allow"), do: :allow
  defp normalize_minted_mode("auto"), do: :auto
  defp normalize_minted_mode(_mode), do: nil

  # Every stale capability is attempted. One the actor may not revoke (it did
  # not grant it and holds no revoke right) must not shield the rest, so the
  # first failure is remembered and returned after the pass. One that is gone is
  # no failure: after a profile change the grant owner does the same work.
  defp revoke_stale_capabilities(stale_caps, principal_id, actor_authority) do
    {revoked, first_failure} =
      Enum.reduce(stale_caps, {0, nil}, fn cap, {revoked, first_failure} ->
        case Arbor.Security.revoke(cap.id, actor_authority: actor_authority) do
          :ok -> {revoked + 1, first_failure}
          {:error, :not_found} -> {revoked, first_failure}
          {:error, reason} -> {revoked, first_failure || {cap.id, reason}}
          other -> {revoked, first_failure || {cap.id, other}}
        end
      end)

    if revoked > 0 do
      Logger.info(
        "[Trust.PolicyEnforcer] Revoked #{revoked} stale capabilities for #{principal_id}",
        principal_id: principal_id,
        revoked: revoked
      )
    end

    case first_failure do
      nil -> {:ok, revoked}
      {cap_id, reason} -> {:error, {:capability_revocation_failed, cap_id, reason}}
    end
  end

  defp fetch_actor_authority(opts) when is_list(opts) do
    case Keyword.fetch(opts, :actor_authority) do
      {:ok, authority} when not is_nil(authority) -> {:ok, authority}
      _ -> {:error, :capability_mutation_unauthorized}
    end
  end

  defp fetch_actor_authority(_opts), do: {:error, :capability_mutation_unauthorized}

  defp grant_owner do
    Application.get_env(:arbor_trust, :capability_grant_owner, CapabilityGrantOwner)
  end

  defp known_trust_profile?(principal_id) when is_binary(principal_id) do
    match?({:ok, _profile}, Arbor.Trust.Store.get_profile(principal_id))
  rescue
    _ -> false
  catch
    :exit, _ -> false
  end

  defp known_trust_profile?(_principal_id), do: false

  defp get_effective_mode(principal_id, resource_uri, opts) do
    policy = Config.policy_module()

    if Code.ensure_loaded?(policy) and function_exported?(policy, :effective_mode, 3) do
      apply(policy, :effective_mode, [principal_id, resource_uri, opts])
    else
      :block
    end
  rescue
    _ -> :block
  catch
    :exit, _ -> :block
  end

  defp grant_decision(resource_uri, mode) do
    case CapabilityProfileRegistry.profile_for(resource_uri) do
      nil ->
        {:deny, :unprofiled}

      %{default_approval: :forbid} ->
        {:deny, :forbidden_profile}

      profile ->
        grant_decision_for_profile(profile, mode)
    end
  end

  defp grant_decision_for_profile(_profile, :block), do: {:deny, :blocked}

  defp grant_decision_for_profile(profile, :ask), do: {:grant, profile, :ask}

  # An :auto/:allow rule on a high-risk capability mints a grant that is recorded
  # as :ask. The record is all that is clamped. The policy itself says :auto, so
  # neither `grant_constraints/3` nor ApprovalGuard asks about such a grant. A
  # resource that must never run unattended needs a security ceiling or a place
  # in ApprovalGuard's always-locked classes.
  defp grant_decision_for_profile(profile, mode) when mode in [:auto, :allow] do
    if auto_grantable_profile?(profile) do
      {:grant, profile, mode}
    else
      {:grant, profile, :ask}
    end
  end

  defp grant_decision_for_profile(_profile, mode), do: {:deny, {:unknown_mode, mode}}

  # `mode` is what the policy says about the resource, not the clamped mode that
  # is recorded on the grant. The mark belongs wherever ApprovalGuard asks about
  # every use of the resource.
  defp grant_constraints(profile, resource_uri, mode) do
    if mode == :ask or ApprovalGuard.always_locked?(resource_uri),
      do: Map.put(profile.default_constraints, :requires_approval, true),
      else: profile.default_constraints
  end

  defp auto_grantable_profile?(%{
         blast_radius: :low,
         reversibility: reversibility,
         effect_class: effect_class,
         default_approval: default_approval,
         cost_class: :cheap
       })
       when reversibility in [:read_only, :reversible] and
              effect_class in [:read, :local_write] and
              default_approval in [:auto, :notify],
       do: true

  defp auto_grantable_profile?(_profile), do: false

  defp log_mint_denial(principal_id, resource_uri, mode, reason) do
    Logger.debug(
      "[Trust.PolicyEnforcer] refused to mint #{CapabilityUri.outline(resource_uri)}: " <>
        inspect(reason),
      principal_id: principal_id,
      mode: mode,
      reason: reason
    )
  end

  defp trust_minted?(cap) do
    metadata = cap.metadata || %{}
    source = Map.get(metadata, :source) || Map.get(metadata, "source")
    legacy = Map.get(metadata, :legacy_source) || Map.get(metadata, "legacy_source")

    source in [@source, Atom.to_string(@source), @legacy_source, Atom.to_string(@legacy_source)] or
      legacy in [@legacy_source, Atom.to_string(@legacy_source)]
  end

  defp minted_mode(cap) do
    metadata = cap.metadata || %{}
    Map.get(metadata, :mode) || Map.get(metadata, "mode")
  end
end
