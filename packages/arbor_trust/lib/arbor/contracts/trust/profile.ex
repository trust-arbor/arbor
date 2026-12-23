defmodule Arbor.Contracts.Trust.Profile do
  @moduledoc """
  Trust profile data structure for self-improving agents.

  A trust profile carries an agent's frozen state and URI-prefix authorization
  rules (`baseline` + `rules`).

  ## Frozen State

  A frozen agent has to ask. What its `baseline` and `rules` resolve to stays
  recorded, but `:allow` and `:auto` count as `:ask` until a person lifts the
  freeze, except for the agent's own thinking and memory
  (`Arbor.Trust.Authority.frozen_mode/3`). It also earns no new autonomy.

  A freeze does not revoke a capability that somebody granted explicitly. To stop
  an agent altogether, set its rules and baseline to `:block` or delete the
  profile.

  ## Outside content

  `outside_content_at` is when the agent last read something from outside, such as a
  web page. What it does alone after that may need an approval
  (`Arbor.Trust.Authority.outside_content_mode/3`).

  ## Authorization

  Authorization reads `baseline` + `rules` (URI-prefix trust rules). There is no
  trust-tier band — granular baseline/rules + capability checks govern access.

  @version "1.0.0"
  """

  use TypedStruct

  @derive {Jason.Encoder,
           only: [
             :agent_id,
             :frozen,
             :frozen_reason,
             :frozen_at,
             :outside_content_at,
             :baseline,
             :rules,
             :model_constraints,
             :egress_modes,
             :created_at,
             :updated_at,
             :last_activity_at
           ]}
  typedstruct enforce: true do
    @typedoc "Trust profile for a self-improving agent"

    # Identity
    field(:agent_id, String.t())

    # Frozen state (circuit breaker)
    field(:frozen, boolean(), default: false)
    field(:frozen_reason, atom(), enforce: false)
    field(:frozen_at, DateTime.t(), enforce: false)
    field(:outside_content_at, DateTime.t(), enforce: false)

    # URI-prefix trust rules (Trust Profiles Redesign)
    # baseline: default mode when no rule matches (:block | :ask | :allow | :auto)
    field(:baseline, atom(), default: :ask)
    # rules: %{"arbor://shell" => :block, "arbor://shell/exec/git" => :ask, ...}
    field(:rules, map(), default: %{})
    # model_constraints: %{{:frontier_cloud, "arbor://shell"} => :ask, ...}
    field(:model_constraints, map(), default: %{})

    # Egress standing (2026-06-14 URI-addressing-vs-classification decision).
    # Per-tier egress mode, keyed by Arbor.Contracts.Security.Classification
    # egress_tier (NOT by URI — the whole point of that decision). Explicit per
    # profile. Unset tiers fall back to a conservative default in
    # Arbor.Trust.Policy. e.g. %{external_provider: :allow, external_peer: :ask}
    field(:egress_modes, map(), default: %{})

    # Timestamps
    field(:created_at, DateTime.t())
    field(:updated_at, DateTime.t())
    field(:last_activity_at, DateTime.t(), enforce: false)
  end

  @doc """
  Create a new trust profile for an agent.

  ## Example

      {:ok, profile} = Profile.new("agent_123")
      profile.frozen
      #=> false
  """
  @spec new(String.t()) :: {:ok, t()} | {:error, term()}
  def new(agent_id) when is_binary(agent_id) and byte_size(agent_id) > 0 do
    now = DateTime.utc_now()

    profile = %__MODULE__{
      agent_id: agent_id,
      frozen: false,
      created_at: now,
      updated_at: now,
      last_activity_at: nil
    }

    {:ok, profile}
  end

  def new(_), do: {:error, :invalid_agent_id}

  @doc """
  Freeze the trust profile.
  """
  @spec freeze(t(), atom()) :: t()
  def freeze(%__MODULE__{} = profile, reason) do
    %{profile | frozen: true, frozen_reason: reason, frozen_at: DateTime.utc_now()}
  end

  @doc """
  Unfreeze the trust profile.
  """
  @spec unfreeze(t()) :: t()
  def unfreeze(%__MODULE__{} = profile) do
    %{profile | frozen: false, frozen_reason: nil, frozen_at: nil}
  end

  @doc """
  Convert profile to a map suitable for persistence.
  """
  @spec to_map(t()) :: map()
  def to_map(%__MODULE__{} = profile) do
    Map.from_struct(profile)
  end
end
