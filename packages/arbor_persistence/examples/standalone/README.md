# Independent Core consumer

This normal Mix application depends on `arbor_persistence`, its normal Kernel
dependency and their locked public dependencies. It exercises
`Arbor.Persistence.Core` for Agent and ETS Record put/get, CAS, delete/reinsert
generation fencing, stale CAS rejection and compare-delete, and
`Arbor.Persistence.EventLog.Client` for Agent EventLog append/read with
idempotent replay.
The stores are owned explicitly by the caller; starting the Core application
has no callback and creates no supervisor or stores.

The canary checks compiled, loaded and started applications, allowing exactly
Persistence Core and Kernel among Arbor applications. The original Host facade
`Arbor.Persistence`, Host Repo, Security and Signals modules remain unavailable.

From the repository root, choose a fresh absolute directory outside all Arbor
checkouts:

```sh
python3 packages/arbor_persistence/scripts/qualify_standalone.py \
  --work-dir /absolute/fresh/private/persistence-qualification \
  --mix "$PWD/bin/mix"
```

The script copies Core, its sibling Kernel dependency and this consumer, checks
their SHA-256 manifest before and after every command, resolves the four immutable
public lock records with `deps.get --only prod --check-locked`, compiles with warnings
as errors, and runs the canary. It builds a production release and runs the same
canary with both Mix code and its application directory absent. Dependencies,
builds, runtime paths, separate stdout/stderr logs and results all stay in the
chosen directory, including on failure. Existing attempts are never reused.
`--offline` restricts dependency resolution to the existing public Hex cache.
