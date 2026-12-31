# ActionRuntime

A passive execution library for capability-gated actions. Loading or starting it
creates no registry, authority, database or background process. Concrete effects
and product catalogues belong to the composing host.

## Public surface

The `Arbor.Actions` Boundary exports these modules explicitly:

- `Arbor.Actions`: 23 operation names, 29 arities for admission, execution,
  outcomes, code binding and resource metadata.
- `Arbor.Actions.Catalog`: 12 names/12 arities for enumeration, exposure and lookup.
- `Arbor.Actions.Observations`: four names/four arities for optional safe events.
- `Arbor.Actions.Taint`: declared parameter roles and taint enforcement.
- `Arbor.Actions.Egress`: declared effect and egress projections.
- `Arbor.Actions.Composition`: `validate/0` checks the compiled host composition.
- `Arbor.Actions.ActionAuthorization`: the preserved process-scoped envelope;
  constructing a value does not confer execution authority.

`Arbor.Contracts.ActionRuntime` exports each named provider behaviour. Internal
Config, snapshot, payload and enforcement modules are not public interfaces.

## Host composition

Configure `:arbor_action_runtime` **before compiling**:

- `:providers`: a map from the role names below to modules implementing their
  corresponding `Arbor.Contracts.ActionRuntime` behaviours.
- `:host_applications`: application identities whose entire loaded module
  inventories participate in execution-policy snapshots.
- `:topics`: explicit `:action` and `:security` event topic atoms.

Provider roles are `:authority`, `:verified_context`, `:uri_comparison`, `:trust`,
`:policy`, `:invocation_audit`, `:approval_receipts`, `:registry`, `:taint`,
`:catalogue`, `:resources`, `:memory_write`, `:special_admission`,
`:observation_payload`, `:durable_signals` and optional `:signals`.

The host starts this package, calls `Composition.validate/0`, and then starts its
effectful children. Provider selection, host application identities and topic
selection are compiled bindings. Changing them requires rebuilding, including
in tests. Request parameters and late application-environment writes cannot
replace a selected provider. The selected policy/authority providers continue
to read live policy data and authority state.

Standalone startup succeeds without bindings. Valid execution refuses with
`{:error, :runtime_unconfigured}` before audit or effects; receipt/outcome
wrappers preserve that refusal and a nil invocation ID. Invalid-principal and
nil/empty metadata short circuits retain their precedence. Value-only catalogue,
URI and snapshot operations raise the bounded `ArgumentError` "action runtime
is not configured". No permissive catalogue or authority is invented.

## Admission and observations

Admission retains principal consistency, authenticated-request checks, resource
binding, pinned code/manifests, exposure restrictions, taint policy and required
invocation audit. Host special admission is selected only at the ordinary
admission branch point; its continuation enters the already-authorized execution
path. It cannot select a different continuation through request data.

Optional observations require a valid host projection before emission. A failed
projection drops the event. Durable taint-blocked, taint-reduced and egress
observations use the required durable emitter; only its existing restricted
storage-unavailable result maps to success.

Policy snapshots retain the two fields `default_taint_policy` and
`implementations`. The latter includes the entire Core application, each compiled
host application and every selected provider's owning application, sorted and
deduplicated, with each loaded module's MD5. Config and the snapshot builder must
be present in Core. Missing manifests or unowned providers refuse capture.

## Dependencies and migration

Normal first-party dependencies are Kernel and Support; Capabilities is a
compile-only source of AuthContext/SignedRequest struct patterns. Core makes no
live call across that edge. Jason supplies deterministic JSON encoding. With
all declared edges counted, ActionRuntime is L3.

Catalogue and observation callers move to their named modules; Root retains no
forwarding aliases. Product URI registration, concrete action maps, profiles,
file addressing, native notice custody and Coding/Factory operations stay with
the host. Their product contracts stay with that implementation and must travel
with its later extraction. Existing module names and process keys remain intact;
rebuilding still invalidates loaded-code fingerprints and requires the normal
deployment/restart boundary.
