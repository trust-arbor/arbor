# Private-memory authority public surface

This slice moves the complete private-memory admission and provenance API from
`Arbor.Security` to `Arbor.Security.MemoryAccess`. It prepares the Capabilities
reference and Memory's later physical adoption; it does not adopt Memory.

## Export design, before the move

At base `db9a6f05de7a9825c7ee64fd04174392bc05532d`, compiled dev import tables
contain nine external caller/MFA rows for this group: five from
`Arbor.Orchestrator.Session.PrivateMemory` and four from
`Arbor.Orchestrator.Session`. They use exchange, activation, engagement checks,
authorization, closure and owner binding. This is measured ordinary import
evidence, not a claim that the other operations are unused.

Memory additionally dispatches ten configured callbacks through
`Arbor.Memory.Ports.PrivateAuthority`. Its ordinary import table cannot show
those calls. The product explicitly binds `:private_memory_security`; standalone
Memory has no implicit provider. Existing provenance and admission regressions
also call the API directly, including from Memory and Agent test fixtures.

The only added production Boundary export is `MemoryAccess`, with no exported
children. It has exactly these 15 function names and 15 arities; each keeps its
existing name so the ten-callback Memory provider protocol remains unchanged:

| Function | Responsibility |
| --- | --- |
| `exchange_private_memory_receipt/4` | Consume an authenticated chat receipt for a pending caller-owned admission. |
| `activate_private_memory_admission/2` | Bind the pending admission to its engagement once. |
| `check_private_memory_engagement/2` | Check the engagement fence without activation. |
| `authorize_private_memory_turn/2` | Recheck current read/write authority and return the admitted scope. |
| `close_private_memory_admission/1` | Close the caller-owned admission. |
| `private_memory_owner_binding/1` | Return the live binding after rechecking its canonical conversation owner. |
| `attest_private_memory_record/2` | Attest a record under current admitted write authority. |
| `verify_private_memory_record/2` | Verify historical record provenance. |
| `attest_private_memory_source/2` | Attest a transcript source before append. |
| `verify_private_memory_source/2` | Verify historical source provenance. |
| `attest_private_memory_record_from_source/4` | Attest a record bound to a verified source. |
| `attest_private_goal_snapshot/2` | Attest a private goal snapshot. |
| `verify_private_goal_snapshot/2` | Verify historical goal snapshot provenance. |
| `attest_private_relationship_snapshot/2` | Attest a private relationship snapshot. |
| `verify_private_relationship_snapshot/2` | Verify historical relationship snapshot provenance. |

All 15 old root methods are removed in the same change. There are no root
compatibility aliases. Expected root size falls from 170 names / 221 arities to
155 / 206. This is one bounded domain, not a widening of the root facade.

## Ownership and compatibility

`Arbor.Security.PrivateMemory`, its contracts, `DeliveryReceiptBroker` and
`SystemAuthority` retain their module names, processes, token representation,
stored terms and ownership. `PrivateMemory`, its contracts and
`DeliveryReceiptBroker` remain unexported. `SystemAuthority` keeps its existing
Boundary export in both profiles. The new facade does not export token
extraction, raw scope authorization or scalar validators.

The fourteen existing delegates move intact. Owner-binding validation moves
intact and calls the existing root conversation-owner resolver. No process,
worker, asynchronous hop or new authority is introduced. Caller PID custody,
receipt single use, engagement binding, current grant/revocation checks,
read/write distinctions, canonical ownership and all failure shapes remain.
Attestation is not a current read grant; verification is not freshness or
current authorization. The existing persisted signing root remains the owner.

The product binding becomes
`private_memory_security: Arbor.Security.MemoryAccess`. Custom providers keep
the same ten callback names, arities and result contracts; they need no protocol
migration. A host that explicitly bound the old root must update that module
binding. Unbound standalone Memory still starts and returns its existing
operation-specific unavailable errors. No admission policy or default changes.

Ordinary callers, captures, literal dynamic calls, provider bindings, fixtures,
tests and current documentation must migrate together. Repository inventories
cannot prove arbitrary computed, external or serialized references absent; no
such broader compatibility claim is made. Existing stored module identities are
preserved, but a running host still requires its normal deployment/restart to
load the new configuration and code. This source change does not restart it.

## Dependencies and qualification

Capabilities stays L2 with its existing literal sibling dependencies: normal
Kernel, Custody and OAuth (L0), Support (L1), and optional compile-only OIDC
(L1). The new facade depends only on its own package. Memory keeps its existing
host-supplied port and declares no new dependency. No levels or lockfiles change.

Required evidence is a red-first public-surface regression, the complete owning
Capabilities suite in the fresh CI isolation, full suites of every dependent
application, Memory private-provenance and Orchestrator conversation journeys,
strict dev/test compiles after forced manifests, all repository guards, contract
census, committed-state source coupling, formatting and scoped lint comparison.
Grok reviews the exact source head before any local merge. Existing guard policy
and defaults are preserved; newly exposed failures are investigated rather than
waived. No physical-family adoption or global quality credit follows from this
surface change alone.
