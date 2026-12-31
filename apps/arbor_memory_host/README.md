# Arbor Memory host

Product composition for the canonical `arbor_memory` package. The library owns
its single application supervisor, data structures and persistence coordination.
This host supplies the AI, resource-authority, hybrid-egress, signal transport
and durable-provenance adapters and
retains the product integration suite.

`Arbor.Memory.Host.SkillManifest.get/1` owns the fixed composition of authoritative
working-memory reads and the product SkillLibrary. It preserves current approval,
revocation, builtin-pin and implementation-fingerprint checks. The retired generic
`WorkingMemoryOps.skill_version_manifest/1` has no alias or configurable producer.

The two required Signals provider slots bind this host explicitly. Kernel Runtime
keeps its included application and admitted startup ownership; Memory does not
start that producer independently.

The package's owning suite runs from `packages/arbor_memory`; product integration
tests run from this host directory through the umbrella. The host starts its
product dependencies before the package, which owns the single Memory supervisor.
