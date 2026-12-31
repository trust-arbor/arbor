# Arbor Memory

Memory system for the Arbor agent orchestration platform.

## Signal source identities

Every host supplies `:arbor_memory, :signal_source_prefixes` as a map with exactly
`:memory` and `:bridge`. Both prefixes must be nonempty UTF-8 binaries without
NUL. Memory appends the existing agent ID without URI normalization. Missing or
invalid data returns `{:error, :invalid_signal_source_prefixes}` at startup,
before Memory creates its runtime identity, ETS tables or supervisor.

Arbor explicitly supplies its existing `arbor://memory/` and `arbor://bridge/`
prefixes. Other hosts choose their own. Operation options cannot override them.
Invalid post-start data raises `ArgumentError` before an affected dispatch or
query; interrupt dispatch and its two observations share one validated snapshot.

## Required signal and provenance providers

Before starting Memory, configure `signal_bus_provider` and
`durable_provenance_provider` with modules implementing `Ports.SignalBus` and
`Ports.DurableProvenance`. Every callback must be exported. Missing or partial
bindings return `:invalid_signal_bus_provider` or
`:invalid_durable_provenance_provider` before runtime identity, ETS or supervisor
creation. Startup checks the interface; running services may remain unavailable.
Each operation resolves its current trusted binding again.

```elixir
config :arbor_memory,
  signal_source_prefixes: %{memory: "memory:", bridge: "bridge:"},
  signal_bus_provider: MyHost.SignalBus,
  durable_provenance_provider: MyHost.DurableProvenance
```

The bus contract covers transport, historical reads, interrupts and exact-agent
content cleanup. The provenance contract binds the exact payload and resolves
stored provenance conservatively. A removed binding, producer refusal or malformed
resolution uses the existing hostile, restricted invalid-provenance value; reads
preserve their payload and never rewrite the stored record. Arbor's host adapters
forward to its existing producers, retaining their validation, deletion/absence
safeguards and outcomes.
Memory's production dependencies do not start Signals; the product host retains
its admitted, single-owner startup. Standalone tests bind explicit test adapters.

## Overview

Arbor Memory provides semantic memory capabilities for AI agents:

- **Index** - ETS-backed vector storage for fast semantic search
- **KnowledgeGraph** - Semantic network with decay and reinforcement
- **Signals** - Transient operational notifications
- **Events** - Permanent history records
- **TokenBudget** - Model-agnostic budget allocation

## Use from Arbor's configured host

```elixir
# Initialize memory for an agent
{:ok, _pid} = Arbor.Memory.init_for_agent("agent_001")

# Index content
{:ok, entry_id} = Arbor.Memory.IndexOps.index("agent_001", "Important fact", %{type: :fact})

# Recall similar content
{:ok, results} = Arbor.Memory.IndexOps.recall("agent_001", "fact query")

# Add to knowledge graph
{:ok, node_id} = Arbor.Memory.KnowledgeOps.add_knowledge("agent_001", %{
  type: :fact,
  content: "The sky is blue"
})

# Cleanup when done
:ok = Arbor.Memory.cleanup_for_agent("agent_001")
```

## Phase 1 Features

This is Phase 1 (Foundation) of the memory system:

- [x] Vector index with cosine similarity search
- [x] Per-agent isolation via Registry
- [x] Knowledge graph with nodes and edges
- [x] Relevance decay and reinforcement
- [x] Pending queues for proposal mechanism
- [x] Signal emissions for memory events
- [x] Event logging with dual-emit pattern
- [x] Token budget management

See `.arbor/roadmap/2-planned/memory-system/phase-1-foundation.md` for the full specification.


## Host resource authority

Ordinary authorized operations and private-conversation resource checks use the
Memory-owned `Ports.ResourceAuthority` contract. The trusted host configures one
`resource_authority_provider` implementing `authorize_operation/4`; operation
arguments cannot select a provider. Memory may start unbound, and calls reaching
this gate then fail with `:security_unavailable`. Raw storage APIs and the separate
private-admission/provenance port keep their existing contracts.

Arbor binds `Arbor.Memory.Host.ResourceAuthority` explicitly. That product adapter
owns resource URIs, the execute action and legacy Security compatibility, including
optional self-scoped/health callbacks, scope filtering, identity flags and existing
pending/exception results. It lives in `apps/arbor_memory_host`; the generic Memory
package starts independently with explicit signal source and provider bindings.

## Host egress authority

Hybrid embedding and selector dispatch use `Ports.EgressAuthority`. The trusted
host sets `egress_authority_provider` to a module implementing
`authorize_egress(caller, route, taint)`. Memory may start unbound; a search reaching
a missing or invalid provider returns `:hybrid_search_unavailable` before dispatch.
Each dispatch resolves the binding again, and only `:allow` admits the request.
Earlier validation, empty paths, resource reauthorization and result checks keep
their existing behavior.

Arbor explicitly binds `Arbor.Memory.Host.EgressAuthority`, which passes the caller,
local tier, route and aggregate taint unchanged through its existing Trust policy.
This adapter lives in `apps/arbor_memory_host`.
