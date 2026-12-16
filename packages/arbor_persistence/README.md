# Arbor Persistence Core

Standalone storage mechanisms from the authoritative Arbor monorepo. The public
client surfaces are `Arbor.Persistence.Core` for key-value and authorized
operations, `Arbor.Persistence.BufferedStore.Client` for named buffered-store
operations, `Arbor.Persistence.QueryableStore.Client` for structured queries,
and `Arbor.Persistence.EventLog.Client` for event-stream operations.
The Arbor product retains its broader `Arbor.Persistence` facade in the host
application.

The core's runtime dependencies are Kernel, Jason and Telemetry; TypedStruct
and Boundary are compile-time dependencies.
Starting `:arbor_persistence` creates no supervisor, stores, database processes,
or migrations. Callers start the required Agent/ETS stores, BufferedStore,
EventLog or checkpoint resources under their own supervision trees.

Use `Core.put/5`, `Core.get/4`, and `Core.list/3` for key-value storage.
The store name selects the owner, and the backend supplies the implementation.
Use `QueryableStore.Client.query/3,4`, `count/3,4`, and `aggregate/5,6`
for structured queries against a selected backend. Standalone callers of the
former `Core` query methods move to this client with the same arguments and
results. The product host keeps its existing `Arbor.Persistence` methods and
callbacks.
Use `BufferedStore.Client` for authority and hydration status, authoritative
reads, and backend-acknowledged writes on a named BufferedStore. The name is
the first argument. The host keeps its existing `Arbor.Persistence.buffered_store_*`
function names and forwards them to this client.

Use `EventLog.Client` for event construction, append, stream reads, projection,
purge, and reconciliation. The host starts the selected backend and supplies its
name to the client. Agent-initiated event writes and reads use
`Core.authorize_append/6` and `Core.authorize_read_stream/5`, which authorize
before calling the same EventLog client operations.

```elixir
alias Arbor.Persistence.Core
alias Arbor.Persistence.Store.ETS

{:ok, _pid} = ETS.start_link(name: :example_cache)
:ok = Core.put(:example_cache, ETS, "status", :ready, [])
{:ok, :ready} = Core.get(:example_cache, ETS, "status", [])
{:ok, ["status"]} = Core.list(:example_cache, ETS, [])
```

Optional SQL and EventStore packages depend on this core independently. Product
sessions, conversations, notices, vectors, credentials, schema history and backup
scheduling remain host-owned. Backend protocol epochs and persisted data are not
migrated as a side effect of dependency adoption.

## Public modules

The 12 strict Boundary roots are `Core`, `BufferedStore`, `Checkpoint`,
`ContractProviders`, `Contracts`, `Event`, `EventLog`, `Filter`,
`QueryableStore`, `Record`, `Revision`, and `Store` under `Arbor.Persistence`.
Each root is implicitly exported. Their 21 named child exports are:

| Root | Exported children | Use |
| --- | --- | --- |
| `BufferedStore` | `Client` | Validated named reads and acknowledged writes |
| `Checkpoint` | `Store.Agent`, `Store.ETS` | Composed checkpoint backends |
| `Contracts` | `AppendOperation`, `Authorization`, `EventBus`, `Filter`, `Record`, `Revision`, `Store` | Core-owned authorization/event transport and legacy store contract identities retained for compatibility |
| `EventLog` | `Agent`, `ETS`, `BoundedWorker`, `Client`, `EventRecords`, `Snapshots` | Event-stream client, backends, snapshot controls and adapter support |
| `QueryableStore` | `Agent`, `Client`, `ETS` | Structured query client and in-process backends |
| `Store` | `Agent`, `ETS` | Key-value in-process backends |

`Core` exposes 15 function names and 27 arities; `BufferedStore.Client` exposes
10 names and 10 arities; `QueryableStore.Client` exposes 3 names and 6 arities;
`EventLog.Client` exposes 22 names and 41 arities.
The buffered-store methods formerly on `Core` keep their argument order on
`BufferedStore.Client` and drop the `buffered_store_` prefix. Existing callers
of `Core` event operations move to `EventLog.Client` with the same function
names and arguments. Event and Record module identities stay unchanged,
including for persisted terms. The product
host's own facade and callback names remain unchanged. `ContractProviders`
and `Revision` are backend contract-binding support. `Contracts.EventBus` owns
the optional event-bus callback contract and its best-effort provider dispatch
(`available?/0`, `emit/3,4`, and `subscribe/2`). The former
`Arbor.Persistence.Events` module has been removed; callers use
`Arbor.Persistence.Contracts.EventBus`. `EventLog.BoundedWorker` and
`EventLog.EventRecords` are used by the SQL and EventStore adapters. These are explicit adapter interfaces,
not substitutes for the client facade. `Core.Authorization` and
`EventLog.ProjectionCore` are private implementation modules.

Use `{EventLog.Snapshots, opts}` or `EventLog.Snapshots.child_spec(opts)` to add
an ETS snapshot worker to a supervisor, and `EventLog.Snapshots.take/0,1` to
request a snapshot. The child specification still starts
`EventLog.Snapshotter` with the supplied options; its worker module, child ID
and default registered name remain unchanged. `Snapshotter` is an
implementation module rather than a public Boundary export.

Boundary restricts module imports, not individual functions on an exported
module. Existing direct consumer calls into `BufferedStore` and the adapter
interfaces remain tracked for migration; their presence does not expand the
intended client entry points beyond `Core`, `BufferedStore.Client` and
`QueryableStore.Client` and `EventLog.Client`.

## Contracts and composition

Standalone defaults are `Arbor.Contracts.Persistence.Record`, `Filter`,
`Revision` and `AppendOperation` from Kernel; active backends implement Kernel's
`Arbor.Contracts.Persistence.Store` behaviour. The older
`Arbor.Persistence.Contracts.*` modules remain available for decoding old terms
but are not selected by default. A host may select its complete
Record/Revision/Filter/AppendOperation provider set with the single trusted
`:contract_modules` map. Partial or malformed sets are rejected. Record structs
are never broadly coerced, and Store owners pin their contract identities before
allocating storage. Client operations resolve the same owner and binding; changing
application config does not change a live store's generation/CAS interpretation.

`:authorization_provider` must implement `authorize/4`. Missing, malformed,
raising, throwing or exiting providers fail closed. Pending approval is returned
unchanged and never performs a storage effect. `:event_bus` optionally provides
`emit/4` and `subscribe/2` for best-effort observability/invalidation transport.
Supplying a provider does not itself prove cross-node delivery or coherence.

Use the package's own tests and an independent cold consumer/release to verify
its dependency closure. Arbor's broader product release gates are separate.
