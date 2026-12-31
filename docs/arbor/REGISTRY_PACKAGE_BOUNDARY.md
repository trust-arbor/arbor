# Registry library boundary

Implementation: the passive `packages/arbor_registry` library, composed by
Kernel Runtime through a normal dependency.

`packages/arbor_registry` owns the shared registry macro and its behaviour.
Kernel Runtime keeps its six product registry instances. Module, ETS, heir,
entry/snapshot and supervision identities stay unchanged. The implementation
and contract move once; no private copy belongs in ActionRuntime.

The L1 passive library normally depends only on L0 Custody through a literal
sibling path. Boundary is build-only. Loading the application starts no owned
registry or authority resource; callers explicitly start instances.

## Named public surface

- `Arbor.Common.RegistryBase`: `__using__/1`; named child export `[ConfigProvider]`.
- `Arbor.Common.RegistryBase.ConfigProvider`: two host callbacks,
  `registry_distribution_policy/0` and `registry_lock_core_timeout/0`, plus
  `validate/1` and `read/2` used by generated instances. Keeping validation and
  reads here lets both bound and deliberately invalid instances compile without
  unreachable-branch warnings; settings and failure handling are unchanged.
- `Arbor.Contracts.Handler.Registry`: its existing ten callbacks, a named
  top-level boundary with no child exports.

The measured generated client API is 18 names / 23 arities, plus `child_spec/1`
and the standard OTP callbacks. No aliases are added:

`call_remote/3`, `core_locked?/0`, `deregister/1`, `list_all/0`, `list_available/0`, `lock_core/0`, `lock_core/1`, `lock_core/2`, `record_failure/1`, `register/2`, `register/3`, `register_core/4`, `reset/0`, `reset_failures/1`, `resolve/1`, `resolve/2`, `resolve_entry/1`, `resolve_stable/1`, `restore/1`, `snapshot/0`, `start_link/0`, `start_link/1`, `validate_entry/3`

Counts come from the current compiled macro probe; the probe started no
registry and created no ETS table. Existing compiler manifests measure the
six product consumers: ActionRegistry, ComputeRegistry, HandlerRegistry,
PipelineResolver, ReadableRegistry and WriteableRegistry.

## Host contract

An absent config provider permits local startup, gives unavailable policy
and the unchanged 60,000 ms `lock_core/0` default. A configured module must
export both getters before registry-owned resources. Getters are read
independently on every use. Policy faults retain unavailable/false handling;
timeout getter faults propagate without a fallback. Explicit timeout arities
retain their behavior.

A nil pg scope performs no pg calls. Any atom names an explicit local OTP
scope; unstarted/down scopes retain best-effort behavior. Other values refuse
startup before authority/table/heir/pg effects. The library starts no pg scope.
Provider-only, scope-only, both and neither are supported independently.

Only literal `allow_test_mutations: true` enables reset/restore. Other values
disable both, including in tests. Hysun explicitly approved this tightening
of old nonboolean flag behavior. Existing boolean product settings are kept.

Kernel Runtime explicitly supplies its current Config, pg scope and compile
flag. Its timeout getter reads the same top-level app/key/default on every
call. The library contains no Kernel Runtime environment lookup or dependency.

Remote-peer resolution and inbound/cache-write assertion messages remain
unauthenticated_remote_resolution; permissive policy or cache data does not
enable a remote transport. Local-target call_remote and internal cache policy
checks retain Main behavior. The optional core_registration_authority mode
retains exact caller/supervision/ETS/digest checks. Bare-local mode supplies
namespace mechanics, not effect-execution authorization.

The exact approved governance addition is Band K for arbor_registry and three
Safe Recovery source selectors. Limits, runtime allowlists, classification,
recipe, existing blockers and other bands stay unchanged.
