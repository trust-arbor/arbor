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
