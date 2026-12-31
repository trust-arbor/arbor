# Memory library boundary and adoption readiness

This is the public surface of `packages/arbor_memory`. The adoption moves the
implementation and its contracts out of `apps/arbor_memory`; the product
adapters and integration tests live in `apps/arbor_memory_host`. Module and
stored-value identities remain unchanged. The H6 backend fallback stays private
in the product host adapter.
Root remains **22 names / 34 arities**. Compiler metadata,
struct hooks and test-only restore hooks are excluded from operation counts.

The intended library owns per-agent working memory, knowledge, goals,
intents/percepts, identity knowledge, relationships and their persistence
coordination. Product authorization policy and host-service implementations
remain outside the library. Ordinary storage operations such as
`IndexOps.index` and `WorkingMemoryOps.save_working_memory` are distinct from
Root's `authorize_*` entrypoints. Private conversation/goal/relationship
operations retain their live admission and signed-provenance requirements.

## Named package exports

The measured callers, runtime bridges, value identities and host-port contracts
require this explicit starting declaration. No `exports: :all` is intended.
The package root itself is implicit in Boundary; its exact operations are
listed below. Each exported operation module exposes all its public functions,
so a named module list alone does not close its function surface.

```elixir
exports: [
  BackgroundChecks,
  Code,
  ContextWindow,
  EvalState,
  Goals,
  IdentityOps,
  IndexOps,
  Intents,
  KnowledgeOps,
  Proposals,
  Relationships,
  SelfKnowledge,
  Summarizer,
  ThinkingOps,
  TokenBudget,
  Views,
  WorkingMemory,
  WorkingMemoryOps,
  Ports.AI,
  Ports.DurableProvenance,
  Ports.EgressAuthority,
  Ports.LegacyEmbeddingCleanup,
  Ports.LegacyEmbeddings,
  Ports.ModelCatalogue,
  Ports.PrivateAuthority,
  Ports.RelationshipPersistence,
  Ports.ResourceAuthority,
  Ports.SignalBus,
  Ports.VectorPersistence
]
```

`Ports.PrivateAuthority` is included as a public provider contract: a host
must be able to implement its ten callbacks even though the current Arbor
provider is validated structurally to avoid an upward dependency. `Ports.ResourceAuthority` adds one operation-level callback for ordinary and
private-conversation resource admission. `Ports.ModelCatalogue` owns the two
optional host queries for context sizes and known models. Skill-manifest
composition remains a product-host concern. `Ports.SignalBus` and
`Ports.DurableProvenance` define the host transport and payload-bound provenance
interfaces. Both require explicit callback-complete modules before startup
effects; configuration validation does not probe service readiness.

Give `Arbor.Contracts.Memory` its own named boundary for `Goal`, `Intent` and
`Percept`, with their existing namespace. `Types` remains package-owned and
private unless a real external type use requires it. Contract constructors
include the Actions bridge's dynamic `Intent.action/3` and Percept
success/blocked/failure routes, not only static imports.

## Public operation surfaces

Counts and names below describe current callable APIs, not a suggestion to
restore retired Root aliases. Existing same-name default arities are retained;
there is one name per operation. This list replaces the older chronological
routing counts and verbose ContextWindow aliases.

| Module (under `Arbor.Memory`) | Names / arities | Responsibility |
| --- | ---: | --- |
| `Root` | 22 / 34 | Lifecycle, admitted reads/writes, private conversations and relationships, exact-agent event cleanup. |
| `BackgroundChecks` | 1 / 1 | Run background checks with explicit options. |
| `Code` | 5 / 6 | Store, find, list and delete learned code patterns. |
| `ContextWindow` | 7 / 8 | Build, inspect, serialize and restore context windows. |
| `EvalState` | 1 / 1 | Clear the existing per-agent evaluation state pattern. |
| `Goals` | 16 / 16 | Goal reads/mutations, private-goal context, and agent-bound capture/restore. |
| `IdentityOps` | 17 / 22 | Self-knowledge, preferences, reflection, insights and their capture/restore. |
| `IndexOps` | 4 / 7 | Raw indexing, recall, index statistics and liveness. |
| `Intents` | 19 / 20 | Intent/percept lifecycle, subscriptions, locking and stale-work cleanup. |
| `KnowledgeOps` | 12 / 15 | Knowledge graph writes/reads, links, consolidation and capture/restore. |
| `Proposals` | 7 / 9 | Create, inspect and decide proposals. |
| `Relationships` | 6 / 7 | Construct, summarize, store and find ordinary relationships. |
| `SelfKnowledge` | 1 / 1 | Summarize the self-knowledge value. |
| `Summarizer` | 1 / 1 | Summarize text with the existing provider/fallback behavior. |
| `ThinkingOps` | 3 / 5 | Record/read thinking entries and observe owner liveness. |
| `TokenBudget` | 10 / 11 | Pure token allocation/truncation plus model-derived context lookup. |
| `Views` | 3 / 3 | Owned cache/discovery views, including the availability-gated goal read. |
| `WorkingMemory` | 8 / 10 | Construct and update the working-memory value; render prompt text. |
| `WorkingMemoryOps` | 12 / 12 | Working-memory storage/updates and provenance capture/restore. |

### `Arbor.Memory`

`agent_event_content_absent?/1`, `agent_event_content_absent?/2`,
`apply_private_relationship_source/3`, `authorize_add_knowledge/3`,
`authorize_add_knowledge_with_outcome/3`, `authorize_add_knowledge_with_outcome/4`,
`authorize_cleanup/2`, `authorize_hybrid_search/3`, `authorize_hybrid_search/4`,
`authorize_index/3`, `authorize_index/4`, `authorize_index/5`, `authorize_init/2`,
`authorize_init/3`, `authorize_read/2`, `authorize_read/3`, `authorize_recall/3`,
`authorize_recall/4`, `authorize_search/3`, `authorize_search/4`, `authorize_write/3`,
`cleanup_for_agent/1`, `delete_agent_event_content/1`, `delete_agent_event_content/2`,
`get_private_relationship/1`, `index_private_conversation/4`, `index_private_conversation_source/3`,
`init_for_agent/1`, `init_for_agent/2`, `initialized?/1`, `prepare_private_conversation_index/2`,
`prepare_private_conversation_source/2`, `recall_private_conversations/2`,
`recall_private_conversations/3`.

### `BackgroundChecks`

`run/2`.

### `Code`

`delete_code/2`, `find_code_by_purpose/2`, `get_code/2`, `list_code/1`, `list_code/2`,
`store_code/2`.

### `ContextWindow`

`add_entry/3`, `deserialize/1`, `entry_count/1`, `new/1`, `new/2`, `serialize/1`,
`should_summarize?/1`, `to_prompt_text/1`.

### `EvalState`

`clear_for_agent/1`.

### `Goals`

`add_goal/2`, `add_goal_note/3`, `export_goal_provenance_snapshot/1`, `get_active_goals/1`,
`get_all_goals/1`, `get_goal/2`, `get_goal_tree/2`, `goal_provenance_snapshot?/1`,
`import_goal_provenance_snapshot/2`, `import_goals/2`, `private_goal_context/2`,
`put_private_goal/3`, `update_goal_metadata/3`, `update_goal_progress/3`, `validate_goal_import/2`,
`validate_goal_provenance_snapshot/2`.

### `IdentityOps`

`add_insight/3`, `add_insight/4`, `adjust_preference/3`, `adjust_preference/4`,
`consolidate_identity/1`, `consolidate_identity/2`, `deduplicate_self_knowledge/2`,
`deserialize_preferences/1`, `get_preferences/1`, `get_self_knowledge/1`, `inspect_preferences/1`,
`persist_self_knowledge_snapshot/1`, `pin_memory/2`, `pin_memory/3`, `query_self/2`, `read_self/2`,
`reflect/2`, `reflect/3`, `save_preferences_for_agent/2`, `serialize_preferences/1`,
`serialize_self_knowledge/1`, `unpin_memory/2`.

### `IndexOps`

`index/2`, `index/3`, `index/4`, `index_running?/1`, `index_stats/1`, `recall/2`, `recall/3`.

### `Intents`

`block_intent/3`, `complete_intent/2`, `emit_intent/2`, `emit_percept/2`, `fail_intent/3`,
`get_intent/2`, `lock_intent/2`, `locked_intents/1`, `pending_intentions/1`, `pending_intentions/2`,
`pending_intents_for_goal/2`, `prune_stale_intents/2`, `recent_intents/2`, `recent_percepts/2`,
`record_intent/2`, `record_percept/2`, `subscribe_to_intents/2`, `subscribe_to_percepts/2`,
`unlock_stale_intents/3`, `unsubscribe/1`.

### `KnowledgeOps`

`add_knowledge/2`, `add_knowledge_with_outcome/2`, `cascade_recall/3`, `consolidate/2`,
`export_knowledge_graph/1`, `find_knowledge_by_name/2`, `import_knowledge_graph/2`,
`knowledge_stats/1`, `link_knowledge/4`, `near_threshold_nodes/1`, `near_threshold_nodes/2`,
`run_consolidation/1`, `run_consolidation/2`, `should_consolidate?/1`, `should_consolidate?/2`.

### `Proposals`

`accept_all_proposals/2`, `accept_proposal/2`, `create_proposal/3`, `defer_proposal/2`,
`get_proposals/1`, `get_proposals/2`, `proposal_stats/1`, `reject_proposal/2`, `reject_proposal/3`.

### `Relationships`

`add_moment/4`, `get_relationship_by_name/2`, `list_relationships/2`, `new/2`,
`save_relationship/2`, `summarize/1`, `summarize/2`.

### `SelfKnowledge`

`summarize/1`.

### `Summarizer`

`summarize/2`.

### `ThinkingOps`

`recent_thinking/1`, `recent_thinking/2`, `record_thinking/2`, `record_thinking/3`,
`thinking_running?/0`.

### `TokenBudget`

`allocate/2`, `allocate_for_model/2`, `default_context_size/0`, `estimate_tokens/1`, `fits?/3`,
`known_models/0`, `model_context_size/1`, `resolve/2`, `resolve_for_model/2`, `truncate/2`,
`truncate/3`.

### `Views`

`available_agent_ids/0`, `cached_graph_prompt/2`, `get_all_goals_if_available/1`.

### `WorkingMemory`

`activate_skill/2`, `add_concern/2`, `add_curiosity/2`, `add_thought/2`, `add_thought/3`,
`deactivate_skill/2`, `list_active_skills/1`, `new/1`, `new/2`, `to_prompt_text/1`.

### `WorkingMemoryOps`

`apply_updates/2`, `deserialize_working_memory/1`, `export_working_memory_provenance_snapshot/1`,
`fetch_working_memory/1`, `get_working_memory/1`, `import_working_memory_provenance_snapshot/2`,
`index_notes/2`, `load_working_memory/1`, `save_working_memory/2`, `serialize_working_memory/1`,
`validate_working_memory_provenance_snapshot/2`,
`working_memory_provenance_snapshot?/1`.

`WorkingMemory`, `SelfKnowledge` and `ContextWindow` also retain their
compiler-generated struct constructors and existing fields/defaults. The
`Relationship` and `Proposal` value module identities remain stable even when
not exported as operation APIs. Preserve these and Goal/Intent/Percept names
for seeds, checkpoints and `term_to_binary` values; do not rename them during
the source move. Working-memory serialization retains its version-4 map and
legacy-record reader.

### Read and admission distinctions

- `WorkingMemoryOps.get_working_memory/1` returns a value or nil for absence or
  unreadable storage. `fetch_working_memory/1` distinguishes absence from a
  failed read; do not substitute one for the other. Product qualification uses
  `Arbor.Memory.Host.SkillManifest.get/1`, which reads this public API before
  calling the fixed product SkillLibrary. The generic manifest method is retired.
- `IdentityOps.query_self/2` reads stored self-knowledge and returns a plain
  map. `read_self/2` aggregates live state and returns `{:ok, map}`, including
  its existing unknown-aspect error-map result.
- `Goals` agent-global reads do not expose private goals. Private goals require
  the admitted private routes and verification before/after their existing CAS.
- IndexOps preserves the existing `{:error, :index_not_initialized}` result.
  Query embedding/taint, tenant/descriptor/receipt checks and result shapes stay
  with the existing implementations.
- Root ordinary authorization uses the configured ResourceAuthority port and
  the product's fixed `Arbor.Memory.Host.ResourceAuthority` Security bridge.
  The private unavailable-Security fallback is tested through actual public
  read/write admission in fresh VMs, with Security missing or unhealthy and the
  old strict-mode flag unset/false/true. These tests never stop services in the
  parent or live server; the fallback is not an exported diagnostic operation.
- The two Agent liveness predicates differ: `Arbor.Agent.AgentSeed` observes
  Registry OR IndexSupervisor (rescuing to false), while
  `Arbor.Agent.Lifecycle.init_memory` observes Registry only. Preserve both.
  Gateway's unsupported self-knowledge bridge and MentalExecutor's unsupported
  Goals.add_goal/3 behavior are separately tracked; no alias silently repairs them.

## Provider contracts and current unbound behavior

Providers come only from trusted application configuration, not request/model
arguments. Arbor's current bindings below preserve assembled behavior. These
are operation-level port semantics, not a claim that today's umbrella Mix
project already starts without its product dependencies.

| Contract | Callbacks | Product binding key → provider | Missing/invalid binding |
| --- | ---: | --- | --- |
| `Ports.AI` | 3 | `ai_provider_module` → `Arbor.AI` | Each caller keeps its existing unavailable fallback/refusal. |
| `Ports.EgressAuthority` | 1 | `egress_authority_provider` → `Arbor.Memory.Host.EgressAuthority` | Start unbound; a hybrid search reaching a missing or invalid provider returns `:hybrid_search_unavailable` before dispatch. Each embedding/selector check resolves the binding again. |
| `Ports.PrivateAuthority` | 10 | `private_memory_security` → `Arbor.Security.MemoryAccess` | Private operations fail closed with their existing unavailable errors. |
| `Ports.VectorPersistence` | 6 | `vector_persistence_provider` → `Arbor.Persistence` | Valid unbound requests return the unsupported error; invalid configured providers fail with backend failure. Input/provenance admission keeps precedence. |
| `Ports.LegacyEmbeddingCleanup` | 2 | `legacy_embedding_cleanup_provider` → `Arbor.Persistence` | Both destruction and authoritative absence fail with backend failure, before Index termination. |
| `Ports.LegacyEmbeddings` | 10 | `legacy_embedding_provider` → `Arbor.Persistence` | All ten operations fail with backend failure, including validation/count/stats; provider availability precedes validation on this compatibility route. |
| `Ports.ModelCatalogue` | 2 | `model_catalogue_provider` → `Arbor.Common.ModelProfile` | Start unbound; catalogue-dependent calls raise `ArgumentError` without a valid provider. Pure numeric operations retain their defaults. |
| `Ports.RelationshipPersistence` | 11 | `relationship_provider` → `Arbor.Persistence` | Operations reaching the port fail with backend failure; mutation/private-inventory admission keeps precedence. |
| `Ports.ResourceAuthority` | 1 | `resource_authority_provider` → `Arbor.Memory.Host.ResourceAuthority` | Start unbound; calls reaching this gate fail with the existing security-unavailable reason. Earlier validation/private admission keeps precedence. |
| `Ports.SignalBus` | 14 | `signal_bus_provider` → `Arbor.Memory.Host.SignalBus` | Startup requires an explicit callback-complete module, without probing service readiness. Runtime resolution retains each operation's existing unavailable result. |
| `Ports.DurableProvenance` | 2 | `durable_provenance_provider` → `Arbor.Memory.Host.DurableProvenance` | Startup requires an explicit callback-complete module. Missing, refused or malformed resolution retains canonical invalid-provenance taint; configured callback faults propagate. |

**`Ports.AI`**: `egress_tier_for/2`, `embed/2`, `generate_text/2`.

**`Ports.LegacyEmbeddingCleanup`**: `destroy_legacy_embeddings/2`, `legacy_embeddings_absent?/2`.

**`Ports.LegacyEmbeddings`**: `count_legacy_embeddings/1`, `delete_all_legacy_embeddings/1`, `delete_legacy_embedding/2`, `fetch_legacy_embedding/2`, `legacy_embedding_stats/1`, `search_legacy_embeddings/3`, `store_legacy_embedding/4`, `store_legacy_embedding_batch/2`, `store_legacy_embedding_batch_with_ids/2`, `validate_legacy_embedding/4`.

**`Ports.PrivateAuthority`**: `attest_private_goal_snapshot/2`, `attest_private_memory_record/2`, `attest_private_memory_record_from_source/4`, `attest_private_memory_source/2`, `attest_private_relationship_snapshot/2`, `authorize_private_memory_turn/2`, `verify_private_goal_snapshot/2`, `verify_private_memory_record/2`, `verify_private_memory_source/2`, `verify_private_relationship_snapshot/2`.

**`Ports.RelationshipPersistence`**: `count_relationships/1`, `delete_all_relationships/1`, `delete_relationship/2`, `fetch_primary_relationship/1`, `fetch_relationship/2`, `fetch_relationship_by_name/2`, `list_relationships/2`, `put_relationship/2`, `relationships_absent?/1`, `touch_relationship/2`, `update_relationship/3`.

**`Ports.ResourceAuthority`**: `authorize_operation/4` receives caller, one of `:init`, `:cleanup`, `:read`, `:write`, `:search`, target, and the existing filtered scope options. It returns the existing normalized bridge result. Provider selection is trusted host configuration, not an operation argument.

**`Ports.VectorPersistence`**: `destroy_vector_agent/2`, `execute_vector_operation/3`, `fetch_vector_record/4`, `list_vector_records/2`, `reconcile_vector_operation/3`, `search_vector_records/3`.

AI, PrivateAuthority and VectorPersistence admit the callback needed by the
particular call; they do not currently reject every partial provider at startup.
LegacyEmbeddingCleanup, LegacyEmbeddings and RelationshipPersistence validate
their complete callback sets before dispatch. These different admission rules
remain unchanged; the contract listings do not impose a new startup default.
Bare Root was never a valid RelationshipPersistence provider because it lacks
the full eleven-callback set. Retiring its three old forwards does not revoke a
valid binding. Preserve each operation's existing provider-resolution/capture
points, including deletion plus authoritative absence under the same provider. Private inventories cannot claim authoritative absence or delete a
row without their required verification callback. Providers retain tenant,
scope, receipt, tombstone and durable-row checks; Memory's result-shape and
bounds checks do not replace host authorization.

Hysun selected start-unbound/fail-closed for resource authority on 2026-12-30.
The product explicitly binds the host adapter; generic Memory never discovers
`Arbor.Security` implicitly. This gate also serves private conversations after
their separate admission check. Only recall and knowledge-with-outcome ordinary
calls forward session/task/principal scope; private conversations derive their
session and task from admitted session/turn IDs. The adapter retains the exact
product URIs, execute action, false identity-verification flag, optional legacy
backend methods, health/fallback probes, and pending/exception behavior. Its
Security-host dependency belongs to the passive Memory Host at L8.
ResourceAuthority and AIProvider live under `apps/arbor_memory_host`; the
generic L4 Memory package uses their configured ports.

Hysun selected start-unbound for the model catalogue: catalogue-dependent calls
raise `ArgumentError` without a valid provider, while numeric operations retain
their existing defaults. Arbor explicitly binds its existing ModelProfile.
The provider owns known/unknown-model semantics; Memory does not substitute its
pure 100,000 numeric context default for an unknown-model lookup.

Hysun selected the fixed product skill-manifest composition in
`Arbor.Memory.Host.SkillManifest.get/1`. Migrate the retired generic
`WorkingMemoryOps.skill_version_manifest/1` call to that host API. There is no
configurable manifest producer or compatibility alias. Authoritative-read
precedence, approvals, revocation, builtin pin digests and the six loaded-module
fingerprints remain unchanged. An unreadable record never produces an empty
successful manifest. The qualification schema and digest algorithm are unchanged;
the consumer implementation fingerprint changes naturally and old evidence is
not rewritten or grandfathered.

## Internal ownership and host split

Implementation owners such as `GoalStore`, `GoalIntentOps`, `SessionOps`,
`GraphOps`, private stores and the value/summary/IndexOps `Core` modules stay
internal and have one source owner. Deep fixtures may inspect the same owners;
production consumers use the public surfaces above. `BackgroundChecks`,
value/summary, IdentityOps and IndexOps narrowing moved bodies once or retired
unused forwards; it did not copy authoritative implementations. Retired
Root forwards remain retired, including unused embedding/cache and the 24
unused forwarding names (32 arities).

`Arbor.Memory.Host.AIProvider` lives in the product host, retaining AI's
configured inbound Memory bridge and per-operation unavailable results. Keep
product `arbor://memory`/bridge namespaces, subscription topics, durable target
names, SQL Repo selection and role/approval data in host bindings, not generic
package defaults. Data for durable operations must retain exactly the existing
signed source IDs and stream/descriptor semantics.

The package is **L4**, with normal dependencies on Kernel L0,
Support/Persistence Core L1, Historian L2 and LLM L3. Signals is a test-only,
compile-only dependency. Production Signals, Capabilities, Trust and model
queries use the configured host ports above; skill-manifest composition belongs
to Host.SkillManifest. The passive **L8 Memory Host** declares the product
services its adapters use. SignalBus retains fourteen callbacks covering
transport health, emission, subscriptions, historical reads, interrupts,
durable emission and exact-agent deletion/authoritative absence. Durable
provenance has its separate two-callback port. Do not add live compile-only
calls or guard exceptions.

## Source ownership and remaining qualification

This adoption change implements the physical move. Integration remains subject
to the family gates below.

1. `packages/arbor_memory` is the sole OTP app named `:arbor_memory` and owns
   the Memory application. The passive `apps/arbor_memory_host` contains product
   bindings and integration fixtures. Consumers declare the package compile-only
   and a normal dependency on its Host; `apps/arbor_memory` is removed in the
   same change. The frozen sibling supplies the move-list reference; current
   Main supplies behavior.
2. All four Memory contracts and their existing tests travel with the library,
   retaining names. Sibling paths are literal, exports are named, and host data
   and live host calls use explicit bindings without compile-only exceptions.
3. Source-prefix and provider-module validation precede startup effects.
   `RuntimeIdentity.bootstrap` remains the first stateful Memory start step,
   including with `start_children: false`. Registered names, ETS ownership,
   hydration bound, child order and restore ordering remain unchanged.
4. The compile-only guard maps Memory to its Host and the CLAUDE hierarchy
   records their levels. Force package manifest recompilation after ownership
   changes and preserve existing isolation properties.
5. Complete strict dev/test builds, owning package/dependent app suites, repo
   guards, census, source coupling (current107, must not rise),
   inventory/quality/test.fast, security regressions, per-release M2 boot checks,
   rollback rehearsal and fresh exact-head Grok review before integration.
   Report actual failures and omissions; the source move alone does not clear
   these family gates.

The adopted reference-family follow-ups remain tracked separately. After Memory,
continue bottom-up through ActionRuntime, Scheduler, Workflow, Agent and Factory.
The old Workflow copy and stacked Scheduler branch are not adoption candidates;
Workflow needs checkpoint drain/reader support and no active factory run.
