# Arbor Trust

The active `:arbor_trust` OTP application owns the historical `Arbor.Trust.*`
public API and authority processes. Version 0.1.0 preserves the actual Main
policy, URI, profile encoding, grant-owner custody and supervision identities.
The product integration is the separate passive `arbor_trust_host` application.
No frozen sibling implementation or contract/helper copies are used.

## Public boundary

Use `Arbor.Trust` for profile lifecycle, policy admission, approval and graduation
operations. The root retains its 43 operation names and 58 arities. Its named
production Boundary exports are:

```elixir
exports: [
  Authority,
  Contracts.ApprovalEvidenceProvider,
  Contracts.EventLog,
  Contracts.Observation,
  Contracts.ProfileBuffer,
  Contracts.ProfileSync,
  Contracts.RuntimeHost,
  Policy,
  Store
]
```

`Manager`, `Supervisor` and `CapabilityGrantOwner` are implementation owners,
not production call interfaces. Their module names, registered processes,
supervision paths and configuration descriptors remain unchanged; hosts may
still name those identities in their owner bindings. Start Trust through its
application callback or `Arbor.Trust.start_link/1`, and observe or restart the
grant owner through `capability_grant_owner_status/0` and
`restart_capability_grant_owner/0`. Test builds retain those three exports and
`Config` for existing fixtures. Boundary controls compile-time library access;
it does not make modules inaccessible to the BEAM runtime.

`Arbor.Trust.Policy` is the canonical policy-query surface. Callers of the
retired root forwards use these names:

| Retired root query | Canonical query on `Arbor.Trust.Policy` |
|---|---|
| `preset_rules/1` | `preset_rules/1` |
| `effective_mode/2,3` | `effective_mode/2,3` |
| `explain/2,3` | `explain/2,3` |
| `policy_allowed?/2` | `allowed?/2` |
| `confirmation_mode/2,3` | `confirmation_mode/2,3` |
| `egress_mode/2` | `egress_mode/2` |

Arguments, options and return values are unchanged. The Actions worker's
built-in Root provider keeps profile lookup on Root and selects Policy for mode
queries; configured combined providers retain both callbacks. No new provider
configuration or failure-policy default is introduced.

Policy's `frozen?/2` is distinct from the approval-guard-aware
`Arbor.Trust.frozen?/2`; callers must not substitute one for the other.
`Store` remains exported for the existing Scheduler pipeline script. These
remaining owner bypasses still need separate migration; the export list does not
declare that work complete.

Dashboard presentation now lives in
`Arbor.Dashboard.Cores.AgentDetailCore.show_trust_summary/1`. Callers that used
`Arbor.Trust.Authority.show_summary/1` should move that display conversion to
their own host; Trust no longer provides a dashboard-specific summary map.

The API behavior and facade now use one short name for each core operation.
Callers of the retired aliases should use `create_trust_profile/1` instead of
`create_trust_profile_for_principal/1`, `get_trust_profile/1` instead of
`get_trust_profile_for_principal/1`, and `record_trust_event/3` instead of
`record_trust_event_for_principal_with_metadata/3`. Use `freeze_trust/2` and
`unfreeze_trust/1` instead of
`freeze_trust_progression_for_principal_with_reason/2` and
`unfreeze_trust_progression_for_principal/1`. These operations retain their
Manager behavior; the verbose names are no longer exported.

The API behavior no longer advertises
`check_if_trust_frozen_for_principal/1` or
`subscribe_to_trust_events_for_principal/2`. The facade never implemented
either optional callback. Read a profile through `get_trust_profile/1` to
inspect its `frozen` field. The facade has no event subscription method;
consumers that need notifications must supply their own transport.

For an existing profile, `Arbor.Trust.update_existing_policy/3` changes the
baseline and rules in one Store update. Pass `{:replace, rules_map}` to install
the exact rule map, or `{:merge, ordered_rule_pairs}` to retain unrelated rules
and apply each pair in order. A valid update to a missing profile returns
`{:error, :not_found}`. An update with an unknown baseline or mode, or with a rule
prefix that is not a canonical, wildcard-free capability URI, returns
`{:error, :invalid_policy_update}` without a write. Write a rule for a subtree as
its bare prefix (`arbor://fs/read`, not `arbor://fs/read/**`). Store exits remain
exits. Use `ensure_trust_profile/2` when creation is intended; it applies the same
checks.

### Grants under "ask"

`Arbor.Trust.authorize/4` grants a capability when a rule says `:ask`, before it asks
anybody. That grant carries `requires_approval: true`, so the security kernel and
`Arbor.Security.FileGuard` refuse it until a person has approved the use at hand. A
grant from before 2026-12-23 without the mark is revoked at the next synchronization.
An explicit capability of an operator is not marked, and it wins over a marked one.

### Rules about files

A rule about a path, such as `arbor://fs/read/srv/app/secrets`, holds for the file
under every name: a link, a system alias, or other letter case on a volume that
ignores it. The stricter of the rule for the spelled path and the rule for the real
one applies.

Code that comes across more files than the one it was authorized for asks
`Arbor.Trust.permits?/4` about each of them. Code that has to go to `Arbor.Security`
directly, which knows no rules, asks `Arbor.Trust.denied?/3` as well.

Adoption also corrects an inherited JSONFile incompatibility in the grant
producer: the duplicate diagnostic `metadata.granted_at` is now an ISO 8601
string rather than a `DateTime` struct. The formal `Capability.granted_at`
field remains a `DateTime`. For the same instant, the issuer signing payload
is byte-identical; authenticated-record encoding and its strict JSON data
model are unchanged. Existing JSON metadata already reads as strings, so this
producer correction requires no record migration or authority-format change.

## Explicit composition

The manifest takes Kernel, Capabilities, Support and compile-only Persistence
from literal sibling paths in the Arbor checkout. It builds Capabilities
with `env: Mix.env()` and declares `phoenix_pubsub` as an optional runtime
dependency because its configured PubSub integration calls that library.
Consumers that omit the optional dependency keep `pubsub: nil`; the package
does not start a named PubSub server or supply a product server name.
Kernel Runtime, concrete Signals, SQL and product PubSub wiring are host
responsibilities. Run `../../bin/mix deps.get` and `../../bin/mix test` from
`packages/arbor_trust` to use its own lockfile and configuration.

`runtime_host: nil` selects the closed package-owned
`runtime: [start_profile: :full | :activation_only]`. Both profiles retain the
real canonical PolicyHost. Activation omits consumers. A configured RuntimeHost
is authoritative: an unavailable, crashed or malformed provider denies startup
before PolicyHost claims. Product RuntimeHost binds KernelRuntime first and
composes the existing provider gate; it never owns a second Trust tree.

Both start profiles require a nonempty `canonical_domain_owners` map from the
host. Keys are canonical one-segment URI domains and values are owner atoms:

```elixir
config :arbor_trust, canonical_domain_owners: %{"files" => :my_app}
```

Trust validates the map before claiming PolicyHost and freezes it in the
startup policy snapshot. Missing, empty, or malformed data refuses startup;
changing application configuration later does not change the running owner
catalogue. A separately configured `feature_domain_owners` map supplements
canonical ownership but cannot override a canonical domain. The Arbor product
supplies its 32 historical canonical owner pairs and its separate `coding`
feature owner; an independent host supplies the domains it actually owns.

Both start profiles also require explicit, nonempty `passive_profile_specs` in
the host configuration. The map has `:high_risk` and `:low_friction` lists of
profile tuples. Trust validates the complete catalogue and derives the startup
ceiling and PolicyHost profiles from one resolved read:

```elixir
config :arbor_trust,
  passive_profile_specs: %{
    high_risk: [
      {"arbor://files/write", :my_app, :high, :reversible, :local_write,
       :confidential, true, :require_human, true, :cheap}
    ],
    low_friction: [
      {"arbor://files/read", :my_app, :low, :read_only, :read,
       :confidential, true, :auto, true, :cheap, %{rate_limit: 300}}
    ]
  }
```

Each tuple gives URI prefix, owner, blast radius, reversibility, effect class,
data class, argument dependence, default approval, graduation eligibility and
cost class, with an optional final default-constraints map. The product host
supplies its historical 25 high-risk and 11 low-friction tuples. A standalone
consumer supplies only the profiles it needs. Existing
`capability_profile_overrides` still layer over the validated host catalogue.
The direct profile, ceiling and threshold projection helpers re-read the current
host data and overrides on each call; a later change does not mutate the frozen
PolicyHost claim.

Both start profiles require a nonempty `base_capability_templates` list from
the host. Each entry has a canonical capability `resource_uri` and a
`constraints` map. Trust rejects malformed or duplicate entries before
starting children and freezes valid templates in the PolicyHost claim. A
baseline template accepts only the supported constraint keys `time_window`,
`allowed_paths`, `rate_limit`, `requires_approval`, and `taint_policy`; unknown
keys are rejected so a misspelled budget cannot silently disappear:

```elixir
config :arbor_trust,
  base_capability_templates: [
    %{resource_uri: "arbor://files/read/self/*", constraints: %{}},
    %{resource_uri: "arbor://files/share/self", constraints: %{rate_limit: 30}}
  ]
```

Self-scoped URIs expand to the agent ID when granted. The product supplies its
historical four templates and budgets; independent hosts supply their own
grant set. A running host grants and regrants from the frozen claim, so a later
configuration change cannot alter its grants. A retained claim without this
required field is unavailable until a planned VM restart. Direct projection
helpers can read validated current host data when no claim exists.

For a registered URI deliberately outside risk-profile governance, the host
may supply a coverage explanation:

```elixir
config :arbor_trust,
  not_profileable_reasons: %{
    "arbor://files/manual_release" => "Requires the host's separate human gate."
  }
```

This map is optional and defaults to empty. Trust rejects malformed configured
maps, freezes valid explanations in both startup profiles, and applies the most
specific matching URI prefix on segment boundaries. These explanations appear
only in coverage diagnostics; they do not grant or authorize capabilities.

Full enabled startup requires explicit `profile_store`. Missing configuration
fails rather than selecting a product SQL backend. A standalone consumer can
use a valid durable backend without a buffer:

```elixir
config :arbor_trust,
  profile_store: [
    mode: :durable,
    backend: MyApp.ProfileStore,
    backend_opts: [repo: MyApp.Repo],
    collection: "trust_profiles"
  ]
```

The backend implements the existing Persistence Store `get/2`, `put/3`,
`delete/2`, `list/1` callbacks. To supervise an optional buffer, add both
`buffer_provider: MyApp.ProfileBuffer` and `buffered_name: :arbor_trust_profiles`.
The provider implements `Arbor.Trust.Contracts.ProfileBuffer.child_spec/1`
and receives the backend, backend options, collection, name, and
`write_mode: :sync`. The product supplies `Arbor.Persistence.BufferedStore`
explicitly and keeps its historical name and collection. Existing durable
configurations with only `buffered_name` must add `buffer_provider`; Trust
rejects a half-configured buffer rather than silently dropping it.

Trust.Store writes directly to the backend and updates its cache only after
acknowledgement; failed-delete tombstones and serialized profiles are
unchanged. `[mode: :memory]` is an explicit local/test choice and makes no
durable restart claim.

Trust queries read events from the EventStore's ETS cache for the life of
that process. An optional `event_log: {provider, backend, name}` also writes
events to a provider implementing `Arbor.Trust.Contracts.EventLog`. EventStore
does not replay that log when it restarts. The `EventStore.start_link/1` option
takes precedence over `:arbor_trust` application configuration, and `nil`
selects cache-only operation. To use Persistence, choose `Arbor.Persistence.EventLog.Client`
as the provider and start the backend under the configured name. The
activation-only profile starts PolicyHost without starting EventStore.


If a caller previously started the internal EventStore with
`event_log: :trust_log`, replace the bare name with
`event_log: {Arbor.Persistence.EventLog.Client, Arbor.Persistence.EventLog.ETS, :trust_log}`.
Keep the log backend running under `:trust_log`. A bare name or another invalid
target refuses startup with `{:error, :invalid_event_log}`.

`profile_sync_transport: nil` explicitly selects single-node cache ownership.
Configured ProfileSync subscription failure refuses Store startup. Broadcasts
retain the original event types, origin-node data and product `trust:events`
stream. A post-commit broadcast failure is logged and emits
`[:arbor, :trust, :profile_sync, :failed]`; it does not undo or misreport an
acknowledged local write. Product Signals subscriptions belong to the calling
Store PID and are removed by Signals when that owner dies.

The Store attributes an inbound sync signal by the `origin_node` the transport
stamps on the signal envelope, never by the copy a publisher writes into the
payload. It ignores, with a warning and
`[:arbor, :trust, :profile_sync, :ignored]` (metadata `type` and `reason`), a
signal with no stamped origin, a payload that is not a map, or a payload origin
that disagrees with the envelope. Any other signal published on the Store's own
node is ignored silently. A signal from another node is ignored with the same
warning and event when its payload carries no origin or its `agent_id` is not a
non-empty binary. None of these stops the Store. A remote `profile_deleted`
clears a failed-delete tombstone only after a durable read on this node reports
the row missing. Otherwise, and always in memory mode, the tombstone stays and
the same event reports `reason: :deletion_unconfirmed` with the `agent_id` and
`origin_node`. The marker behind the tombstone is held in node memory. While
the node runs, it stays until a later remote deletion is confirmed or this node
commits its own write or delete for that agent. A remote `profile_updated` does
not drop a failed-delete tombstone.

`pubsub: nil` omits product PubSub integration and EventHandler ingestion;
CapabilitySync retains its unavailable-subscription state and retry behavior.
A complete consumer supplies its own explicit Phoenix.PubSub name. The product
retains `Arbor.Core.PubSub`. PubSub and ProfileSync serve different purposes.

CapabilitySync observes profile-created, freeze and unfreeze events without
granting or revoking capabilities. Capability changes use explicit caller-owned
policy synchronization with actual actor authority.

## Freezing an agent

`freeze_trust/2` makes an agent ask. What its rules resolve to as `:allow` or `:auto`
is `:ask` from then on, until a person calls `unfreeze_trust/1`. Neither time nor a
restart lifts a freeze, and the CircuitBreaker does not either. `:block` stays `:block`.

- The CapabilityGrantOwner revokes the capabilities it had minted for unattended use.
  A capability that somebody granted explicitly stays, and `authorize/4` asks about it.
- An approval that was given in advance, in a template or a coding grant, waits as well.
  The person is asked with the reason `:trust_frozen`.
- The agent still thinks, uses its own memory and calls its model. The exact list is in
  `Arbor.Trust.Authority.frozen_mode/3`. Without it nobody could talk to a frozen agent
  about what happened.
- Code that cannot ask has to look at `frozen?/2` and refuse. `Arbor.Security.authorize/4`
  knows capabilities and nothing about a freeze.

Nothing in this package freezes an agent by itself unless the host sends the
CircuitBreaker its events. No Arbor host does that today.

## After outside content

A web page or a message can contain instructions. Before an agent gets one, call
`note_outside_content/1`. If that fails, the agent must not get the content. For 24
hours, `:allow` and `:auto` are `:ask` for an operation that is authorized with
`autonomous: true`, if its `:effect_class` is network egress, process spawn, financial
or identity-mutating. The person sees the reason `:outside_content` and the time.

- `autonomous: true` says that a model chose the operation while nobody watches: in a
  heartbeat, in a stored plan or in a tool loop of a pipeline. The caller has to say so.
- A network effect with an `:egress_tier` of `:on_host` or `:on_premises` is not asked
  about. For an action that only fetches, leave `autonomous` out: an agent that
  researches would have to ask about its second page.
- An approval that was given in advance still counts.

`observation: nil` omits optional diagnostics. Configured observations cannot
change authority decisions or persistence acknowledgement. Policy-enforcer and
approval-guard flags are owned solely by `:arbor_trust`, with their previous
true defaults; product configuration carries its existing explicit values.

## Owning and integration tests

Most owning tests use private test authority state, an explicit memory profile
store and the real public Capabilities test bootstrap. The grant-owner JSONFile
regression uses a fresh non-distributed peer with strict durable Core settings
installed before Core starts. Its provisioner belongs to the genuine Trust
application and calls the real canonical grant owner; no test bootstrap or
fixture-grant API runs inside that peer. Public list/authorization checks are
hot behavior controls; independent durable reopen remains a cold gate.
Owning tests do not load product
configuration or import another package's test sources. Product boot/gate,
repo-source audit and OIDC-backed approval integration assertions are retained
under `apps/arbor_trust_host/test`. `ADOPTION_SOURCE_MAP.json` and
`TEST_DISPOSITIONS.json` bind original files, labels, assertions and destinations.
The two operator Mix tasks retain their names under Commands.

This source adoption does not claim runtime qualification, cold durable SQL,
rollback, Grok review or product M2 release completion. Those gates belong to
independent verification of the complete paired Trust/Historian composition.
