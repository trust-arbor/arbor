# Arbor Memory

Memory system for the Arbor agent orchestration platform.

## Overview

Arbor Memory provides semantic memory capabilities for AI agents:

- **Index** - ETS-backed vector storage for fast semantic search
- **KnowledgeGraph** - Semantic network with decay and reinforcement
- **Signals** - Transient operational notifications
- **Events** - Permanent history records
- **TokenBudget** - Model-agnostic budget allocation

## Quick Start

```elixir
# Initialize memory for an agent
{:ok, _pid} = Arbor.Memory.init_for_agent("agent_001")

# Index content
{:ok, entry_id} = Arbor.Memory.index("agent_001", "Important fact", %{type: :fact})

# Recall similar content
{:ok, results} = Arbor.Memory.recall("agent_001", "fact query")

# Add to knowledge graph
{:ok, node_id} = Arbor.Memory.add_knowledge("agent_001", %{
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
pending/exception results. It will stay in the product host when the generic Memory
source moves into `packages/`. This preparatory port does not claim that the current
umbrella app already starts independently of its remaining product dependencies.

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
This adapter stays product-side when Memory moves into `packages/`.
