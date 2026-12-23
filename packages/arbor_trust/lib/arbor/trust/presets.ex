defmodule Arbor.Trust.Presets do
  @moduledoc """
  Single source of truth for trust presets and the default security ceiling.

  Previously the preset `{baseline, rules}` data lived in `Arbor.Trust.Authority`
  and the security ceiling was defined TWICE (a 2-entry pure fallback in
  `Authority`, a fuller config-backed one in `ProfileResolver`) — which drifted.
  This module owns both; `Authority` and `ProfileResolver` read from here so there
  is one place to change policy data.

  ## P1 (forbid `:auto` baseline)

  Every preset baseline here is `:block` or `:ask` — never `:auto`/`:allow`.
  Reach is granted by explicit per-URI `:auto`/`:allow` RULES, not by a permissive
  baseline (which would invert deny-by-default; see capability-policy-model-review).
  The hard-danger set (`shell`, `governance`, `net`, `trust`, agent-lifecycle,
  `consensus/admin`) stays `:ask` even at full trust, and is also ceiling-enforced.
  """

  @type mode :: :block | :ask | :allow | :auto
  @type rules :: %{optional(String.t()) => mode()}

  @doc """
  Preset `{baseline, rules}` for a named preset.

  Names: `:cautious` (default), `:balanced`, `:hands_off`, `:full_trust`.
  """
  @spec preset_rules(atom()) :: {mode(), rules()}
  def preset_rules(:cautious) do
    {:ask,
     %{
       "arbor://code/read" => :auto,
       "arbor://code/write" => :block,
       "arbor://fs/read" => :auto,
       "arbor://historian/query" => :auto,
       # The historian `security` category (taint traces, grant/denial
       # events) is never self-scoped and is not for the average agent; keep
       # it behind approval even where the historian domain is :auto
       # (longest prefix wins). full_trust is the operator's explicit choice.
       "arbor://historian/query/security" => :ask,
       "arbor://orchestrator" => :auto,
       # An agent's OWN memory is its cognitive loop, not outward reach. The
       # heartbeat's first node (session_memory.background_checks) resolves to
       # arbor://memory/write; without this rule the baseline blocks it and the
       # agent silently never thinks. :balanced/:hands_off/:full_trust already
       # carry this; :cautious omitting it is what made every agent inert
       # (found 2026-08-21).
       "arbor://memory" => :auto,
       # Proactive notify allowed by default (bounded by a rate-limit constraint);
       # the user dials block/ask in their profile.
       "arbor://comms/notify/session" => :allow,
       "arbor://shell" => :block,
       "arbor://shell/exec" => :ask
     }}
  end

  def preset_rules(:balanced) do
    {:ask,
     %{
       "arbor://code/read" => :auto,
       "arbor://code/write" => :ask,
       "arbor://fs/read" => :auto,
       "arbor://fs/write" => :allow,
       "arbor://historian/query" => :auto,
       # The historian `security` category (taint traces, grant/denial
       # events) is never self-scoped and is not for the average agent; keep
       # it behind approval even where the historian domain is :auto
       # (longest prefix wins). full_trust is the operator's explicit choice.
       "arbor://historian/query/security" => :ask,
       "arbor://orchestrator" => :auto,
       "arbor://comms/notify/session" => :allow,
       "arbor://shell" => :ask,
       "arbor://memory" => :auto
     }}
  end

  # P1 rewrite (2026-07-06): baseline was :allow (polarity inversion). Now :ask,
  # with reach as explicit :auto rules and dangerous ops explicit :ask.
  def preset_rules(:hands_off) do
    {:ask,
     %{
       "arbor://code/read" => :auto,
       "arbor://fs/read" => :auto,
       "arbor://fs/list" => :auto,
       "arbor://historian" => :auto,
       # The historian `security` category (taint traces, grant/denial
       # events) is never self-scoped and is not for the average agent; keep
       # it behind approval even where the historian domain is :auto
       # (longest prefix wins). full_trust is the operator's explicit choice.
       "arbor://historian/query/security" => :ask,
       "arbor://memory" => :auto,
       "arbor://orchestrator" => :auto,
       "arbor://status" => :auto,
       "arbor://monitor" => :auto,
       "arbor://signals" => :auto,
       "arbor://ai" => :auto,
       "arbor://comms/notify" => :auto,
       "arbor://comms/send" => :auto,
       # Writes: grant-with-confirm, not silent auto (also ceiling-gated).
       "arbor://code/write" => :allow,
       "arbor://fs/write" => :allow,
       # Hard-danger — always :ask.
       "arbor://shell" => :ask,
       "arbor://governance" => :ask,
       "arbor://net" => :ask,
       "arbor://trust" => :ask,
       "arbor://agent/create" => :ask,
       "arbor://agent/destroy" => :ask,
       "arbor://agent/spawn" => :ask,
       "arbor://sandbox" => :ask,
       "arbor://consensus/admin" => :ask
     }}
  end

  # P1 rewrite (2026-07-06): baseline was :auto (extreme polarity inversion, only 2
  # rules). Now :ask with an enumerated allowlist — full trust is still an allowlist,
  # not "everything". The hard-danger set stays :ask even here.
  def preset_rules(:full_trust) do
    {:ask,
     %{
       "arbor://code" => :auto,
       "arbor://fs" => :auto,
       "arbor://historian" => :auto,
       "arbor://memory" => :auto,
       "arbor://orchestrator" => :auto,
       "arbor://status" => :auto,
       "arbor://monitor" => :auto,
       "arbor://signals" => :auto,
       "arbor://ai" => :auto,
       "arbor://comms" => :auto,
       "arbor://eval" => :auto,
       "arbor://pipeline" => :auto,
       "arbor://persistence" => :auto,
       "arbor://tool" => :auto,
       "arbor://consensus/ask" => :auto,
       # Schema-bounded action-native reads/transforms. Do not grant the
       # broad `arbor://action` root here; future action categories should
       # stay gated until deliberately classified.
       "arbor://action/git/status" => :auto,
       "arbor://action/git/diff" => :auto,
       "arbor://action/git/log" => :auto,
       "arbor://action/mix/test" => :auto,
       "arbor://action/mix/quality" => :auto,
       "arbor://action/tdd" => :auto,
       # Never auto, even at full trust (also ceiling-backed).
       "arbor://shell" => :ask,
       "arbor://governance" => :ask,
       "arbor://net" => :ask,
       "arbor://trust" => :ask,
       "arbor://agent/create" => :ask,
       "arbor://agent/destroy" => :ask,
       "arbor://agent/spawn" => :ask,
       "arbor://consensus/admin" => :ask
     }}
  end

  def preset_rules(_), do: preset_rules(:cautious)

  @doc """
  What a frozen agent goes on doing without a question, besides using its own memory.

  These are the steps of its own turns and heartbeats. If a freeze covered them,
  every message to the agent would wait for several approvals before the model could
  answer, and every heartbeat would ask for more. What the agent then wants to do has
  an address of its own, and that is asked about.
  """
  @spec frozen_exempt_prefixes() :: [String.t()]
  def frozen_exempt_prefixes, do: ["arbor://orchestrator", "arbor://action/session_goals"]

  @doc """
  The default security ceiling generated from capability risk profiles.
  System ceilings clamp a profile to a maximum:
  `most_restrictive([user, ceiling, model])`.
  """
  @spec default_security_ceilings() :: rules()
  def default_security_ceilings do
    Arbor.Trust.CapabilityRiskProfiles.security_ceilings()
  end
end
