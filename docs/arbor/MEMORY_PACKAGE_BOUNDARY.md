# Memory package boundary: adoption design

**Measured baseline:** Memory Goals `f154bd97f` on 2026-12-22, before the
Lifecycle snapshot route below. This is the source-move design for
`packages/arbor_memory`, not an implemented Boundary declaration.
The existing `apps/arbor_memory` remains the sole owner of these modules until
the consumer routes, host ports, and package move land together. The archived
standalone sibling is a move-list reference; its source and startup behavior
have diverged from Main.

The `index_running?/1` route is now owned by `Arbor.Memory.IndexOps`; Actions
and Memory Lifecycle call it directly, and the root alias is retired. The
KnowledgeOps routes identified below are also adopted. The four agent-global
goal reads now use `Arbor.Memory.Goals`, including the runtime bridges; the
private goal admission and reads remain separate. Other listed target
operations remain an adoption design. Goal progress, metadata, and creation
now use `Arbor.Memory.Goals` directly.

## Measured callers

The raw index/recall and knowledge route has a fresh dev BEAM measurement of
15 external Root import rows across 11 arities (22 / 14 before this route).
`IndexOps` owns raw `index/2,3,4` and `recall/2,3`; `KnowledgeOps` owns
`add_knowledge/2`. The three admitted root wrappers retain their existing
authorization and then call those same implementations directly.
`Goals.add_goal_note/3` now owns the Agent MentalExecutor note route;
Goals has 16 names / 16 arities. `BackgroundChecks` exports only `run/2`,
with its implementation moved once into the private `BackgroundChecks.Core`.
Actions supplies the same history and keeps the same unavailable results.
The old Root, GoalIntentOps and SessionOps aliases for these routes retire.
The Root now exports 23 names / 35 arities; Memory is not yet adopted.

The value surfaces are now closed to the operation lists below:
`WorkingMemory` has eight operation names / ten arities, `SelfKnowledge`
has only `summarize/1`, `ContextWindow` has seven names / eight arities,
and `Summarizer` has only `summarize/2`. Each of the three value modules also
retains its compiler-generated `__struct__/0,1`. Their struct names, fields,
defaults and transport formats stay unchanged. Implementations move once into
internal `Core` modules; those modules are absent from the export list.
Memory's own serializers and mutation helpers follow the implementations,
while production consumers continue through the public value or operation APIs.
The public summary type now describes its existing `model_used` field and
algorithm option. Returned provider errors still select the existing fallback;
raised provider exceptions still propagate. Its fallback fixture now forces
the provider unavailable and restores the binding on exit, without changing
production configuration. The compiled import guard also rejects consumer
calls into the private value implementations.

The prior working-memory storage/update route measured
22 external Root import rows across 14 arities (31 / 16 before that route).
WorkingMemoryOps exports exactly 13 names / 13 arities. The supplemental
compiled runtime-literal audit falls from nine Root references to four;
that scan does not cover every type, persisted identity or constructed name.
The raw route also removes the two Actions bridge Root targets and the last
implicit MentalExecutor Root target. Gateway's unsupported self-knowledge
read remains a separately tracked existing unavailable path.

The `f154bd97f` dev BEAM import table has 232 production caller/function rows
into Memory-owned modules from 61 modules in Actions, Agent, AI, Dashboard,
Gateway, and Orchestrator. Of those rows, 215 target `Arbor.Memory*` modules:
135 call the `Arbor.Memory` root across **69 distinct arities**, and 80 call
named children. Another 17 call the `Goal`, `Intent`, and `Percept` contract
constructors. The root module exports 129 function names and 183 arities, so
exporting it unchanged would leave a facade much larger than its observed
use. Of the 69 imported root arities, 62 still need a named route to reach the
seven-arity root target; the Lifecycle snapshot route below retires one of
them after this measured baseline. Earlier counts in this design and the RL-6
follow-up ledger preceded the December consumer routes.

After the Proposals route, the `c6ac385d3` dev BEAM scan had 96 external
production imports of the Memory root across 54 distinct arities. The
ThinkingOps route moves eight rows across five arities. Its dev BEAM scan has
88 external root-import rows across 49 arities, leaving 42 arities beyond the
seven-arity root target. This current count is separate from the `f154bd97f`
historical baseline above.

After routing Goals reads, the dev BEAM scan has 80 external root-import rows
across 48 arities, leaving 41 beyond the seven-arity root target. The named
`Goals` facade exports 12 functions after these four reads are added.

The subsequent `read_self/2` route moves Dashboard's one compiled root import
to `IdentityOps`; the Agent MentalExecutor's two dynamic `:read_self` calls
also select that facade explicitly. The current dev BEAM scan has 79 external
root-import rows across 47 arities, leaving 40 beyond the seven-arity root
target. The 80-row Goals scan is a historical measurement.

Routing `skill_version_manifest/1` moves Orchestrator SecurityQualification's
one compiled root import to `WorkingMemoryOps`. The root method is retired;
the named method preserves its working-memory read and unavailable result.
The dev BEAM scan now has 78 external root-import rows across 46 arities,
leaving 39 beyond the seven-arity root target. The 79-row scan above is a
historical measurement. This host-level route does not yet resolve the
`SkillLibrary` call before Memory moves to a standalone package.

Routing `fetch_working_memory/1` moves the two compiled external root imports
in Actions and Gateway to `WorkingMemoryOps`; ReflectionProcessor also uses the
named read. The error-bearing read distinguishes absence from a failed read,
which the nil-returning `get_working_memory/1` cannot do. The root and
`SessionOps` aliases retire. The dev BEAM scan now has 76 external root-import
rows across 45 arities, leaving 38 beyond the seven-arity root target. The
78-row scan above is a historical measurement.

Routing `get_working_memory/1` moves the three current compiled external root
imports in Agent and Orchestrator to `WorkingMemoryOps`. Memory's internal
callers and the configured AI host adapter use the same named read. Agent
MentalExecutor selects it explicitly through its existing dynamic bridge,
while keeping that bridge's zero-summary fallback. The raw read still returns
working memory or nil on absence or unreadable storage; it does not gain the
error-bearing fetch result. The root and `SessionOps` aliases retire. The fresh
dev BEAM scan has 73 external root-import rows across 44 arities, leaving 37
beyond the seven-arity root target. The 76-row scan above is historical.

Routing `serialize_working_memory/1` and `deserialize_working_memory/1` moves
the four compiled root imports in Agent Seed and Gateway Memory Router to
`WorkingMemoryOps`. The named facade delegates directly to `WorkingMemory`:
serialization still emits the version-4 JSON-safe map, and deserialization
still accepts legacy records. The root and `SessionOps` aliases retire. Seed's
restore tests also use the named facade to construct legacy payloads.

The exact-head dev BEAM scan after serialization measured 69 external root
imports across 42 arities. Routing Seed's four working-memory provenance
snapshot imports through `WorkingMemoryOps` leaves 65 external root imports
across 38 arities, 31 beyond the seven-arity root target. The named facade
delegates directly to `WorkingMemoryStore`; Seed's snapshot format, agent
binding, validation, taint, restore ordering, and error mapping stay the same.
The root and `SessionOps` provenance aliases retire.

The next exact-head dev BEAM scan starts at 65 external root imports across 38
arities. Routing the Agent progress and metadata calls to `Goals` leaves 63
imports across 36 arities, 29 beyond the seven-arity root target. Agent
MentalExecutor and Actions SessionGoals select `Goals` explicitly through
their existing runtime bridges, preserving their error and unavailable
fallbacks. The root and `GoalIntentOps` mutation aliases retire.

The next fresh dev BEAM scan starts at 63 external root imports across 36
arities. Routing the three compiled Agent `add_goal/2` imports to `Goals`
leaves 60 imports across 35 arities, 28 beyond the seven-arity root target.
Actions SessionGoals and Agent MentalExecutor also select `Goals` explicitly
for creation through their existing runtime bridges. The Actions `:ok`
fallback and MentalExecutor's rescued error for unsupported `add_goal/3`
with options remain. The root and `GoalIntentOps` `add_goal/2` aliases retire.

Routing Executor's `locked_intents/1` and `block_intent/3` calls through
`Intents` leaves 58 external root imports across 33 arities in the fresh dev
BEAM scan, 26 beyond the seven-arity root target. The prior 60-row scan is
historical. The two direct store delegates retain the read/status shape,
validation, terminal-state protection, and unavailable or unknown-commit
errors. Executor's retries and outcome handling remain in the caller.

The remaining observed intent/percept calls now use `Intents`: 17 additional
arities across Agent and Orchestrator, plus all 13 dynamic Actions and
MentalExecutor bridge sites. Executor also closes its intent subscription
through `Intents.unsubscribe/1`, retaining its existing safe cleanup. The
facade has 19 function names and 20 arities, with no unused lower-arity
conveniences. The corresponding root and `GoalIntentOps` aliases retire.
The fresh dev BEAM scan measures 31 external root imports across 16 arities,
down from 58/33: nine arities beyond the seven-arity root target. Fallbacks,
retries, age limits, and stored checkpoint module names are unchanged.

The import audit is a floor. Dynamic calls and non-call references include:

- AI's optional thinking write, token budget, self-knowledge, working-memory,
  and cache-only graph prompt paths. At the measured baseline, AI imported two
  root operations (`get_active_goals/1` and `get_working_memory/1`), reached six
  child modules, and read the `:arbor_memory_graphs` ETS table. The configured
  host bridge now handles those calls and the cache view while preserving
  availability and fallback behavior; AI cannot take a cyclic compile-time
  dependency on Memory.
- Actions' `Module.concat` relationship constructor and formatter, and its
  session bridge's runtime method names. Relationship construction and
  `summarize/1,2` belong on the relationship surface; the old module identity
  can remain internal. The bridge also needs intent pruning with the current
  count/error results.
- Agent MentalExecutor's runtime method dispatch, including a named
  `Goals.add_goal/2` route and an attempted unsupported `Goals.add_goal/3`,
  goal reads, intent updates, and proposal decisions; Gateway's `bridge_call`
  root reads (including an attempted `load_self_knowledge/1`); Agent's
  `ContextWindow` and `WorkingMemory` struct patterns;
  and Actions' `SelfKnowledge` struct pattern. Dashboard also reads two Memory
  ETS tables to discover available agent IDs; Memory must own that view.
- Agent evaluation helpers call `cleanup_for_agent/1` and then delete rows
  directly from six named ETS tables. The Memory-owned tables are
  `:arbor_memory_goals`, `:arbor_working_memory`,
  `:arbor_memory_proposals` (a legacy optional table),
  `:arbor_memory_thinking`, and `:arbor_memory_intents`.
  `:arbor_chat_history` has no identified Memory owner. Keep
  `cleanup_for_agent/1` unchanged and move the evaluators' current
  `{{agent_id, :_}, :_}` match-delete attempts for the five Memory tables
  into `EvalState.clear_for_agent/1`. Agent eval may continue its separate
  chat-history cleanup until that table's owner is identified; it must stop
  deleting Memory tables directly. This route preserves the current deletion
  pattern rather than broadening which data is removed.
- Agent Fitness checks the `:arbor_memory_goals` table before its all-goals
  read. `Views.get_all_goals_if_available/1` keeps that availability gate
  and its empty-list result inside Memory; `Goals.get_all_goals/1` remains
  the general authoritative read.
- Agent lifecycle and seed observe registered Memory process names. Keep those
  names through the move and replace external liveness inspection with an
  owned operation only where its exact predicate is preserved.

The package move must retain `Arbor.Contracts.Memory.Goal`, `Intent`,
`Percept`, and `Types` under `packages/arbor_memory/lib/arbor/contracts/memory/`
with their tests. `Goal`, `Intent`, and `Percept` are externally constructed or
matched; `Types` is package-owned but has no observed external source use.
Keep the `WorkingMemory`, `SelfKnowledge`, `ContextWindow`, `Relationship`, and
`Proposal` module names for values and stored terms even if a value module is
not exported as an API. Archive cursors encode a plain state map, but their
signature binds the storage name, backend module, and options, so those inputs
must also remain compatible.

## Target named surface

After consumer routing, the production `Arbor.Memory` Boundary should use
this named child list, with the root module itself limited to the seven
observed lifecycle and admitted private-conversation arities. These are
**target** modules, not a request to export today's broad implementation
modules wholesale. `Goals` now owns the six Seed snapshot and import routes;
its remaining goal operations still need to move from the root.
`WorkingMemoryOps` now owns its complete thirteen-operation storage, update,
serialization and provenance surface. `Intents` owns the complete observed
intent/percept surface below, including subscription cleanup. `Code` and
`Relationships` still need to be created or split from existing services.
`Proposals` and `ThinkingOps` now route their observed consumers through named facades.
Existing operation modules need their uncalled public functions made internal
or placed behind these narrow APIs.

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
  Ports.AI,
  Ports.LegacyEmbeddingCleanup,
  Ports.LegacyEmbeddings,
  Ports.RelationshipPersistence,
  Ports.VectorPersistence,
  Proposals,
  Relationships,
  SelfKnowledge,
  Summarizer,
  ThinkingOps,
  TokenBudget,
  Views,
  WorkingMemory,
  WorkingMemoryOps
]
```

The `Arbor.Contracts.Memory` namespace is outside that Boundary root. Give it
a named contract boundary for `Goal`, `Intent`, and `Percept`; keep `Types`
private unless a real external type use is found. In addition to the 17
static Agent constructor rows, Actions dynamically invokes `Intent.action/3`
and `Percept.success/2`, `blocked/2`, and `failure/2` through
`SessionMemory.bridge`; keep their results and constructor tests in the move.
There is no `exports: :all`.

The exact operation group assignment for all 117 currently imported root
arities is below. Each group holds at most 17 **static** imported arities;
the root holds seven. Dynamic calls add `consolidate_identity/2` to
`IdentityOps` and `prune_stale_intents/2` to `Intents`, making 17 and 18
observed arities respectively in the initial audit. The interruption route
adds `locked_intents/1`; subscription ownership adds `unsubscribe/1`, making
the complete current Intents surface 20 arities. Before this export list can become
code, move callers to these groups and remove the old root aliases. Keep one
name for each operation, including default-argument arities, with no parallel
long alias.

These required dynamic arities are absent from the 117 static root imports:

| Target group | Dynamic operation or route | Current consumer |
| --- | --- | --- |
| `Goals` | `add_goal_note/3`, `get_goal/2`, `get_goal_tree/2` | Agent MentalExecutor |
| `Intents` | `prune_stale_intents/2` | Actions SessionGoals |
| `Intents` | `unsubscribe/1` | Agent Executor (closes its Memory-owned subscription) |
| `Proposals` | `reject_proposal/3` | Agent MentalExecutor and Actions SessionGoals |
| `Relationships` | `new/2`, `summarize/1,2` | Actions Relationship's constructed-module calls |
| Configured Actions Skill bridge | `load_working_memory/1`, `save_working_memory/2`, `activate_working_memory_skill/2` | Actions Skill's injected `memory_module`; default `Arbor.Actions.SkillMemory` adapter preserves its callback interface |
| `IndexOps` | `recall/2` (the existing default arity) | Actions SessionMemory |
| `IdentityOps` | `consolidate_identity/2` | Actions SessionMemory (routed) |
| `WorkingMemoryOps` | `load_working_memory/1`, `index_notes/2`, `apply_updates/2` | Actions SessionMemory; Gateway MCP also bridges load |
| `BackgroundChecks` | `run/2` via the current `run_background_checks/2` | Actions SessionMemory |

`SessionMemory` now bridges identity consolidation through `IdentityOps`
directly. The root `consolidate_identity/1,2` and `reflection_history/1,2`
delegates are retired. The named implementations keep the same results, and
`SessionMemory.bridge/4` keeps its existing unavailable fallback.

`ContextWindow` already has the seven short operations listed below. Route
all seven verbose root window names in the static list to those methods,
then retire the old names; do not export both. Actions Skill's `Activate`
and `Deactivate` call the configured provider for `load_working_memory/1` and
`save_working_memory/2`; `Activate` also calls
`activate_working_memory_skill/2`. The default `Arbor.Actions.SkillMemory`
adapter delegates these to `WorkingMemoryOps` and `WorkingMemory.activate_skill/2`.
Trusted custom providers retain the same callback interface and selection key.
`ListActive` uses `WorkingMemoryOps.fetch_working_memory/1` directly.
The Root constructor and activation aliases are retired; pure callers use
`WorkingMemory.new/1` and `activate_skill/2`. A host explicitly configured with
the retired `Arbor.Memory` provider must select `Arbor.Actions.SkillMemory` or
its own adapter. Approval, version pins, failed-read refusal and save errors
remain in the existing Skill actions, unchanged.
`BackgroundChecks` now exports only `run/2`. Its former analysis helpers
live in the internal `BackgroundChecks.Core`; the existing deep tests cover
those helpers while public run coverage stays on the facade.
The Gateway's `/summarize` route calls `Summarizer.summarize/2` directly
after authorizing the supplied `agent_id`. It summarizes only the supplied
text and preserves the existing result and fallback; it is not a
context-window operation.
Memory also needs a cache-only graph prompt view for AI and an
available-agent-ID view for Dashboard, grouped under `Views`.
`Views.cached_graph_prompt/2` replaces both AI's direct ETS read and its
`KnowledgeGraph.to_prompt_text/2` call: it reads only the cached graph,
formats it through that existing formatter with AI's explicit `max_nodes: 20`
option, and returns the same nil, empty, or text result. AI still owns the
`## Knowledge` heading and its unavailable fallback. The ID view preserves
Dashboard's absent-table result. `Views.get_all_goals_if_available/1` is
different: it gates availability on the goals projection and then reads the
authoritative GoalStore, returning `[]` when unavailable. These views are new
operations, so they are not counted in the static root table.

MentalExecutor attempts `Goals.add_goal/3` when goal options are present, but
`Goals` exports only `add_goal/2`; its bridge catches the resulting failure.
Treat that as an unresolved existing behavior, not an automatic new export or
a silent repair during the move.
Gateway likewise attempts `load_self_knowledge/1`, while `IdentityOps` exports
`get_self_knowledge/1` instead and the root exports neither. Preserve or
separately repair the current unavailable result; do not add a second read name
by accident.

The eight Actions/Agent `WorkingMemory` value-import rows cover `new/2`,
`deactivate_skill/2`, `list_active_skills/1`, `add_thought/2,3`,
`add_concern/2`, and `add_curiosity/2`. At the measured baseline, AI had two
root-import rows and six child-import rows; the six child routes were
`Thinking.record_thinking/3`, `IdentityConsolidator.get_self_knowledge/1`,
`KnowledgeGraph.to_prompt_text/2`, `SelfKnowledge.summarize/1`,
`TokenBudget.allocate/2`, and `WorkingMemory.to_prompt_text/1`.
`SelfKnowledge` and `WorkingMemory` are named exports for their observed
struct/value use, with their other methods internal. `ContextWindow` likewise
retains its struct and the listed window operations. `Proposal`, `Thinking`, `GoalStore`,
`IntentStore`, `KnowledgeGraph`, supervisors, stores, and registries remain
internal after their external routes move. The configured AI Memory host
bridge now handles those baseline calls. At the package move, place its
adapter in `arbor_memory_host` and preserve callback shapes, availability
checks, section budgets, and prompt fallbacks. Routing AI's root reads to
`Goals` and `WorkingMemoryOps` directly would recreate the AI/Memory cycle.

| AI call at the measured baseline | Package target behind the host bridge |
| --- | --- |
| `Arbor.Memory.get_active_goals/1` | `Goals.get_active_goals/1` |
| `Arbor.Memory.get_working_memory/1` | `WorkingMemoryOps.get_working_memory/1` |
| `Thinking.record_thinking/3` and its server-name liveness check | `ThinkingOps.record_thinking/3` and `thinking_running?/0`; preserve the unavailable result |
| `IdentityConsolidator.get_self_knowledge/1` | `IdentityOps.get_self_knowledge/1`, which already delegates to that owner |
| `KnowledgeGraph.to_prompt_text/2` plus direct graph ETS read | `Views.cached_graph_prompt/2`, with the existing formatter and cache-only result |
| `SelfKnowledge.summarize/1` | `SelfKnowledge.summarize/1` |
| `TokenBudget.allocate/2` | `TokenBudget.allocate/2` |
| `WorkingMemory.to_prompt_text/1` | `WorkingMemory.to_prompt_text/1` |

The current `Arbor.Memory.Host.AIProvider` supplies AI's configured Memory
port. Its thinking callbacks now call `ThinkingOps` while retaining the
separate loaded-module check before the owner liveness check.

The value and view exports need closed function lists too. The target
production surface is `WorkingMemory.new/1,2`, `activate_skill/2`,
`deactivate_skill/2`, `list_active_skills/1`, `add_thought/2,3`,
`add_concern/2`, `add_curiosity/2`, and `to_prompt_text/1`;
`SelfKnowledge.summarize/1` plus its struct identity; and
`Views.cached_graph_prompt/2`, `available_agent_ids/0`, and
`get_all_goals_if_available/1`. The text
summarization surface exposes `Summarizer.summarize/2`; the budget surface
exposes `TokenBudget.model_context_size/1` and `allocate/2`. The window
surface uses its existing short `new/1,2`, `add_entry/3`, `entry_count/1`,
`should_summarize?/1`, `to_prompt_text/1`, `serialize/1`, and
`deserialize/1`. `EvalState` exposes only `clear_for_agent/1` for the current
evaluation cleanup pattern. `BackgroundChecks` now exposes only `run/2`;
callers pass explicit options, including `[]` for the usual checks.
The unlisted arities `Summarizer.summarize/1`,
`WorkingMemory.activate_skill/3`, `add_concern/3`, `add_curiosity/3`,
and `to_prompt_text/2` are now internal. The listed same-name defaults,
including `WorkingMemory.new/1,2` and `ContextWindow.new/1,2`, remain public.
Exporting a module under Boundary exposes every `def` on that module.
These four value/summary modules and BackgroundChecks now have closed
function lists; the other operation modules still need their uncalled
methods made internal before enabling the final package declaration.

## Dependency and host boundary

The current app has normal Kernel, Support, Persistence Core, Persistence
SQL, and LLM dependencies; it also depends on five umbrella hosts/products
and makes live calls through compile-only Signals, Capabilities, Historian,
and Trust dependencies. A package cannot carry the host dependencies or live
compile-only calls. The host must bind services while preserving these
existing product behaviors:

| Current outbound owner | Static live caller/MFA pairs (updated route counts where noted) | Package treatment |
| --- | ---: | --- |
| Persistence Host | 0 after the ordinary legacy embedding port | Use Core/Client for generic event-log, buffered-store, and admission operations where behavior matches; bind the ordinary legacy embedding provider from the host. |
| AI | 0 after the port route | Bind embedding, generation, and egress classification, forwarding taint, sensitivity, agent identity, timeout, and existing fallback/refusal results. |
| Kernel Runtime | 3 | Memory-owned temporal grouping has moved; LazyLoader and Time are Support-owned; bind model catalog and active-skill manifest services. |
| Signals, Capabilities, Historian, Trust | 18 combined | Use configured providers or honest normal package dependencies; retain security, event, provenance, and acknowledgement behavior. |

These are static BEAM imports. `Memory.Bridge` dynamically dispatches eight
additional Signals callbacks. Private Memory's ten admission, attestation,
and verification calls now use its own `Ports.PrivateAuthority` contract.
The product explicitly binds `Arbor.Security`; standalone Memory starts
unbound, and private conversation, goal, and relationship operations fail
closed with their existing unavailable results. Empty private inventories and
direct inventory deletion require the relevant verification callback so an
unbound library cannot claim absence or mutate a private row. A newly signed
goal or relationship snapshot is verified before its CAS, then rechecked
afterwards. The binding moves to the Memory host at the package move; the
ordinary root Memory authorization route is still a separate Capabilities
edge. The Signals bridge needs explicit treatment before the package move.

The twelve Memory-to-AI caller pairs now route through Memory's
`Ports.AI` contract and `AIProvider.resolve/1`. Product config explicitly
binds `Arbor.AI`; without a valid binding, each caller takes its existing
local fallback or fail-closed result. The route freezes a selected provider
for each operation, including Index's background embedding work and both
HybridSearch classifier checks. The current umbrella Memory app still has
its normal AI dependency so startup order stays intact. Moving that binding
and dependency into `apps/arbor_memory_host` belongs to the atomic package
move; it is not done by this preparatory route.

The six strict-vector routes use Memory's `Ports.VectorPersistence` contract.
The product config binds the trusted `Arbor.Persistence` facade. Pure
`VectorRequest` admission runs before provider selection, after Memory's
strict provenance check for mutations. An absent standalone binding returns
`:unsupported` for valid requests; an explicitly invalid binding returns
`:backend_failure`. The selected provider is captured once per operation.
The provider must enforce tenant, scope, receipt, tombstone, collection, and
result checks as a trusted host security boundary; Memory checks receipt
binding, result shape, and collection bounds before decoding. These Memory
checks do not replace the provider's security checks. The two legacy content
cleanup callbacks use Memory's `Ports.LegacyEmbeddingCleanup` contract. The
product binds `Arbor.Persistence`; without a valid standalone binding, both
cleanup calls return `:backend_failure` before Index termination. Deletion
uses one selected provider for durable destruction and the final authoritative
absence check. Eleven relationship routes use Memory's
`Ports.RelationshipPersistence` contract. Product config explicitly binds
`Arbor.Persistence`; a standalone Memory app starts without a provider and
returns `:backend_failure` for operations that reach the port. Existing
mutation admission and private-inventory checks retain their precedence.
Composed operations keep one provider snapshot for their read and write
steps, while the host continues to validate agent scope and list options.
Memory retains map conversion, events, and signals. Ten ordinary legacy
embedding routes use Memory's `Ports.LegacyEmbeddings` contract. Product
config explicitly binds `Arbor.Persistence`; a standalone Memory app starts
without a provider and returns `:backend_failure` for all ten operations,
including validation, count, and statistics. Provider availability precedes
validation on this compatibility route. The host retains the legacy input,
tenant, and durable row checks. Memory rejects malformed success results and
never substitutes zero or empty statistics for an unavailable backend.

The host also keeps the product's `arbor://memory/` authorization/source and
`arbor://bridge/` source namespaces, the `memory.*` subscription topics, the
configured SQL Repo and vector targets, and the fixed durable store and event
log names. Main's `Memory.Application` bootstraps `RuntimeIdentity` even with
`start_children: false`; the archived sibling does not. Preserve Main's
registered supervisor and that bootstrap order. A provider dispatch must
resolve its binding once per call so availability and invocation cannot use
different providers.

The final move makes `packages/arbor_memory` the sole OTP app named
`:arbor_memory`, retires the current umbrella app, and introduces a distinct
`apps/arbor_memory_host` OTP app for product bindings and startup. It must
delete the embedded source in the same change, retain each module name
exactly once in the composed BEAM, move the four contracts and their tests,
and declare literal sibling package paths. Audit the three existing
`Application.ensure_all_started(:arbor_memory)` source sites (two Mix tasks
and `Memory.TestBootstrap`), the Agent eval task's indirect app-start loop,
and tests that start Memory directly; migrate
callers that need the product host boot path. Starting only the package must
not silently replace product host startup. Then update the Memory
package and host in the compile-only guard's
`@hosts` table without adding a known exception. Verify both strict builds,
forced package recompilation, Memory and dependent app suites, repository
guards, contract census, source coupling (currently 107 undeclared references),
the platform and app-env inventories, and a Grok review of the exact head.

## Static root arities to route

The groups below are assignments of **current** `Arbor.Memory` imports, not
additional public aliases. Dynamic paths above need separate route and parity
coverage before the production export list is finalized.

### `Arbor.Memory` (23 current names / 35 arities)

`agent_event_content_absent?/1,2`, `apply_private_relationship_source/3`, `authorize_add_knowledge/3`, `authorize_add_knowledge_with_outcome/3,4`, `authorize_cleanup/2`, `authorize_hybrid_search/3,4`, `authorize_index/3,4,5`, `authorize_init/2,3`, `authorize_read/2,3`, `authorize_recall/3,4`, `authorize_search/3,4`, `authorize_write/3`, `cleanup_for_agent/1`, `delete_agent_event_content/1,2`, `get_private_relationship/1`, `index_private_conversation/4`, `index_private_conversation_source/3`, `init_for_agent/1,2`, `initialized?/1`, `prepare_private_conversation_index/2`, `prepare_private_conversation_source/2`, `recall_private_conversations/2,3`, `when_security_unavailable/0`.

The 24 unused forwarding names (32 arities) are retired. Existing internal
GoalIntentOps, SessionOps and GoalStore implementations stay unchanged and
unexported. Deep fixtures call those same owners directly, preserving all
private admission, deletion/absence, taint/provenance, checkpoint, cancellation,
budget, event and result assertions. The guard pins this complete current
Root surface, rejects retired compiled imports and retains GoalStore reload
and the two observed private-relationship owner calls.

Every retained Root body, guard, default and authorization branch stays the
same. This includes all existing admitted operations and their scope/error
semantics. The GoalStore binding remains needed by reload_for_agent/1.
The public @doc-false when_security_unavailable/0 H6 seam is included in the
current count; its separate internalization still needs equivalent admission
behavior coverage before final package adoption. It is not silently removed
or promoted as a new supported operation. The test-only restore fixture hooks
are excluded from the dev API count.

### `Arbor.Memory.Code` (6 arities)

`delete_code/2`, `find_code_by_purpose/2`, `get_code/2`, `list_code/1`, `list_code/2`,
`store_code/2`.

### `Arbor.Memory.ContextWindow` (7 arities)

`add_context_entry/3`, `context_entry_count/1`, `context_should_summarize?/1`,
`context_to_prompt_text/1`, `deserialize_context_window/1`, `new_context_window/2`,
`serialize_context_window/1`.

### `Arbor.Memory.Goals` (15 current arities)

`add_goal/2`, `export_goal_provenance_snapshot/1`, `get_active_goals/1`,
`get_all_goals/1`, `get_goal/2`, `get_goal_tree/2`,
`goal_provenance_snapshot?/1`, `import_goal_provenance_snapshot/2`, `import_goals/2`,
`private_goal_context/2`, `put_private_goal/3`, `update_goal_metadata/3`,
`update_goal_progress/3`, `validate_goal_import/2`, `validate_goal_provenance_snapshot/2`.

The six Seed snapshot and import routes now call `Goals` directly, and their
Memory root aliases are retired. `Goals` delegates to the same authoritative
`GoalStore` operations, including exact agent-bound provenance validation and
additive restore. The two private Session routes also call `Goals` directly;
their Memory root aliases are retired, while the separate
`get_private_active_goals/1` root route remains for a later slice. The Seed ETF,
goal snapshot, and private goal formats are unchanged. The progress and
metadata mutations now delegate directly to `GoalStore`; Agent's compiled
calls and the Agent and Actions runtime bridges use `Goals`. The old root
and `GoalIntentOps` mutation aliases are retired. `Goals.add_goal/2` now
delegates directly to `GoalStore`, and the old creation aliases are retired.

`Goals.get_active_goals/1`, `get_all_goals/1`, `get_goal/2`, and
`get_goal_tree/2` now delegate directly to `GoalStore`. Agent, Dashboard,
Orchestrator, the AI host adapter, and the Actions and Gateway runtime bridges
use these named reads. The four root and `GoalIntentOps` read aliases are
retired. Bare-list results, lookup errors, Gateway's bridge wrapper, and
MentalExecutor's existing summary fallback are unchanged. These agent-global
reads do not expose private goals.

### `Arbor.Memory.IdentityOps` (17 names / 22 arities)

`add_insight/3,4`, `adjust_preference/3,4`, `consolidate_identity/1,2`,
`deduplicate_self_knowledge/2`, `deserialize_preferences/1`,
`get_preferences/1`, `get_self_knowledge/1`, `inspect_preferences/1`,
`persist_self_knowledge_snapshot/1`, `pin_memory/2,3`, `query_self/2`,
`read_self/2`, `reflect/2,3`, `save_preferences_for_agent/2`,
`serialize_preferences/1`, `serialize_self_knowledge/1`, and `unpin_memory/2`.

This is the closed IdentityOps function list. Its nine unused forwarding names
for rollback, history, accepted changes, periodic/deep reflection, and insight
detection are retired. Those implementations remain on the existing internal
IdentityConsolidator, ReflectionProcessor, and InsightDetector services; they
are not copied into a new module. Security fixtures inspect those same internal
services directly while retaining their denied-write and persistence assertions.
The Root-retirement guard still checks every former Root identity forward, and
the IdentityOps guard now checks its complete export list.

The agent, Actions, Dashboard, and Orchestrator consumers now call
`IdentityOps.get_self_knowledge/1` and `IdentityOps.add_insight/3,4` directly.
The Memory root aliases are retired. `StoreIdentity` keeps the same runtime
bridge arguments and `{:error, :memory_unavailable}` fallback while targeting
`IdentityOps`; its admitted-write result and refused-write error are unchanged.

`query_self/2` now uses `IdentityOps` directly in the Actions ReadSelf call.
The Memory root alias is retired; the underlying self-knowledge query and
its result remain unchanged.

`IdentityOps.read_self/2` aggregates live Memory state and returns
`{:ok, map}`; `query_self/2` reads stored SelfKnowledge alone and returns a
plain map. Dashboard's overview and Agent MentalExecutor use the named live
read. The Memory root and `SessionOps` read aliases are retired, while
`Introspection` keeps its internal aspect and option handling. Unknown aspects
retain the `{:ok, %{error: message}}` result. Dashboard keeps its access gate
and empty-map fallback; Agent keeps its introspection error tags.

`unpin_memory/2` now uses `IdentityOps` directly in the Actions UnpinMemory
call. The Memory root alias is retired; the PreferencesStore mutation and
its result remain unchanged.

`adjust_preference/3`, `pin_memory/2`, and `inspect_preferences/1` now use
`IdentityOps` directly in the Actions and Dashboard consumers. The Memory
root aliases, including their unused optional-argument arities, are retired.
The PreferencesStore operations and returned data remain unchanged.

Agent Seed now uses `IdentityOps` directly for its four preferences capture
and restore calls: `get_preferences/1`, `serialize_preferences/1`,
`deserialize_preferences/1`, and `save_preferences_for_agent/2`. Their Memory
root aliases are retired; the Seed ETF form and restored values remain the
same. The unused `introspect_preferences/1`, `set_context_preference/3`, and
`get_context_preference/2,3` aliases are also retired from both the Memory
root and `IdentityOps`. Their underlying PreferencesStore operations remain
available to Memory's internal code.

Agent MaintenanceServer now calls `IdentityOps.deduplicate_self_knowledge/2`
directly. The Memory root alias is retired. The existing absent-row count,
stronger-trait selection, and best-effort save result remain unchanged.

Agent Lifecycle now calls `IdentityOps.persist_self_knowledge_snapshot/1`
directly after seeding. The Memory root alias is retired; the best-effort
snapshot result and asynchronous-write caveat remain unchanged.

Actions Reflect now calls `IdentityOps.reflect/2` directly. The Memory root
aliases for `reflect/2,3` are retired; the reflection processor and its result
remain unchanged.

### `Arbor.Memory.IndexOps` (4 names / 7 arities)

`index/2,3,4`, `recall/2,3`, `index_running?/1`, and `index_stats/1`.

This is the closed current public surface. The existing implementation moves
once into internal `IndexOps.Core`; it is excluded from the package export
list. Root's unused persistent-embedding, statistics, search and cache aliases
are retired. The admitted index/recall wrappers stay on Root and keep their
existing authorization before calling the same public operations; their later
host-authorization route remains a separate slice.

Actions, Agent Seed and Retrieval keep using public `index_stats/1`.
Retrieval's internal batch operation calls the private Core owner directly;
its raw index/recall/statistics calls keep the public surface. Private
Conversations invokes the same internal execution/reconciliation owner at the
same point after its existing admission, signing and verification sequence.
Its validation, retry count, receipt checks and results are unchanged.

Deep security/backend fixtures inspect the same internal embedding and batch
operations. All tenant, metadata, taint, descriptor, tombstone, provenance,
unavailable-provider and malformed-result assertions remain. The retired
Root statistics route no longer contributes a third provider call: the port
fixture pins the two remaining implementations. The batch guard keeps its
Root prohibition and compiled non-empty scan, pins private ownership and now
also prohibits public IndexOps batch exports. A new guard pins all seven
public arities, direct delegation, the eight retired Root arities and absence
of foreign production imports into Core.

### `Arbor.Memory.Intents` (19 names; 20 routed arities)

`block_intent/3`, `complete_intent/2`, `emit_intent/2`, `emit_percept/2`, `fail_intent/3`,
`get_intent/2`, `lock_intent/2`, `locked_intents/1`, `pending_intentions/1`, `pending_intentions/2`,
`pending_intents_for_goal/2`, `prune_stale_intents/2`, `recent_intents/2`, `recent_percepts/2`, `record_intent/2`,
`record_percept/2`, `subscribe_to_intents/2`, `subscribe_to_percepts/2`,
`unlock_stale_intents/3`, `unsubscribe/1`.

Storage methods delegate directly to the authoritative IntentStore, with
`prune_stale_intents/2` selecting its `prune_stale/2` operation. Emission,
subscription, and cleanup delegate directly to Bridge. Recording and emission
are distinct operations. Subscriptions receive typed `Intent` or `Percept`
values filtered by agent, and callers close their IDs through this facade.
The root and `GoalIntentOps` aliases retire, including unobserved convenience
arities. Existing list fallbacks, tagged errors, retry/age limits, taint,
terminal protection, and unavailable/unknown-commit handling remain intact.
The dynamic bridges keep their exact argument lists, normalization, rescued
errors, and fallback values. This route does not change other callers'
subscription lifetime behavior or declare the final package Boundary yet.

### `Arbor.Memory.KnowledgeOps` (15 arities)

`add_knowledge/2`, `add_knowledge_with_outcome/2`,
`cascade_recall/3`, `consolidate/2`, `export_knowledge_graph/1`, `find_knowledge_by_name/2`,
`import_knowledge_graph/2`, `knowledge_stats/1`, `link_knowledge/4`,
`near_threshold_nodes/1`, `near_threshold_nodes/2`, `run_consolidation/1`,
`run_consolidation/2`, `should_consolidate?/1`, `should_consolidate?/2`.

Actions Remember now always uses the root `authorize_add_knowledge_with_outcome/4`
route after its authenticated context ID check. The root authorization success path
calls `KnowledgeOps.add_knowledge_with_outcome/2`; its unscoped root `/2` alias is
retired. The created/deduplicated result and write authority check are unchanged.

`near_threshold_nodes/2` is the adopted named route for the Actions
introspection and Dashboard knowledge views. Their four calls use
`KnowledgeOps` directly, and the old Memory root arities are retired. Several
other KnowledgeOps operations still have root aliases while callers migrate.

`knowledge_stats/1`, `find_knowledge_by_name/2`, `export_knowledge_graph/1`,
and `should_consolidate?/1` now use `KnowledgeOps` directly in their production
callers. The corresponding Memory root aliases, including its unused
`should_consolidate?/2` alias, are retired; the other root aliases in this
family remain for later consumer migration.

Six knowledge aliases outside the target public surface (`reinforce_knowledge`,
`search_knowledge`, `get_pending_proposals`, `approve_pending`,
`reject_pending`, and `preview_consolidation`) are retired from both the
Memory root and `KnowledgeOps`. Internal graph and consolidation services keep
their existing operations. `authorize_search/4` still checks authority before
searching through the internal graph service. Durable graph operation tags and
their codecs are unchanged.

`link_knowledge/4`, `cascade_recall/3`, and `import_knowledge_graph/2` now use
the named `KnowledgeOps` routes in Actions, Agent Seed, and Memory reflection.
Their root aliases, including unused root `link_knowledge/5` and
`cascade_recall/4`, are retired. The named routes expose only the target
arities; their unused option arities were also retired. The underlying graph
operations and durable `:cascade_recall` tag remain unchanged.

`run_consolidation/1,2` now use `KnowledgeOps` directly in Agent Seed,
Agent maintenance, and Memory reflection. The Memory root delegate is
retired; the background action `:run_consolidation` and durable operation
`:consolidate` remain unchanged.

Basic `consolidate/2` now uses `KnowledgeOps` directly in the Actions
Consolidate action and SessionMemory's dynamic bridge. The Memory root
`consolidate/1,2` aliases and the unused KnowledgeOps `/1` arity are retired.
The underlying basic consolidation operation and durable `:consolidate` tag
and codec remain unchanged.

### `Arbor.Memory.Proposals` (9 arities)

`accept_all_proposals/2`, `accept_proposal/2`, `create_proposal/3`, `defer_proposal/2`,
`get_proposals/1`, `get_proposals/2`, `proposal_stats/1`, `reject_proposal/2`,
`reject_proposal/3`.

Actions, Agent, Dashboard, and Orchestrator now call this named surface for
proposal review. MentalExecutor keeps its distinct unavailable error tags for
list/defer and accept/reject; Actions SessionGoals keeps its `:ok` bridge
fallback and optional rejection reason. The root proposal aliases and redundant
SessionOps delegates are retired. The stored `Arbor.Memory.Proposal` type and
store identity remain unchanged.

### `Arbor.Memory.Relationships` (4 routed generic arities)

`add_moment/4`, `get_relationship_by_name/2`, `list_relationships/2`,
`save_relationship/2`. ReflectionProcessor routes its five generic calls
through this facade. The unused root `get_relationship/2`,
`get_primary_relationship/1`, `add_moment/3`, and `list_relationships/1`
aliases also retire. `Relationships.new/2` and `summarize/1,2` remain the
dynamic value-facing methods described above. The admitted private-pair
operations and relationship deletion/absence methods remain on the root for
their separate migration.

### `Arbor.Memory.SelfKnowledge` (1 current root arity)

`summarize_self_knowledge/1` becomes `SelfKnowledge.summarize/1` after its
three current root callers move; retire the long alias.

### `Arbor.Memory.Summarizer`

The Gateway calls `Summarizer.summarize/2` directly. The obsolete root
`summarize/2,3` and `assess_complexity/1` aliases, and their `SessionOps`
counterparts, are retired; `Summarizer` keeps the implementation.

### `Arbor.Memory.ThinkingOps` (5 arities)

`recent_thinking/1`, `recent_thinking/2`, `record_thinking/2`, `record_thinking/3`,
`thinking_running?/0`.

Agent, Dashboard, and Orchestrator now call this named surface. The AI host
adapter uses it for the optional thinking callbacks. `thinking_running?/0`
preserves the registered-owner check; Claude still checks liveness before its
write. Root and `SessionOps` thinking aliases, including uncalled extraction
aliases, retire. `Thinking` retains the owner process, extraction methods,
durable entry identity, and taint behavior.

### `Arbor.Memory.TokenBudget` (1 current root arity)

`model_context_size/1` moves off the root; it belongs with the model budget
operations, not working-memory state.

### `Arbor.Memory.WorkingMemoryOps` (13 names / 13 arities)

`apply_updates/2`, `deserialize_working_memory/1`,
`export_working_memory_provenance_snapshot/1`, `fetch_working_memory/1`,
`get_working_memory/1`,
`import_working_memory_provenance_snapshot/2`, `index_notes/2`,
`load_working_memory/1`,
`save_working_memory/2`, `serialize_working_memory/1`,
`skill_version_manifest/1`, `validate_working_memory_provenance_snapshot/2`,
`working_memory_provenance_snapshot?/1`.

The four provenance snapshot routes are now owned by this facade and used by
Agent Seed. Storage calls now use this facade across Actions, Agent,
Dashboard and Gateway, including the dynamic belief/MCP bridges. Model-authored
notes and combined updates also use this facade; their old verbose Root
aliases retire. The facade delegates to the same stores/update implementation;
bridge argument lists, fallback values, taint, reports and errors stay exact.
Root and SessionOps load/save aliases retire, including the uncalled public
load/2 option route. Internal Lifecycle and authorized reads retain all options
through WorkingMemoryStore; this does not add a second public load name or
options arity. This slice changes no dependency, level or package owner.
