# Workflow public-boundary preparation

This records the public routes selected before the Workflow move. Workflow code
still belongs to `apps/arbor_orchestrator` (L10); this is not a standalone
package or a completed extraction. The Registry prerequisite is merged at
`6ff106f21`: five typed registries and their handler contracts now have one
owner in `packages/arbor_registry`. The sections below state the library
dependencies explicitly. Pipeline behavior, stored module identities and
security policy stay the same.

## Historical job reads

The compiled default-dev and optional-Voice test inventories at Main
`18b59b7f3` found Gateway's MCP handler was the sole external production
caller of `JobRegistry`, using only `list_active/0` and `list_recent/0`.
The selected public module is `Arbor.Orchestrator.RunHistory`, with exactly
those **two function names and two arities**. The mutable registry is not
part of this read surface. Its existing `RunLifecycle.LegacyJobAdapter`
remains the internal store boundary; it preserves display entries without
the typed lifecycle conversion used by recovery.

```elixir
active = Arbor.Orchestrator.RunHistory.list_active()
recent = Arbor.Orchestrator.RunHistory.list_recent()
```

Both return the existing legacy entry maps/structs. Active means exactly
`:running`, with the store's existing ordering. Recent means `:completed`
or `:failed`, sorted by `finished_at` descending, with the existing limit
of 20. Abandoned/interrupted records are not recent. Stored map values use
the same reconstruction as before. IDs, progress fields, `DateTime`
timestamps and duration values are unchanged. An unavailable list becomes
`[]`; unavailable individual records are skipped. Exceptions and exits
retain the existing caller handling. These operations do not add storage,
refresh, mutation, validation or recovery behavior.

Gateway still tries `PipelineStatus` first, with its recent limit of 10.
It selects historical fallback only when both current lists are empty or
the existing unavailable/exception/exit path is reached. The historical
read limit remains 20 and Gateway still renders at most 10 recent rows.
The feeds are not merged or deduplicated. The root Orchestrator facade
stays at 32 function names / 42 name-arity pairs.

## Portable Engine dependencies

Checkpoint and RunJournal call the public `Arbor.Persistence.Core` library
surface for their existing store operations and CAS/durability checks. These
are the exact operations the product Persistence facade previously forwarded;
backend arguments, options, record/key shapes and error handling stay the
same. They no longer call the Persistence host facade. Engine's handler-code
observation calls Support's `Arbor.Common.LoadedModuleIdentity.sha256/1`
directly, preserving the loaded/object-code agreement check previously
forwarded by Kernel Runtime's Common facade.

Both libraries are already normal dependencies of Orchestrator. This does
not change the app's dependencies, level, public exports, store configuration,
durability classes, serialized terms or security policy. Other host calls
still need ports or assigned host ownership before the package move; this
does not establish standalone Workflow or a final dependency list.

## Recovery custody

RecoveryCoordinator calls the public `Arbor.Custody` operations for opening,
fetching, replacing and closing its process-owned private state. These are the
same operations Common's compatibility chain previously forwarded. The
credential anchor, schema, validator, private-table ownership, errors and
cleanup order are unchanged. This route does not move resume credentials
into the GenServer state or durable records. Orchestrator declares a normal
Custody dependency directly.
Custody is L0 and starts no custody resources; Orchestrator remains L10.

## Still required before the move

The measured starting modules were Root, Engine, JobRegistry,
PipelineStatus, Session and Session.ToolDisclosure. This slice replaces
the external JobRegistry route with RunHistory; it does not make the
remaining large surfaces final exports. The final explicit Boundary list
must follow the generic engine/product host ownership decision, with
RunHistory following the owner of the historical backend. `exports: :all`
is not acceptable.

Configured producers, raw versus compiled execution, coding composition,
session control/state, disclosure floors and durable identities still need
their selected ownership and public contracts. In particular, replacing
Consensus's `Engine.run/2` with Root's `run/2` would change compilation and
validation behavior. Retain the existing run/checkpoint/manifest identities
and prove old-reader compatibility or obtain the planned drain before the
atomic move. Never adopt Workflow during an active Factory run. The old
Workflow copy branch remains unmergeable as-is.

## Target atomic adoption contract

This is the selected implementation target on the new adoption branch, before
moving source. It is not an implementation or qualification claim. Main's
behavior is authoritative. The frozen sibling is a disposition reference only.

### Public modules and operations

Keep `Arbor.Orchestrator` as the generic facade and preserve existing persisted
Graph, Context, Outcome, lifecycle and checkpoint module atoms. Move its 16
coding/product operations to `Arbor.Orchestrator.Host.Coding` in the host, and
migrate every caller in the same change. The package root retains the 16 generic
names / 24 arities already present, plus `run_graph/2` for the distinct raw Engine
entry contract: **17 names / 25 arities**. The new raw entry must preserve Engine's
current validation/compilation and error ordering; it is trusted-code execution,
like the existing Engine API. It is not an alias for compiled `run/2`.

The proposed root Boundary export list is explicit:

```elixir
exports: [
  ActionCatalog,
  Manifests,
  Budgets,
  Runs,
  RunHistory,
  Runtime,
  Recovery,
  Events,
  EventEmitter,
  Middleware,
  Middleware.Token,
  Engine.Context,
  Engine.Outcome,
  Graph,
  Graph.Node,
  Graph.Edge,
  Handlers.Handler,
  Human.Answer,
  Human.Question,
  Human.Interviewer,
  Human.CallbackInterviewer,
  Human.ConsoleInterviewer,
  Human.QueueInterviewer,
  Validation.Diagnostic
]
```

`ActionCatalog` has `snapshot/0,1`, `fetch/2`, `names/1` (three names / four
arities). `Manifests` exposes exactly `build/3`, `validate/3`, `verify/5`,
`compiled_graph_hash/1`, `handler_binding_index/1`, `verify_action_module/3`
(six/six), the operations measured in current host consumers. Their existing
implementations remain private and singly owned, including the complete nested
closure, graph/code/action binding and validation algorithms. No copied snapshot
or signing implementation is introduced.
`Budgets` exposes only `binding_parameter/1` and `cap/4` (two/two), forwarding
to the singly moved pure DeadlineBudget implementation described below.

`Runs` exposes `list_active/0`, `list_recent/1`, `list_records/0`,
`durability_status/0`, `touch_heartbeat/1` (five/five). The last two read/control
needs come from the status CLI and the measured Heartbeat consumers. This does
not export arbitrary lifecycle mutation. `RunHistory` keeps its two existing
legacy reads. The other 27 PipelineStatus names remain private. Core-internal
resume/claim/finalization code remains with the engine.

`Runtime` has the OTP start pair `child_spec/1`, `start_link/1`, the flat host
assembly operation `child_specs/1`, `validate_config/1`, the pure
`normalize_checkpoint_config/1`, and protected core registration
`register_core_handlers/0,1` (six names / seven arities). Registration retains
the exact caller/custody checks; these entrypoints do not confer authority. No
`exports: :all`, broad Engine export, Registry export or verbose facade aliases
are added. Public data types and handler/interviewer contracts are intentional
consumer interfaces; unused helpers are not exports.

### Runtime ownership and host composition

Use a code-only Workflow application. Starting/stopping the package application
creates/stops no workflow processes. The caller owns the Runtime supervisor or
the flat child specs it installs. Stopping that caller's supervisor must clean
up its workflow resources; stopping the library application alone does not.
Only one default runtime per BEAM is supported initially, matching Main's global
registered names. A second start must refuse without disturbing the first.

The product host keeps its current flat supervisor, process/child IDs, authority
owner path, ordering and failure behavior. It supplies product defaults,
resources, catalogues and effect providers explicitly. `child_specs/1` supports
trusted host insertion points after registry startup, after event-registry
startup, and before recovery; these are startup data, never graph options.
They preserve the RegistryAuthority, SignalsBridge and Session placements in the
existing product tree. The host's Feature preview remains pure and must describe
exactly that assembled tree, including configured store admission distinctions.

A standalone consumer uses `Runtime.child_spec/1` under its own application,
with an explicit owner application/path for protected core registration. Its
internal authority must use the existing supervision/custody admission, with no
permissive registration fallback. No graph/context value supplies startup,
principal, provider or catalogue authority. Startup validates all required
bindings before creating owned resources. Pure data/parser operations need no
product host; effectful operations without their required provider fail closed.
No process, registry, broker, store or grant is created by a pure API call.

### Typed registry ownership

The existing Handler, Compute, Readable, Writeable and Pipeline registries moved
from Kernel Runtime to the existing `arbor_registry` library, with their exact
module, process, table and heir identities and current validation. They are
registry mechanisms, not cognitive orchestration. Move their handler-port
contracts and ScopedContext with the lowest library that uses them. They do not
move into Kernel and are not copied into Workflow. Kernel Runtime already has a
normal Registry dependency, so its four literal startup children keep their
current owner/lifecycle without gaining a Workflow dependency or loading
Persistence into an activation-only peer.

Replace the concrete registries' implicit Common.Config binding with the existing
validated Registry ConfigProvider port. Product configuration explicitly binds
Common.Config and its test-only literal mutation flag. Unbound standalone
registries retain the already approved Registry behavior: unavailable policy,
late timeout lookup and literal-true reset/restore admission. Workflow calls the
Registry library directly and declares it normally. Common's old handler-registry
forwarders are retired only after complete compiled/literal/callback census and
caller migration. Registry's own public API/Boundary and isolation suites remain
required; do not weaken an owner or core-lock guard.

### Remaining host ports and data

The generic package declares normal literal sibling dependencies on Kernel,
Custody, Support, Registry, Persistence, Signals, Capabilities and ActionRuntime
where it calls them. No package depends on an umbrella host or calls a
compile-only dependency. Final dependency levels must be computed after the
manifest change; this target introduces no new governance-band exception.

Use small consumer-owned ports for product observation, distribution/trust-zone
lookup and action-source discovery. Product policy middleware and shell/tool
effects can remain complete host implementations of the existing public
Middleware/Handler behaviours; do not split their safety logic into no-op stubs.
Their configured module catalogues are startup data. The package owns the chain
mechanism and Token, and preserves mandatory-before-optional ordering and the
rule that graph/node skip directives cannot remove mandatory middleware. The
product supplies its exact existing six-member mandatory chain. An absent
mandatory catalogue is a startup error; an intentionally empty explicit
standalone catalogue is data, never inferred from missing configuration.
Sanitizers are shared with Actions and Agent and must not be copied into Workflow.
Product stream prefixes, signal categories, URI resources, aliases, roles, asset
paths and cognitive/action catalogues are host data. A validated config-reader
port preserves the product's current runtime configuration lookups while the
standalone package reads only its own application configuration. Missing required
standalone data/providers refuse startup or the affected operation; exact error
contracts must be documented and regressed, never filled by permissive stubs.

Keep the full cognitive LlmHandler, Session/Heartbeat, model preflight, product
ActionsExecutor, coding/review/eval/CLI and provider fallback delegation in the
host. The fallback delegate has Factory and Agent consumers; do not move it only
to Agent or copy the frozen implementation. Generic compute calls a provider.

### Requirement and evidence register

This extends the existing RL-6 roadmap; it does not replace its acceptance gates.

| ID | Required result / source | Owning check and closure |
| --- | --- | --- |
| W1 | One owner, real move; RL-6/rule 1 | Composed default and optional-Voice module inventory, source deletion and cold package consumer |
| W2 | Preserve Main behavior; roadmap adoption | Retained full suites, exact old/new adaptation review; no simulation-only cognitive replacement |
| W3 | Small explicit public surface; rules 3–4 | Measured compiled/configured/type callers, exact Boundary exports and facade count guard |
| W4 | Contracts follow owner; rule 2 | Owning contract suites and census, no new Kernel grandfather entry |
| W5 | Honest normal deps / ports; rules 5,7 | Strict dev/test builds, forced compilation after moves, hierarchy and compile-only guards |
| W6 | Product vocabulary is host data; rule 6 | Package source guard plus standalone consumer with its own values |
| W7 | Preserve protected registry admission | Existing Registry/Kernel Runtime security and activation-isolation tests; real caller-owned startup/stop |
| W8 | Preserve flat product lifecycle | Exact Feature preview/startup comparison, private-state ownership and rollback; no extra startup effects |
| W9 | Raw and compiled execution remain distinct | Public negative/positive run_graph versus run tests and migrated Consensus consumer |
| W10 | Checkpoint/manifest compatibility | Preserve atoms/envelopes; old-state reader evidence or confirmed drained cutover; no active Factory run |
| W11 | No policy/guard weakening | Security, cancellation, replay, fencing, taint and authority regressions retained; exact reviewed gate deltas only |
| W12 | Independent standalone use | Cold non-agent artifact-processing consumer: bounded input/output, denial, interruption/resume, cancellation and cleanup |
| W13 | Release and source provenance | Package archive/release installation, owning/dependent suites and per-profile M2 results with explicit known blockers |
| W14 | Rollback and integration | Reversible rollback rehearsal, normal hooks, full validation, exact-head Grok before local merge |

`Events` exposes four names / six arities: `dual_emit/1,2`,
`read_run_events/1,2`, `stream_id/1` and `emit_taint_reduced/5`. All dispatch
through the observation port.
The host adapter owns the exact current category/stream naming, durable sink and
read semantics; `EventEmitter` remains generic local PubSub. Unbound optional
emission is a no-op; unbound reads return `{:error, :observation_unavailable}`
and the value-only stream-ID call raises `ArgumentError`. Config-reader absence
uses only the package environment; an invalid configured reader refuses startup.
Action-source absence returns the existing `:action_source_unavailable` error
family. Configured distribution retains current peer checks; unbound requirement
selection returns `{:error, :placement_unavailable}` instead of claiming a match,
and absent zone metadata is nil. Product bindings preserve its current results.
These new standalone choices are recommended reversible defaults, subject to
independent design/source review and regression coverage before landing.

The public runtime/port error details and complete current test dispositions must
be frozen before the atomic candidate lands. No existing passing test, parser,
Boundary or inventory is weakened to accommodate the move. Publication and
remote writes remain outside this local adoption authority.

## Frozen implementation details after design review

These details resolve the pre-implementation review findings; they supersede
ambiguous wording above. They remain Workflow implementation requirements, not
green results. The observation preparation now validates its configured provider
before the existing product child startup. Workflow source has not moved, and
the live Main runtime has not been restarted. The separate Registry prerequisite
is complete; it does not qualify Workflow.

### OTP, config and host identities (F1, F9)

The new OTP application is **`:arbor_workflow`**, with no application callback.
Its env namespace is `:arbor_workflow`. The product remains the existing
**`:arbor_orchestrator`** application and `Arbor.Orchestrator.Application` starter,
with `Arbor.Orchestrator.Supervisor` as the exact named flat supervisor. Existing
operator keys stay under `:arbor_orchestrator`; the host config-reader implements
`fetch(key) :: {:ok, term()} | :error` and reads that namespace on every lookup.
An absent reader is allowed only in explicit standalone mode; product startup
refuses it before creating resources. Invalid configured readers always refuse.

The product starter retains the original sequence: capture journal and raw
checkpoint inputs; refuse malformed/unstartable checkpoints; omit a requested
journal store without exported start_link; start the named flat supervisor;
call Registrar and ignore its returned registration error as Main does; run
warn-only asynchronous host preflight; return the supervisor start result.
Do not silently change any of those failure or ordering rules.

All current product process/table/directory/collection/store names and config
keys remain. In particular, keep `:orchestrator_events`,
`:arbor_pipeline_run_lifecycle`, `:arbor_orchestrator_checkpoints`,
`Arbor.Orchestrator.EventRegistry`, PipelineSupervisor, RunJournal, JobRegistry,
DotCache, SessionRegistry and both Session supervisors. Journal hot state stays
private to the journal; recovery credentials remain in existing Custody seals.
Keep the five Common registry module/process names, their existing table names,
and each generated `Module.concat(registry, Heir)` identity. No serialized
struct module is renamed. Keep checkpoint/manifest versions and authentication;
never accept an old code digest merely because a file move seems equivalent.

Drained cutover means no active Factory task, running pipeline, live resume
claim or recovery custody, and no remaining nonterminal/resumable checkpoint or
journal entry that the new runtime cannot admit. Historical completed records
may remain only with proven unchanged readers. A stopped server alone does not
prove drain. Before landing the atomic move, obtain that state confirmation or
qualify an authenticated old-envelope reader; do not rewrite operator records.

### Pure plan and startup admission (F2)

`Runtime.validate_config/1` performs the existing startup admission, including
module availability checks, before resources. It returns `{:ok, resolved}` or
the existing typed checkpoint error; reader/provider/owner errors are explicit
`{:error, {:invalid_workflow_config, reason}}`. It does not start or stop children.
`Runtime.normalize_checkpoint_config/1` is the exact pure old
`Config.fetch_engine_checkpoints(raw)` normalizer, including nil/empty and name
pinning distinctions. No startup load/check is added to this pure function.

`Runtime.child_specs/1` is pure over a resolved map containing `:inputs` (the
same six keys currently accepted by Feature.children), `:authority`,
`:insertions` and `:render`. `:render` is `:startup` or `:feature`. Inputs contain
raw checkpoint data and already resolved journal/checkpoint admission facts.
The startup plan retains tuples/custom producers admitted by the old starter;
the Feature rendering retains only its two audited store producers and refuses
unsupported previews. A renderer limitation never becomes a startup admission
restriction. Feature preview calls no loader, process observation or provider.

The resulting ordered plan is exactly:

1. requested/admitted journal store;
2. requested/admitted checkpoint store;
3. HandlerRegistry;
4. the library-owned RegistryAuthority, using explicit host or standalone identity data;
5. configured EventLog backend and name;
6. EventRegistry;
7. host SignalsBridge;
8. RunJournal;
9. historical JobRegistry;
10. DotCache;
11. PipelineSupervisor;
12. host SessionRegistry;
13. host Session.Supervisor;
14. host Session.TaskSupervisor;
15. RecoveryCoordinator.

The configured EventLog child remains a generic caller-owned resource between
RegistryAuthority and EventRegistry, even though durable observation routes
through the host adapter. Product insertion data supplies only items 7 and
12–14; authority scope is data for the library-owned item 4. The standalone
plan uses its distinct authority identity at 4 and no host inserts.
The standalone Runtime supervisor uses the same fixed global
`Arbor.Orchestrator.Supervisor` name. OTP named start must reject a second
runtime before child init; no failed start stops a PID belonging to the first.
Flat product starts retain that same named-start refusal. All rollback is
limited to children newly owned by the failed start attempt.

Standalone `Runtime.child_spec/1` receives an explicit `owner_application` and
nonempty `owner_path`, the full child-ID path from that application's root
supervisor to this Runtime child. Its default child ID is
`Arbor.Orchestrator.Runtime`. The library appends its authority child ID.
Product authority admission remains application
`:arbor_orchestrator`, name `Arbor.Orchestrator.Handlers.RegistryAuthority`,
directory `:arbor_orchestrator_handler_registry_authority`, child path containing
that same authority ID directly under the application supervisor. Standalone
uses its own protected directory/path; it never impersonates the product owner.

### Registration, Registry owner and binding (F3–F5)

`Arbor.Orchestrator.Handlers.RegistryAuthority` moves once into Workflow as a
package-private implementation with explicit identity options. It is not copied
into a second standalone implementation. The host supplies its existing name,
directory, application and child path unchanged. Standalone uses the distinct
identity frozen below. The 100 ms reconcile mechanism and caller PID remain.
Core registration keeps the exact 17 generic opcodes and
locks that HandlerRegistry only after its registration. The host registers
`llm` and other concrete backends in the separate Compute/Readable/Writeable/
Pipeline registries, in Main's post-tree Registrar order, then locks each.
Do not conflate these independent locks. LlmHandler is not one of the current
17 core opcode entries. Unknown-handler fallback is explicit host catalogue
data and remains default strict; explicit product opt-out retains its current
LlmHandler behavior. No host module name is embedded in package source.

`arbor_registry` owns these exact modules, moved once with their tests:

- `Arbor.Common.HandlerRegistry`, `ComputeRegistry`, `ReadableRegistry`,
  `WriteableRegistry`, `PipelineResolver`;
- `Arbor.Contracts.Handler.Registry` (already there), `Readable`, `Writeable`,
  `Computable`, `Composable`, `ComputePolicy`, `ScopedContext`.

Each existing public registry root receives an explicit top-level Boundary
with `exports: []`, keeping generated/internal descendants private. The existing
Handler contract root also moves and exports exactly Composable, Computable,
ComputePolicy, Readable, ScopedContext and Writeable, with outgoing checks on.
Registry remains its existing separate public contract boundary. Registry roots
declare RegistryBase, Registry contract and Custody dependencies needed by
generated code; ReadableRegistry also declares the Handler port root.
RegistryBase retains its existing ConfigProvider export. No new Kernel domain
contract or dependency is required by these map-based ports. ComputePolicy
remains a contract; this move does not invent a selection implementation.

Preserve the existing macro's captured provider identity and late callback
lookups. In moved source, the capture is
`Application.compile_env(:arbor_registry, :config_provider, nil)`, supplied only
by product config as `Arbor.Common.Config`. The module is data passed to the
existing validated ConfigProvider port; package source has no Host reference or
live Host import. All five existing compiled registries already have zero live
Common.Config imports despite the old literal macro argument. The moved build
must prove that again. A new runtime override is unnecessary and would change
the existing binding lifetime. Product test admission moves to literal
`config :arbor_registry, expose_test_fixtures: true` in test config only; production
and standalone default false. Registry distribution policy/late deadlines stay
on this port, separate from Workflow placement policy. Validate before resources.

The six split-source assignments are:

- root facade: generic functions in package; coding functions/private closure in
  host Coding facade, with no duplicate implementation;
- Config: generic normalizers/getters in package; product defaults and coding/
  Session settings in Host.Config; the reader preserves legacy lookup behavior;
- Registrar: entire current product implementation stays host; standalone gets
  only generic backend registration and the protected internal authority;
- Events: generic four-operation facade, orchestration and JSON coercion in
  package; Host.Observation owns exact stream/category/sink/read/taint delivery
  through the four observation callbacks below. JsonSafe is not copied or exported;
- Stdlib.Aliases: resolution algorithm in package, product alias table host data;
- CodingRunRecoveryCore: Factory core stays host; its two bounded-close helpers
  move once to a public generic Recovery facet used by both owners. No duplicate
  helpers or delegating aliases remain in the Factory core.

The Recovery facet adds exactly `combine_close_result/2` and
`bounded_close_cause/1` to the explicit Boundary exports. Common handler-registry
forwarders retire only with complete caller migration in this same atomic cut.

### Middleware, sanitizers and observation (F6, F7)

Product startup validates this exact ordered mandatory catalogue before resources:
CapabilityCheck, TaintCheck, Sanitization, SafeInput, CheckpointMiddleware,
SignalEmit. Missing, substituted or reordered data is refused by the host.
The default enabled flag stays true; the existing explicit operator emergency
`mandatory_middleware: false` remains a product config-reader value. Graph or
node skip directives still cannot remove mandatory stages. Only explicit
standalone mode may supply an intentional empty catalogue.

SanitizeHandler retains its mechanism but calls a consumer-owned sanitizer port
with `types/0` and `sanitize_all/4`. Host policy/secret-scan middleware may remain
complete host implementations of the public Middleware contract. The product
binds existing Common.Sanitizers and scan behavior through an adapter. No sanitizer
is copied and Workflow never depends on the Kernel Runtime host. An invalid
configured provider refuses startup; an absent required sanitizer fails that
operation closed. Declaring the host normally would violate the package rule.

Product observation binding is mandatory before startup. The host adapter keeps
exact current `orchestrator:pipeline:unknown` and `orchestrator:pipeline:<id>`
strings, Signals durable emit and Historian read results. Unbound standalone
`dual_emit` checks absence and returns :ok *before* calling stream_id. Unbound
read returns `{:error, :observation_unavailable}`; direct stream_id raises
ArgumentError. Configured product dispatch performs the original operations in
the original order, including local PubSub, durable emission and on_event.
Core keeps normal Signals only for its remaining pure taint calls; the adapter
owns live Signals/Historian delivery. No Historian call remains in package code.

### Remaining port and catalogue contracts (N1–N7)

New consumer-owned port behaviours live under `Arbor.Contracts.Workflow` in
`packages/arbor_workflow/lib/arbor/contracts/workflow/`, with an explicit
top-level contract Boundary exporting ConfigReader, ActionExecutor, Observation,
Distribution, RegistrySnapshot, ReviewedGraphs and Sanitizer. They do not go into Kernel.
ConfigReader is the already selected `fetch/1` contract; Sanitizer is the
already selected `types/0`, `sanitize_all/4` aggregate contract, with the current
`[atom()]`, value, Taint and keyword arguments and current result. It is not a
replacement for the existing per-sanitizer behaviour shared by other libraries.

Provider identities and initial catalogue data are captured with compile_env
under `:arbor_workflow`; the host supplies them in compile configuration. Rebuild
to change them, including test provider identities. This preserves the current
literal module/table lifetimes and native snapshot format. Captured module
atoms are data dispatched through the declared ports, not live Host imports.
The ConfigReader identity is captured too, but its legacy scalar/configuration
values are still fetched late on each call. Standalone without a reader uses
only its own application env for those values. Startup validates configured
module/callback shapes before creating resources. Dispatch also refuses a
missing/invalid required provider; it never substitutes an Arbor host module.
Nil optional providers retain the standalone contracts below. These values are
never taken from graph/node/context attributes.
Pure `child_specs/1` receives already resolved data and calls no provider.

**Middleware names (N1).** The initial optional catalogue is an explicit map.
Arbor supplies exactly these current entries under its Host configuration:

| Name | Existing Host middleware |
| --- | --- |
| `secret_scan` | SecretScan |
| `capability_check` | CapabilityCheck |
| `taint_check` | TaintCheck |
| `sanitization` | Sanitization |
| `safe_input` | SafeInput |
| `checkpoint` | CheckpointMiddleware |
| `signal_emit` | SignalEmit |

The package owns the generic mutable lookup mechanism, preserving the existing
`{Arbor.Orchestrator.Middleware.Chain, :registry}` persistent-term key.
`Chain.register(name, module)` is **arity two**, and keeps Map.put over the
current map with the supplied initial catalogue as fallback. `registry/0`
returns that map; graph/node strings resolve through it with the current split,
trim, empty/unknown-name omission and deduplication rules. No module is inferred
from a string. This remains an internal trusted-code registration API, not a
new external caller-authentication policy. A standalone host supplies an
explicit map, which may be empty. Absent catalogue is a startup error.
The separate mandatory ordered list, default-on flag, emergency override and
skip immunity remain as frozen above; mutating the optional map cannot replace
its six modules. The product map and mandatory list share their Host-owned
module data, not a copied list inside generic Chain.

**Action execution (N2).** Both `Arbor.Actions` and `Arbor.Actions.Catalog` are
public modules of the already adopted `arbor_action_runtime` package. Current
compiled ownership and source agree. Workflow calls their existing public
admission-owner, name lookup, descriptor, dependency and idempotency operations
through its normal ActionRuntime dependency. No new action-admission or
catalogue bridge duplicates those APIs.

The configured `action_executor` is the remaining Host effect provider. The
ActionExecutor contract requires `execute/4`, `resolve_execution_binding/2`,
`execute_bound/5`, `authorization_resource/4`; output_taint_bound/2 and
output_taint/1,2 are optional traits, preserving ExecHandler's current lookup
order and hostile fallback. Arguments, binding maps, text success/failure
results and exception behavior are those of the existing methods. The product
binds its complete `Arbor.Orchestrator.ActionsExecutor`; it is neither moved
nor stubbed. Generic `execute_action/3,4` calls that provider's execute/4.
Standalone unbound execution returns `{:error, :runtime_unconfigured}` before
effects; ExecHandler projects that refusal into its existing failed Outcome
shape. Malformed configured default providers refuse startup.

The configured default module replaces only hardcoded default-executor data.
Native pinning still refuses a different opts executor, keeps binding-key
handling, uses the same generic manifest/hash algorithms, and returns
`:native_execution_binding_refused` on required unavailable admission/binding.
For a graph with no action-execution node, the existing pure no-pin result
remains. ExecHandler's default-versus-injected classification and its
authorization_resource path use the configured **default** identity, not an
injected executor's claim. Custom opts executors retain the existing optional
bound-executor protocol; do not impose the default provider's required set on
them or change replay, signing, capability, approval or output-taint checks.
Its tool/shell delegate modules also become explicit catalogue data implementing
the existing Handler contract. Unknown-target fallback stays the current tool
delegate, and function target stays nil. No Host ToolHandler/ShellHandler alias
is embedded in package source, and no new public facade alias is added.

**Observation (N3, N4).** Observation has four callbacks:

- `stream_id(run_id) :: String.t()`;
- `emit(event_type, json_safe_data, stream_id) :: term()`;
- `read_events(stream_id, keyword_opts) :: {:ok, [Persistence.Event.t()]} | {:error, term()}`;
- `emit_taint_reduced(from_level, to_level, reason, scope, actor_id) :: term()`,
  where scope is `{:node, node_id}` or `:no_node`.

Configured Events.dual_emit keeps this exact order: fetch run_id from opts,
call stream_id, drop timestamp/coerce event through private JsonSafe, call emit,
return :ok. Host emit calls Signals.durable_emit with category :orchestrator,
the supplied event type/data and stream_id option. Read computes stream_id
then calls read_events; Host read calls Historian.read_durable_event_stream.
Host stream_id retains nil -> `orchestrator:pipeline:unknown` and the existing
interpolation/error behavior otherwise. No new input validation changes those
orders. EventEmitter's local specific/all PubSub and on_event sequence remains.
Unbound standalone emit/read/stream_id retain their frozen no-op/error/raise
contracts, with emission returning before stream naming or coercion.

The observation spec additionally has explicit `taint_actor_key`, a string or
nil. Arbor supplies `session.agent_id`; generic Events extracts that value
(or nil) without a product key literal. Host taint emission calls
Signals.durable_emit with category :security, event :taint_reduced and exactly
from_level, to_level, reason, node_id, agent_id fields. The actor selector is
captured Host data as well. It has no pipeline stream
option or new coercion. The Engine helper preserves the current exception-only
rescue to :ok; throws/exits propagate. Missing standalone observation returns
:ok before actor lookup. No taint decision or provenance algorithm changes.
ExtractHandler has a second existing taint emitter with no node_id field. It
uses the same port with `:no_node`, preserving omission rather than adding a nil
field; Engine uses `{:node, node.id}` and retains even an explicit nil value.
Both caller rescues remain exception-only. Generic Events owns dispatch, while
the separate internal Observation module captures and validates provider/actor
data. This separation
keeps compiler constant propagation from introducing a direct Host import.
Events exposes dual_emit/1,2, read_run_events/1,2, stream_id/1 and
emit_taint_reduced/5 (four names / six arities); the binding helper is private
to the future package boundary. A committed BEAM-import regression enforces
that neither generic module imports the Host or concrete sinks.

**Placement and optional registry read (N4).** Distribution requires
`select_node(keyword_opts) :: {:ok, node()} | {:error, term()}`,
`trust_zone_available?() :: boolean()`, and `trust_zone(node()) :: term()`.
The first receives exactly requirements and
strategy as currently passed to Cartographer.Scheduler.select_node/1. The Host
adapter preserves its missing-scheduler local result; generic unbound requirement
selection returns `{:error, :placement_unavailable}`. Core retains explicit-node
reachability and both existing peer checks, before remote execution as well as
after selection. Provider metadata does not authorize a peer.
Host trust_zone_available? preserves the current ClusterKeeper module/export
check. Host trust_zone performs the existing call without normalizing its
result or rescuing it. RecoveryCoordinator keeps its own unavailable and
exception-only rescue to 0. Checkpoint separately keeps its availability gate,
own-zone lookup, per-peer exception-to-false comparison, and outer exception
fallback to the first peer. These two caller fallbacks must not be collapsed
into an adapter-wide rescue to 0, which would change replication selection.
An unbound standalone provider reports availability false; direct zone lookup
is nil. No new timeout, retry, catch-all or local execution fallback is introduced.

RegistrySnapshot has `entries/0 :: {:ok, [tuple()]} | :unavailable` only. Arbor
binds an adapter containing the current optional-running ActionRegistry read,
including its exception/exit handling. Unbound standalone registry snapshot is
:unavailable, allowing the existing ActionRuntime catalogue fallback. Configured
malformed results fail the snapshot closed in the action_source_unavailable
error family. An unavailable registry still unions/falls back exactly as Main
does; it never hides a bad inspectable entry. ActionRuntime's catalogue, runtime
descriptor and execution_dependencies remain their existing public sources.
Missing ActionRuntime catalogue composition retains the existing bounded
action_source_unavailable handling. Explicit snapshot :entries/:modules opts
keep their current validation and bypass discovery. Registrar's register/lock
operations on ActionRegistry stay entirely Host-owned.

**One authority implementation (N5).** The existing implementation module
`Arbor.Orchestrator.Handlers.RegistryAuthority` moves into the package once.
Its start options carry exactly name, directory, application and child_path;
its child ID equals name. These are identity data, never a custody value.
Product values remain the old four values specified above. Standalone uses
name/child ID `Arbor.Orchestrator.Runtime.RegistryAuthority`, protected directory
`:arbor_workflow_handler_registry_authority`, the explicit owner_application,
and `owner_path ++ [Arbor.Orchestrator.Runtime.RegistryAuthority]`.
The directory is a fixed distinct atom because only one default runtime exists;
no atom or directory is created from arbitrary caller strings. Owner application
and full child path remain part of the existing admission tuple. Type admission
is before resources; the supervision proof remains at privileged registration,
not prematurely before the caller's Application start can finish.

The same implementation keeps sensitive process marking, private custody ETS,
protected digest directory, registry monitor, immediate first reconcile and
100 ms retries. GenServer state and durable records never hold the custody value.
Only process/name/directory addresses become parameters. Its code owning OTP app
does not replace the supplied actual runtime owner's application/path.
`Runtime.register_core_handlers/0` uses the configured/default standalone
authority name; `/1` takes an explicit registered atom name. Both retain the
existing whereis refusal and 60,000 ms ensure_registered call, without accepting
a new catalogue or custody from the caller. Registration itself runs inside the
supervised authority with its private value and the same Registry checks.
The product's old private authority_config helper is replaced by Host identity
data and all private callers migrate; no second implementation or delegating
public alias is retained. Standalone hosts own/start any lower backend registries
their selected handlers need; Runtime never starts Kernel Runtime to obtain them.

**Trusted compute identity and budgets (N6, N7).** The full LlmHandler remains
Host-owned. A captured `trusted_compute_delegate` is either nil or an exact
`{slot_string, module}` tuple. Arbor supplies `{"compute:llm", LlmHandler}`.
The Engine keeps its current resolved-ComputeHandler and exact
execution_delegates equality checks using that tuple, including the current
exception/throw/exit refusal to false. Absent standalone identity is always
false, never a nil-equality match. Existing probe-control classification,
context marker projection and auto_status refusal stay unchanged for Arbor.

ComputeHandler's default purpose and legacy fallback map are captured Host
data as well: Arbor supplies default `llm` and the existing llm/routing module
map. Registry lookup still precedes that fallback, and each selected module
still passes the existing run-authorization delegate check before execution.
Standalone hosts may supply their own values. With no default purpose and no
explicit purpose attribute, execution_delegates returns
`{:error, :compute_unconfigured}`; execution becomes the existing binding-failure
Outcome before effects. An explicit malformed attribute keeps its current input
failure; do not silently normalize it. Unknown named purposes keep their error.

`Arbor.Orchestrator.CodingPlan.DeadlineBudget` is a pure generic helper despite
its legacy namespace. Move it once into the package with its owning tests,
preserving its name, attributes and implementation. Its public Budgets facet
has the two exact operations above; the Host compiler migrates its one measured
binding_parameter call to that facet. No broad CodingPlan export is introduced.
The all-or-none timeout binding, default timeout parameter, parameter-name
validation, reserve subtraction, positive-input checks and error atoms remain.
No acquisition limit, retry, timer, cancellation check or benchmark changes.

**Additional host seams from the complete import census.** WaitHumanHandler
keeps its generic question/choice construction, configured interviewer support,
answer normalization, refusal conditions, timeouts, routing and event order in
the package. Its conversation branch calls a captured `conversation_interviewer`
implementing the already public `Human.Interviewer.ask/2`; no new behaviour or
callback signature is invented. Arbor binds a complete Host conversation
interviewer containing the existing GenServer interaction and durable Comms
wait. It receives the Question and current opts (including the opaque source),
builds the same choice spec, uses the same receipt fields and returns the same
Answer. There is no new default selection or automatic consent. The old source
shape checks remain in the generic handler. Its outer rescue/catch and skipped
answer handling remain; unbound standalone conversation asks skip before I/O.
Ordinary standalone interviewer/human_answers paths remain available without
that provider. No Session or Comms module name stays in generic code.

ReviewedGraphs has one callback:
`reviewed_pipeline(id) :: {:ok, %{id: String.t(), source_id: String.t(), path: String.t(), source: binary()}} | {:error, term()}`.
Arbor binds the existing `Arbor.Actions.Host.Review` owner directly, preserving
its exact allowlist, package-local lookup, source_id and source bytes. The Host
composition pins that exact owner; no graph, manifest, catalogue entry, context
or runtime opts may supply a producer/path/source override. The generic builder
uses the same captured provider on build and validation, and retains re-read,
parse/compile/hash, source-id/hash comparisons, recursive authoritative closure,
cycle detection and action/handler/node merging. Never replace authoritative
reconstruction with caller-supplied nested graph bytes or a digest assertion.
Its current unknown-reviewed-pipeline error still maps to unknown_nested_graph;
other source errors retain nested_graph_source_unavailable. With no standalone
provider, a requested nested graph fails as
`{:nested_graph_source_unavailable, id, :reviewed_graph_source_unavailable}`.
Graphs declaring no nested graph do not call it. A standalone host may designate
its own fixed reviewed catalogue owner at compile time; that owner defines its
trusted source, and the same generic validation still applies. The product
allowlist and its existing owner guard remain equally strict. Only lookup is a
port: the manifest and closure algorithms stay singly owned by Workflow.

### Exact external API contracts (F8)

Root generic name/arities are: abandon/1, classify_run_result/1, compile/1,2,
conformance_matrix/0, execute_action/3,4, list_cluster_resumable/0,
list_resumable/0, parse/1, pin_native_execution/2, resume/1,2, run/1,2,
run_as/3,4, run_file/1,2, run_file_as/3,4, validate/1,2, validate_typed/2,
and new run_graph/2. Host.Coding owns cancel_coding_task/2,
capability_uri_prefixes/0, check_coding_readiness/1,2, coding_pipeline_logs_root/0,
coding_repo_roots/0, coding_worktree_roots/0, compile_coding_plan/1,
expected_coding_worktree_path/2, operator_candidate_cancellation_grace_ms/0,
reconcile_coding_resources/0,1, register_coding_uri_prefixes/0, run_coding_task/3,
verify_coding_candidate/2, verify_coding_candidate_for_operator/2,
verify_coding_candidate_for_operator_rpc/5, verify_coding_provenance/3:
16 names / 18 arities, absent from the package.

Runs.list_active/0 preserves statuses running/suspended/degraded, liveness
correction, started_at descending and [] on journal-list error.
Runs.list_recent/1 accepts keyword options (including limit, default 50), retains
completed/failed/abandoned, finished_at descending and the original filtering/
error behavior. Runs.list_records/0 returns `{:ok, records}` or the original
journal error, never an invented empty list. durability_status/0 returns the
original diagnostics map; touch_heartbeat/1 preserves the journal operation,
:ok/error and exit behavior. No extra normalization or recovery mutation.

EventEmitter exports subscribe/0,1, unsubscribe/0,1, emit/1,2,3, exactly its
current defaults, Registry return values and message shapes. Emit dispatches to
the specific pipeline (unless :all), then :all, then synchronous observation,
then on_event, returning :ok. It starts no registry on demand and preserves
failure behavior. Subscriptions belong to the subscribing process.

run_graph/2 is exactly `Engine.run(%Graph{}, keyword_opts)` with no source parse,
transforms or IR compile. A negative integer max_depth returns
`{:error, :max_depth_exceeded}` before optional validation. Validation defaults
false. Otherwise it returns the original `{:ok, run_result}` or error; exceptions
and malformed-input failures retain Engine behavior. Root run/2 keeps its
compile/transform/structural-validation path. Consensus migrates only its raw
Engine route to run_graph/2; its separate run_as route and all credential,
principal, deadline and graph-binding checks remain unchanged.
