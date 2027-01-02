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
