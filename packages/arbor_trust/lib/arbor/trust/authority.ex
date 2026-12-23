defmodule Arbor.Trust.Authority do
  @moduledoc """
  Pure CRC module for trust authority operations.

  Centralizes pure trust logic: profile rule evaluation and profile mutations.
  GenServer wrappers (Manager, Store) call these functions for the actual logic.

  ## CRC Pattern

  - **Construct**: `new_profile/1` — create a trust profile with preset rules
  - **Reduce**: `freeze/2`, `unfreeze/1`, `note_outside_content/2`, `set_rule/3` — pure
    state transitions
  - **Convert**: `effective_mode/3`, `explain/3` — decision output

  All functions are pure — no ETS, no GenServer calls, no side effects.
  """

  alias Arbor.Contracts.Security.CapabilityUri
  alias Arbor.Contracts.Trust.Profile
  alias Arbor.Trust.{Config, Presets, TaintConjunct}

  # How long an agent asks after it has read outside content. A judgement: longer
  # means questions nobody understands any more, shorter is easier to wait out.
  @outside_content_seconds 24 * 60 * 60

  # ===========================================================================
  # Construct
  # ===========================================================================

  @doc """
  Create a new trust profile with the default (cautious) preset rules.

  This is the single entry point for profile creation — it resolves the
  preset (baseline + rules) and applies it.
  """
  @spec new_profile(String.t()) :: Profile.t()
  def new_profile(agent_id) do
    {:ok, profile} = Profile.new(agent_id)
    {baseline, rules} = preset_rules(:cautious)

    %{
      profile
      | baseline: baseline,
        rules: rules,
        created_at: DateTime.utc_now(),
        updated_at: DateTime.utc_now()
    }
  end

  # ===========================================================================
  # Reduce — Freeze
  # ===========================================================================

  @doc "Freeze trust: from now on the agent has to ask, see `frozen_mode/3`."
  @spec freeze(Profile.t(), atom() | String.t()) :: Profile.t()
  def freeze(%Profile{} = profile, reason) do
    %{profile | frozen: true, frozen_reason: reason, frozen_at: DateTime.utc_now()}
  end

  @doc "End a freeze: the rules of the profile count again."
  @spec unfreeze(Profile.t()) :: Profile.t()
  def unfreeze(%Profile{} = profile) do
    %{profile | frozen: false, frozen_reason: nil, frozen_at: nil}
  end

  @doc "Remember that the agent reads something from outside, see `outside_content_mode/3`."
  @spec note_outside_content(Profile.t(), DateTime.t()) :: Profile.t()
  def note_outside_content(%Profile{} = profile, %DateTime{} = now),
    do: %{profile | outside_content_at: now}

  @doc """
  Apply a named preset's baseline and rules to a profile, replacing the
  existing baseline and merging the preset rules over current rules.

  Use this for explicit reset operations (e.g., a user-initiated
  "reset to defaults"). Preset names: `:cautious`, `:balanced`, `:hands_off`,
  `:full_trust`.
  """
  @spec apply_preset(Profile.t(), atom()) :: Profile.t()
  def apply_preset(%Profile{} = profile, preset) do
    {baseline, rules} = preset_rules(preset)

    %{profile | baseline: baseline, rules: Map.merge(profile.rules, rules)}
  end

  # ===========================================================================
  # Reduce — Profile Rules
  # ===========================================================================

  @doc "Set a specific URI rule on the profile."
  @spec set_rule(Profile.t(), String.t(), atom()) :: Profile.t()
  def set_rule(%Profile{} = profile, uri_prefix, mode)
      when mode in [:block, :ask, :allow, :auto] do
    %{profile | rules: Map.put(profile.rules, warn_and_canonicalize_rule(uri_prefix), mode)}
  end

  # A trust rule with a glob (/** or /*) is a dead literal (see
  # Arbor.Contracts.Security.TrustRule): trust rules match by PREFIX, not glob, so
  # it silently never fires. Warn loudly + canonicalize to the bare prefix the
  # matcher actually uses, rather than storing a rule that vanishes to baseline.
  defp warn_and_canonicalize_rule(uri) do
    if Arbor.Contracts.Security.TrustRule.glob?(uri) do
      require Logger

      Logger.warning(
        "[Trust.Authority] set_rule: trust rule #{inspect(uri)} contains a glob; trust rules " <>
          "match by PREFIX not glob. Canonicalizing to the bare prefix."
      )

      canonical_trust_prefix(uri)
    else
      uri
    end
  end

  @doc "Remove a specific URI rule (falls back to baseline)."
  @spec remove_rule(Profile.t(), String.t()) :: Profile.t()
  def remove_rule(%Profile{} = profile, uri_prefix) do
    %{profile | rules: Map.delete(profile.rules, uri_prefix)}
  end

  # ===========================================================================
  # Convert — Mode Resolution
  # ===========================================================================

  @doc """
  Resolve effective mode for a resource URI.

  The most restrictive layer wins:
  1. User preference (longest-prefix match in profile rules)
  2. Security ceiling (system-enforced maximums)
  3. Model constraint (optional per-model-class ceiling)
  4. Taint of the operation's inputs (`Arbor.Trust.TaintConjunct`)
  5. A freeze of the profile (`frozen_mode/3`)
  6. Outside content that the agent has read (`outside_content_mode/3`)
  """
  @spec effective_mode(Profile.t(), String.t(), keyword()) :: :block | :ask | :allow | :auto
  def effective_mode(%Profile{} = profile, resource_uri, opts \\ []) do
    # Layer 1: User preference. Host-designated infrastructure prefixes default
    # to :auto when no profile rule matches. Explicit rules, ceilings, and model
    # constraints can still restrict the result.
    layer1_default =
      if infrastructure_auto?(resource_uri, opts),
        do: :auto,
        else: constrain_baseline(profile.baseline, opts)

    user_mode = resolve_prefix(profile.rules, resource_uri, layer1_default)

    # Layer 2: Security ceilings
    ceilings = Keyword.get_lazy(opts, :security_ceilings, &default_security_ceilings/0)
    ceiling_mode = resolve_prefix(ceilings, resource_uri, :auto)

    # Layer 3: Model constraints
    model_constraints = profile.model_constraints || %{}
    model_class = Keyword.get(opts, :model_class)

    model_mode =
      if model_class do
        resolve_model_constraint(model_constraints, model_class, resource_uri)
      else
        :auto
      end

    # Layer 4: TRUST-15 taint conjunct. Hostile/untrusted operation inputs
    # suspend earned autonomy for high-risk effect classes.
    taint_mode = TaintConjunct.mode(resource_uri, opts)

    # Most restrictive wins
    most_restrictive([
      user_mode,
      ceiling_mode,
      model_mode,
      taint_mode,
      frozen_mode(profile, resource_uri, opts),
      outside_content_mode(profile, resource_uri, opts)
    ])
  end

  @doc """
  What a freeze of the profile allows for `resource_uri`: `:ask`, or `:auto` where
  the freeze does not apply.

  A frozen agent has to ask before anything that reaches beyond itself, whatever
  its rules say. It can still run its own turns and heartbeats
  (`Arbor.Trust.Presets.frozen_exempt_prefixes/0`), use its own memory, and whatever
  the host has designated as infrastructure.
  """
  @spec frozen_mode(Profile.t(), String.t(), keyword()) :: :ask | :auto
  def frozen_mode(profile, resource_uri, opts \\ [])

  def frozen_mode(%Profile{frozen: frozen}, _resource_uri, _opts) when frozen in [false, nil],
    do: :auto

  def frozen_mode(%Profile{} = profile, resource_uri, opts) do
    if own_thinking?(profile.agent_id, resource_uri) or infrastructure_auto?(resource_uri, opts),
      do: :auto,
      else: :ask
  end

  defp own_thinking?(agent_id, resource_uri) do
    case CapabilityUri.parse(resource_uri) do
      {:ok, %{segments: ["memory", _operation], wildcard: :none}} ->
        true

      {:ok, %{segments: ["memory", _operation, ^agent_id | _part]}} ->
        true

      {:ok, _parsed} ->
        Enum.any?(
          Presets.frozen_exempt_prefixes(),
          &CapabilityUri.prefix_match?(&1, resource_uri)
        )

      {:error, _reason} ->
        false
    end
  end

  @doc """
  What outside content that the agent has read leaves of its autonomy for
  `resource_uri`: `:ask`, or `:auto` where this rule does not apply.

  A web page or a message can contain instructions. For 24 hours after an agent has
  read one, it has to ask before the effects that `Arbor.Trust.TaintConjunct` guards,
  if it chose the operation with nobody watching.

  ## Options

  - `:autonomous` — nobody is watching. The caller says so
  - `:egress_tier` — a network effect that stays on this machine or on the premises is
    not asked about
  - `:now` — the time to compare with (default: the current time)
  """
  @spec outside_content_mode(Profile.t(), String.t(), keyword()) :: :ask | :auto
  def outside_content_mode(%Profile{} = profile, resource_uri, opts) do
    # Every rule lookup comes through here. Finding the effect class is the expensive part.
    if Keyword.get(opts, :autonomous) == true and
         recent?(profile.outside_content_at, Keyword.get_lazy(opts, :now, &DateTime.utc_now/0)) and
         TaintConjunct.guarded_effect?(resource_uri, opts) and
         not stays_at_home?(resource_uri, opts),
       do: :ask,
       else: :auto
  end

  defp recent?(nil, _now), do: false

  defp recent?(%DateTime{} = at, now),
    do: DateTime.diff(now, at, :second) < @outside_content_seconds

  defp recent?(_unreadable, _now), do: true

  defp stays_at_home?(resource_uri, opts) do
    TaintConjunct.effect_class(resource_uri, opts) == :network_egress and
      Keyword.get(opts, :egress_tier) in [:on_host, :on_premises]
  end

  @doc "Explain the mode resolution chain for debugging."
  @spec explain(Profile.t(), String.t(), keyword()) :: map()
  def explain(%Profile{} = profile, resource_uri, opts \\ []) do
    ceilings = Keyword.get_lazy(opts, :security_ceilings, &default_security_ceilings/0)
    model_class = Keyword.get(opts, :model_class)

    layer1_default =
      if infrastructure_auto?(resource_uri, opts),
        do: :auto,
        else: constrain_baseline(profile.baseline, opts)

    {user_mode, matching_rule} =
      resolve_prefix_with_match(profile.rules, resource_uri, layer1_default)

    {ceiling_mode, ceiling_match} = resolve_prefix_with_match(ceilings, resource_uri, :auto)

    {model_mode, model_match} =
      if model_class do
        resolve_model_constraint_with_match(
          profile.model_constraints || %{},
          model_class,
          resource_uri
        )
      else
        {:auto, nil}
      end

    taint = TaintConjunct.explain(resource_uri, opts)
    frozen_mode = frozen_mode(profile, resource_uri, opts)
    outside_content_mode = outside_content_mode(profile, resource_uri, opts)

    %{
      resource_uri: resource_uri,
      effective_mode:
        most_restrictive([
          user_mode,
          ceiling_mode,
          model_mode,
          taint.taint_mode,
          frozen_mode,
          outside_content_mode
        ]),
      user_mode: user_mode,
      ceiling_mode: ceiling_mode,
      ceiling_match: ceiling_match,
      model_mode: model_mode,
      model_match: model_match,
      taint_mode: taint.taint_mode,
      operation_taint: taint.operation_taint,
      effect_class: taint.effect_class,
      frozen_mode: frozen_mode,
      frozen_reason: if(frozen_mode == :ask, do: profile.frozen_reason),
      outside_content_mode: outside_content_mode,
      outside_content_at: if(outside_content_mode == :ask, do: profile.outside_content_at),
      baseline: profile.baseline,
      matching_rule: matching_rule
    }
  end

  # A host may explicitly supply URI prefixes for operations that only expose
  # infrastructure. The pure resolver has no product-specific default. A prefix
  # covers what the capability `prefix <> "/**"` would grant: the named resource
  # and its descendants by whole segment. A sibling that only shares leading
  # characters, a URI with a `..` segment and one that does not parse are not
  # covered and keep the baseline. An explicit profile rule and the other
  # decision layers can still restrict the mode.
  @spec infrastructure_auto?(String.t(), keyword()) :: boolean()
  defp infrastructure_auto?(resource_uri, opts) when is_binary(resource_uri) do
    case Config.admit_infrastructure_auto_prefixes(
           Keyword.get(opts, :infrastructure_auto_prefixes, [])
         ) do
      {:ok, prefixes} ->
        Enum.any?(prefixes, &CapabilityUri.capability_match?(&1 <> "/**", resource_uri))

      {:error, :malformed_policy_snapshot} ->
        false
    end
  end

  defp infrastructure_auto?(_resource_uri, _opts), do: false

  @doc """
  Serialize a Profile to a JSON-safe map for persistence.

  Converts DateTime fields to ISO8601 strings. The result is suitable for
  storage in JSONB columns or any backend that needs JSON-serializable data.

  Pair with `from_persistence/1` to round-trip.
  """
  @spec for_persistence(Profile.t()) :: map()
  def for_persistence(%Profile{} = profile) do
    profile
    |> Map.from_struct()
    |> Map.update(:rules, %{}, &(&1 || %{}))
    |> Map.update(:created_at, nil, &maybe_to_iso8601/1)
    |> Map.update(:updated_at, nil, &maybe_to_iso8601/1)
    |> Map.update(:last_activity_at, nil, &maybe_to_iso8601/1)
    |> Map.update(:frozen_at, nil, &maybe_to_iso8601/1)
    |> Map.update(:outside_content_at, nil, &maybe_to_iso8601/1)
  end

  @doc """
  Deserialize a Profile from a persistence map (e.g. loaded from Postgres).

  Handles both atom-keyed and string-keyed maps. Restores DateTime fields,
  coerces rule modes to atoms via `safe_mode/1`, and falls back to defaults
  for missing fields. Returns `{:ok, profile}` or `{:error, :invalid_data}`.

  Pair with `for_persistence/1` for round-trip.
  """
  @spec from_persistence(map()) :: {:ok, Profile.t()} | {:error, :invalid_data}
  def from_persistence(data) when is_map(data) do
    agent_id = data[:agent_id] || data["agent_id"]

    if agent_id do
      {:ok, profile} = Profile.new(agent_id)

      profile =
        Enum.reduce(data, profile, fn
          {k, v}, acc when is_binary(k) ->
            atom_key = safe_to_existing_atom(k)
            if atom_key && Map.has_key?(acc, atom_key), do: %{acc | atom_key => v}, else: acc

          {k, v}, acc when is_atom(k) ->
            if Map.has_key?(acc, k), do: %{acc | k => v}, else: acc
        end)

      # Restore DateTime fields
      profile = %{
        profile
        | created_at: maybe_parse_datetime(profile.created_at),
          updated_at: maybe_parse_datetime(profile.updated_at),
          last_activity_at: maybe_parse_datetime(profile.last_activity_at),
          frozen_at: maybe_parse_datetime(profile.frozen_at),
          # Without its time, this must not look as if it had never happened.
          outside_content_at:
            maybe_parse_datetime(profile.outside_content_at) || profile.outside_content_at
      }

      # Ensure rules keys are strings and modes are valid atoms
      rules =
        for {k, v} <- profile.rules || %{}, into: %{} do
          {to_string(k), safe_mode(v)}
        end

      # Normalize the top-level mode field too — JSON persistence round-trips
      # it as a string, and a string `baseline` slipped past the security
      # ceiling check until 2026-04-07 because `most_restrictive` couldn't
      # compare it with the atom ceilings.
      profile = %{
        profile
        | rules: rules,
          baseline: safe_mode(profile.baseline)
      }

      {:ok, profile}
    else
      {:error, :invalid_data}
    end
  end

  def from_persistence(_), do: {:error, :invalid_data}

  # ===========================================================================
  # Pure Helpers
  # ===========================================================================

  @doc """
  Preset `{baseline, rules}` for a named preset — delegates to
  `Arbor.Trust.Presets`, the single source of preset + ceiling policy data.
  """
  @spec preset_rules(atom()) :: {atom(), map()}
  defdelegate preset_rules(preset), to: Presets

  @doc """
  Most restrictive mode from a list.

  Normalizes string-form modes (`"allow"`, `"ask"`, `"block"`, `"auto"`)
  to their atom equivalents before comparing — historical persistence
  paths sometimes hand back string baselines, and we don't want a stray
  string slipping past the security ceilings because `Enum.min_by`
  preserved its original (non-atom) shape.
  """
  @spec most_restrictive([atom() | String.t()]) :: atom()
  def most_restrictive(modes) do
    modes
    |> Enum.map(&normalize_mode/1)
    |> Enum.min_by(&mode_index/1)
  end

  @doc false
  @spec normalize_mode(atom() | String.t() | term()) :: atom()
  def normalize_mode(mode) when mode in [:block, :ask, :allow, :auto], do: mode
  def normalize_mode("block"), do: :block
  def normalize_mode("ask"), do: :ask
  def normalize_mode("allow"), do: :allow
  def normalize_mode("auto"), do: :auto
  # Unknown / garbage modes default to :ask — fail safe.
  def normalize_mode(_), do: :ask

  @doc """
  Mode of the most specific rule that covers `uri`, or `default` if none does.

  The one matcher for profile rules and security ceilings. A rule covers its own
  URI and the descendants by whole segment, and a trailing `/**` or `/*` changes
  nothing: `arbor://shell/**` is the same rule as `arbor://shell`. The longest
  prefix wins. Two spellings of one prefix resolve to the stricter mode.
  """
  @spec resolve_prefix(map(), String.t(), atom()) :: atom()
  def resolve_prefix(rules, uri, default) do
    {mode, _match} = resolve_prefix_with_match(rules, uri, default)
    mode
  end

  # ===========================================================================
  # Private
  # ===========================================================================

  defp resolve_prefix_with_match(rules, uri, baseline) when is_map(rules) do
    # Longest prefix match
    matching =
      rules
      |> Enum.filter(fn {prefix, _mode} -> prefix_matches?(uri, prefix) end)
      |> Enum.sort_by(fn {prefix, mode} ->
        {-String.length(canonical_trust_prefix(prefix)), mode_index(mode)}
      end)

    case matching do
      [{prefix, mode} | _] -> {mode, {prefix, mode}}
      [] -> {baseline, nil}
    end
  end

  defp resolve_prefix_with_match(_, _, baseline), do: {baseline, nil}

  defp resolve_model_constraint(constraints, model_class, uri) do
    {mode, _match} = resolve_model_constraint_with_match(constraints, model_class, uri)
    mode
  end

  defp resolve_model_constraint_with_match(constraints, model_class, uri) do
    matching =
      constraints
      |> Enum.filter(fn
        {{class, prefix}, _mode} ->
          class == model_class and prefix_matches?(uri, prefix)

        _ ->
          false
      end)
      |> Enum.sort_by(fn {{_, prefix}, _} -> -String.length(prefix) end)

    case matching do
      [{{_, _}, mode} = match | _] -> {mode, match}
      [] -> {:auto, nil}
    end
  end

  # Trust rules match by URI PREFIX, not glob. A trailing "/**" or "/*" is natural to write
  # (capabilities use it for path scope) but here it is a literal that matches nothing, silently
  # disabling the rule. Strip it so the rule covers the subtree its author intended. Canonicalizing
  # at MATCH time (not on write) covers every rule-write path; ceilings are bare so they're unchanged.
  defp canonical_trust_prefix(prefix) do
    prefix
    |> String.replace_suffix("/**", "")
    |> String.replace_suffix("/*", "")
  end

  defp prefix_matches?(uri, prefix) do
    prefix = canonical_trust_prefix(prefix)
    uri == prefix or String.starts_with?(uri, prefix <> "/")
  end

  defp mode_index(:block), do: 0
  defp mode_index(:ask), do: 1
  defp mode_index(:allow), do: 2
  defp mode_index(:auto), do: 3
  # Unknown / non-atom modes are treated as `:ask` (rank 1) — fail safe.
  # Callers should normalize via `normalize_mode/1` first so this branch is
  # only ever reached for genuinely unknown atoms.
  defp mode_index(_), do: 1

  # ── Baseline constraint (P1 — forbid :auto baseline) ──────────────
  # An :auto/:allow BASELINE inverts deny-by-default into a denylist (the ceiling set
  # becomes the sole gate). Baseline may be :block or :ask only; :allow needs an
  # explicit opt-in flag; :auto is disallowed and coerced to :block. Enforced HERE at
  # the effective-mode boundary so it holds for EVERY profile regardless of how the
  # baseline was set. Per-URI :auto/:allow RULES are untouched — earned autonomy on a
  # specific power stays. See capability-policy-model-review (P1). Silent (hot path).
  defp constrain_baseline(:auto, _opts), do: :block

  defp constrain_baseline(:allow, opts) do
    if Keyword.get(opts, :allow_permissive_baseline, false) == true, do: :allow, else: :block
  end

  defp constrain_baseline(baseline, _opts), do: baseline

  # Delegates to Presets (single source). Was a divergent 2-entry fallback; now
  # === the real ceiling, so direct `Authority.effective_mode` callers that bypass
  # ProfileResolver's injection get the full write-gating ceiling too (closes the
  # disclosure-vs-authorization drift — see security-ceiling-duplication.md).
  defp default_security_ceilings, do: Presets.default_security_ceilings()

  # ── Persistence helpers (used by for_persistence/from_persistence) ─────────

  defp maybe_to_iso8601(%DateTime{} = dt), do: DateTime.to_iso8601(dt)
  defp maybe_to_iso8601(other), do: other

  defp maybe_parse_datetime(nil), do: nil
  defp maybe_parse_datetime(%DateTime{} = dt), do: dt

  defp maybe_parse_datetime(str) when is_binary(str) do
    case DateTime.from_iso8601(str) do
      {:ok, dt, _} -> dt
      _ -> nil
    end
  end

  defp maybe_parse_datetime(_), do: nil

  defp safe_mode(v) when v in [:block, :ask, :allow, :auto], do: v
  defp safe_mode("block"), do: :block
  defp safe_mode("ask"), do: :ask
  defp safe_mode("allow"), do: :allow
  defp safe_mode("auto"), do: :auto
  defp safe_mode(_), do: :ask

  defp safe_to_existing_atom(str) when is_binary(str) do
    String.to_existing_atom(str)
  rescue
    ArgumentError -> nil
  end
end
