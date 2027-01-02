# Workflow public-boundary preparation

This records the public routes selected before the Workflow move. The code
still belongs to `apps/arbor_orchestrator` (L10); this is not a standalone
package or a completed extraction. The sections below state the library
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
  Runs,
  RunHistory,
  Runtime,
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

Move the existing Handler, Compute, Readable, Writeable and Pipeline registries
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

`Events` retains its existing public three names (`dual_emit/1,2`,
`read_run_events/1,2`, `stream_id/1`) but dispatches through the observation port.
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
