# ActionRuntime adoption boundary

Design in progress on the canonical monorepo sources. No physical ActionRuntime adoption or final export approval is claimed by this document yet. The frozen sibling is a move-list reference; its private utility copies will not be adopted.

## Measured starting surface

At Main `1ddbffdb8`, the Actions root has 91 public names/105 arities. The composed import tables identify 26 Actions-owned modules with outside runtime callers; compiler manifests identify 100 outside targets. The initial generic public roots are `Arbor.Actions` and `Arbor.Actions.Taint`. Most other targets are concrete product effects or Coding/Factory contracts, not automatic generic exports. Each must receive an explicit owner disposition before source movement.

The execution entry's corrected, path-insensitive static graph reaches 139 local functions, 38 first-party MFAs and 19 unresolved dynamic sites. Dynamic providers, code fingerprints and durable identities remain separate audit work. Static reachability alone does not establish the full dependency closure.

The final generic surface must separate execution, catalog queries, binding metadata and observations into named operations, keep each facade small, and retire obsolete aliases rather than retain forwarding APIs. Required authority, audit, taint, source-scope and native notice admission must not become optional observation hooks. Product action names, URI maps and topics are host data.

## Passive code-identity prerequisite

Before this slice, Main `1ddbffdb8` assigns `Arbor.Common.LoadedModuleIdentity` to Kernel Runtime. Its three direct compiled consumers are `Arbor.Actions`, `Arbor.Common`, and `Arbor.Orchestrator.CodingPlan.ExecutionManifest`. All three owners already declare a normal Support dependency.

The candidate moves the one implementation to `packages/arbor_support/lib/arbor/common/loaded_module_identity.ex`. Its public surface is exactly `sha256/1`; the independent strict Boundary root has `deps: []` and `exports: []`. Support stays L1 with its existing normal Kernel dependency and OTP crypto application. There is no new dependency, host callback, process or product default.

Preserve the module name, returned SHA-256 bytes and error vocabulary. Preserve the before/after loaded-module MD5 comparison against retrievable object bytes. Keep the existing Common convenience operation for its current callers; introduce no new alias. The source move must delete the Kernel Runtime file and leave one source and composed BEAM owner. Because build source metadata can affect BEAM identities, this is a deployment/restart boundary for active fingerprinted work, not a promise that old execution manifests keep matching a rebuilt module.

Shared Registry is already a separate passive L1 library with normal Custody dependency. Keep the six product instances in Kernel Runtime; ActionRuntime will use an explicitly selected registry rather than copy RegistryBase.

## Standalone Support build prerequisite

Cold default builds expose a pre-existing Support generator defect on Main: its
absolute inside-project source registration does not match Mix's relative
compiler callback key. The candidate normalizes only source registration,
retaining the physical build directories, native bytes, compiler flags and
runtime behavior. A committed regression exercises real internal and external
build directories; a Main source snapshot reproduces the original cold failure.
This is build correctness, not a runtime default or policy change.

## Work still required before the family merge

Finish the module and public-function dispositions; audit process-owned ActionAuthorization and descriptor/checkpoint/MFA/ETF identities; define host-selected catalog and admission ports with preserved code binding; obtain any required standalone-default/policy decisions; move the generic implementation and owned contracts once; switch consumers and delete embedded generic sources together. Keep concrete product effects with their host owner. Do not silently import Kernel Runtime or another host from the new package.

The unapplied URI alias draft keeps the existing `capability_uri_prefixes/0` entry and removes only its redundant name. It may be incorporated into the coherent surface migration, preserving all URI values and registration admission. It has no test or merge credit until exercised on the actual branch.

Before merge: fresh exact-head Grok review; strict dev/test builds with forced moved-package manifests; owning and affected suites; repository guards; contract census; committed-state coupling check; inventories and recovery checks; rollback rehearsal and release/boot evidence, with any retained debt reported explicitly. No push or deletion is authorized by this work.

## Proposed generic export list

The production import-table audit also includes 162 callers inside the current
Actions app; those become cross-library consumers and must migrate in the same
adoption. The public entries below are proposals, not implemented exports.

The proposed `Arbor.Actions` boundary exports the named facades `Catalog`,
`Observations` and `Taint`, plus each selected provider behavior explicitly.
`ActionAuthorization`, enforcement/configuration engines and event routing stay
private. The exact behavior-module list follows the completed port audit; no
`:all` export or host app dependency is allowed.

### Arbor.Actions — 23 names / 29 arities

`action_namespace_capability_profiles/0`, `approval_wait_ms/0`, `asked_resource/3`, `auth_scope/1`, `authorization_admission_owner/1`, `authorize_and_execute/3`, `authorize_and_execute/4`, `authorize_and_execute_with_outcome/3`, `authorize_and_execute_with_outcome/4`, `authorize_and_execute_with_receipt/3`, `authorize_and_execute_with_receipt/4`, `authorize_facade_op/2`, `authorized_principal/2`, `batch_call/1`, `canonical_uri_for/2`, `capability_uri_prefixes/0`, `channel_authority_operation/1`, `execute_action/2`, `execute_action/3`, `execute_approved/4`, `execute_batch/1`, `execute_batch/2`, `execution_binding_digest/1`, `execution_dependencies/1`, `execution_idempotency/1`, `execution_idempotency/2`, `execution_policy_snapshot/0`, `runtime_descriptor/1`, `unauthorized_message/1`.

### Arbor.Actions.Catalog — 12 / 12

`action_module_to_name/1`, `all_actions/0`, `all_tools/0`, `discoverable_tool_names/1`, `exposed_actions/0`, `list_actions/0`, `list_exposed_actions/0`, `name_to_module/1`, `pipeline_internal_action?/1`, `tool_modules_for_agent/1`, `tool_name_to_canonical_uri/1`, `tools_for_category/1`.

### Arbor.Actions.Observations — 4 / 4

`emit_completed/2`, `emit_event/2`, `emit_failed/2`, `emit_started/2`.

`Arbor.Actions.Taint` keeps its existing eight names/nine arities and adds only
`enforce/3`, so the host native-notice gate can reach the public policy check
without exporting the private enforcement engine. Proposed count: nine/ten.

Entry ownership does not imply body ownership. The fixed catalog, URI/profile
and channel maps, concrete module naming, file-resource helpers, native admission
and privacy classification remain host-owned. Generic entries consume explicit
host providers/data. Trust CapabilityProfile construction stays in the host.

## Selected provider and standalone contract

The reviewed candidate design selects required provider modules through one
compiled Config module, including test compositions, with no runtime fallback.
It preserves the two-field policy snapshot by including the complete Core,
compiled host-application and selected-provider application inventories, plus
Config itself. Snapshot and enforcement use one live host taint-policy getter.
The operator/test tradeoff is explicit: changing a provider requires a rebuild.
An alternative retains runtime provider selection with a versioned, explicit
role-to-provider snapshot binding; that needs its own binding-consistency design.
Hysun selected compiled bindings on 2026-12-31 after Grok cleared the revised design. The alternative runtime/versioned design is not selected. Implementation remains pending.

The standalone recommendation is passive startup, with unavailable required ports
refusing calls before effects; pure operations remain available. Value-only
catalog/URI/snapshot operations raise a bounded unavailable error rather than
invent valid empty data. The alternative refuses startup without complete
bindings. Hysun selected passive startup with the described closed unavailable outcomes on 2026-12-31. Implementation must preserve that exact scope; the refuse-startup alternative is not selected.

Required admission/audit/taint/durable security events are separate from optional
observation. Preserve special admission at its existing branch point, after all
principal/resource/code/exposure checks and inside source/receipt scopes; its
continuation is only the current authorized execution path. Preserve native
custody cleanup and private event projections. Durable taint_blocked,
taint_reduced and egress_observed events never use the optional emitter.

## Shared URI-contract prerequisite

The preserved `Arbor.Common.CapabilityProviders.ActionCapabilityURI` now has one
passive Kernel owner on the candidate. Its sole `canonical_uri_for/2` callback is
unchanged; Common consumes its provider type and Actions implements it. The actual
census proves those two production consumers, plus the Commands ownership test;
there is no grandfather or guard change. Kernel remains L0. No runtime callback,
new default or dependency edge was introduced by this prerequisite.

At `8d8f261c5`, strict dev/test builds and forced Kernel manifests pass. The warm
Kernel owning suite passes 225 tests (one skipped); focused consumers pass 31;
full Kernel Runtime passes 1,698 tests/eight doctests (ten excluded); all 226
repository guards pass. Census passes and source coupling remains 107. Scoped
Credo exits 18 with the same 24 retained findings and zero new findings; no global
quality waiver. These are prerequisite receipts, not full-family qualification.
The original wrong temporary leaf build path and exact-two census-helper
assumption remain recorded as failed verification attempts, without pass credit.

Grok cleared the full prerequisite source diff at `8d8f261c5` and separately returned CLEAN_DESIGN for V3 with no findings. All earlier design findings were resolved in the draft. Neither verdict is a family-completion or merge authorization without final implementation qualification.

## CrossApp work-unit contracts

The compiler-owned original-batch pin and the maximum admitted input are distinct
operations. The host exposes `CrossApp.original_batch_pin/0` (the existing 20)
and `CrossApp.original_batch_ceiling/0` (the existing derived 343), with no aliases.
The first migration incorrectly combined the similarly named Root methods;
the existing semantic test caught it. Both original delegates and their callers
must remain distinct. CrossApp now has 21 public names; Root's planned 23/29
surface is unchanged. Only the genuinely redundant URI projection name retires.

## Physical candidate implementation (not yet qualified)

Five generic implementations now have one source owner under
`packages/arbor_action_runtime`: Actions, Taint, Egress, TaintEnforcement and
TaintEvents. Catalog and Observations are the named public owners of their
operations. Composition.validate/0 is one explicit host-startup operation,
exported as a separate named module; it does not enlarge Root's 23/29 surface.
The host owns the fixed catalogue, URI/profile/channel maps, resource validation,
file addressing, native admission and observation projections. Core owns the
new ActionRuntime provider behaviours, with explicit contract exports.

The retained Coding/Factory, Judge, consensus review and heartbeat contracts are
owned by the concrete product implementation still in Actions. They are not
runtime-engine contracts: they reference LLM usage data, Capabilities validation
or retained coding identities. An attempted bulk move was rejected during a draft
compile and reversed without content changes. They must travel with those later
implementations, not force their dependencies into passive Core. The existing
shared URI behaviour remains Kernel-owned; no new contract entered Kernel.

Measured direct runtime consumers are Actions, AI, Agent, Gateway and Orchestrator.
AI can normally depend on the passive L3 runtime without a host cycle; the other
consumers declare the package compile-only and retain their normal Actions-host
dependency. Catalogue reflection in AI and Gateway has an explicit named owner.
Existing late runtime Security-provider override tests are migrated to the
approved compiled-selection contract, with unavailable/raising/exiting authority
coverage preserved in separately rebuilt isolated compositions.

Draft strict dev/test compilation passes. Isolated unbound and bound probes pass;
the unbound metadata case first failed by raising instead of returning the
approved tuple error, then passed after the scoped implementation correction.
No final family qualification, clean exact-head review or merge credit yet.

The first committed-head guard run found two static-import assumptions that no
longer described compiled ports. The migrated guards scan Core as well as the
host, preserve every broker/backdoor prohibition, verify exact selected public
facades, and inspect compiled role calls plus the private Config forwarder. A
compiled wrong-role control prevents a role mismatch from receiving credit.
Five consumer migration failures were reproduced before their fixes: URI lookup
feature checks, two ActionCase-inherited aliases, a moved-file test locator and
reflective tool discovery. Focused correction checks pass6guard tests and32Actions
tests. The failed broad run is retained without pass credit. Source review01
exceeded Grok's context and returned no verdict; it is not a clean review.

The bounded execution review found two branch regressions. Approved execution
could mint a receipt before detecting an absent required binding, and configured
empty-principal calls had moved ahead of the original audit/memory boundary.
Both regressions now fail first in isolated peers and pass after their fixes:
preflight rejects incomplete composition before any receipt issuance; configured
calls retain audit, memory admission, then principal validation. Unknown-action
precedence is retained, and an empty approved principal cannot mint a receipt.
Special-admission coverage now verifies preceding checks, source/receipt scopes,
Core-owned authorized continuation, and cleanup/restoration on normal and raised
exits. The review's dependency-path claim was rejected: the probe includes Kernel
and Support, which actually own Classification and SensitiveData; explicit
application-owner assertions now document that fact. No dependency was added.

The first broad physical run observed2,341tests/5failures; a TERM was sent during
its final shutdown after the known failures. It remains a stopped failed run,
with no pass credit. Corrected exact-head full validation is still required.
Alias cleanup replaces only reported module tokens with collision-checked
lexical aliases; no strings, product defaults, timers or guards are suppressed.

The corrected native-notice journey runs explicitly with database and isolated_repo
tags:14tests/0failures in a fresh private SQLite fixture. The earlier invocation
excluded all14tests and has no credit. Default Credo now includes the new package's
lib/test directories, retaining lint coverage after the move; no rule or diagnostic
is suppressed. Scoped style cleanup removes all new alias/readability diagnostics.
The remaining new diagnostic is the isolated test's deliberate recompilation of
its fixed repository Config source; its acceptance remains an explicit gate.
[AL:separate-stateful-authorization-from-non-consuming-continuation-checks!]


The next review reproduced unavailable catalogue values being collapsed into an
empty exposure list or unknown-name result. Those paths now validate required
bindings before their defensive per-action handling. Nonbinary approved
principals return the existing invalid-principal refusal before any receipt.
The special-admission probe also rejects an ordinary Trust authorization call.

A valid host that supplies prefix data without loading Catalog exposed a cold
URI inventory gap; its owner is now loaded before its export check. The product
composition already warmed Catalog and served as a passing control. The real
Agent and readiness defaults also retained the retired Root owner, hidden by
injected fixture selectors; both now select their existing named host/catalogue
owner. Existing configuration keys and explicit overrides remain supported.

The guard-rebinding finding was checked against real compiled rebinding and
nested-shadowing fixtures. Neither can credit the earlier role: Elixir's BEAM
abstract variables retain their distinct SSA identities. The helper is unchanged;
the negative controls remain. The URI-prefix substitution finding was rejected
because Main's retained method directly delegates to the retired alias. No URI
bytes or registration policy changed. All closures require a fresh Grok review.
