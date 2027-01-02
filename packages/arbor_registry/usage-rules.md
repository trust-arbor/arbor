# Arbor Registry consumer rules

- Use `Arbor.Common.RegistryBase` for a caller-owned named registry. Starting the
  library application creates no resources; put each instance in your supervisor.
- `Arbor.Common.HandlerRegistry`, `ComputeRegistry`, `ReadableRegistry`,
  `WriteableRegistry` and `PipelineResolver` are the existing predefined instances.
  Start only the instances you own; their global names allow one each per BEAM.
- Backend behaviours and ScopedContext belong to `Arbor.Contracts.Handler` in
  this library. Preserve module names and serialized values when migrating.
- A complete ConfigProvider has `registry_distribution_policy/0` and
  `registry_lock_core_timeout/0`. Instance macro options bind it directly; the
  predefined instances capture `:arbor_registry, :config_provider` at compile time.
  Rebuild to change identity. Values are read on each use; do not cache deadlines.
- Missing providers permit local startup and retain the 60,000 ms lock timeout.
  They do not authorize remote peers or effects. Configured invalid providers
  refuse startup before resources. Registry membership grants no execution right.
- Keep pg scopes caller-owned. The library does not start a scope or transport.
- Core registration uses the existing supervised-owner/private-custody protocol.
  Do not replace it with ordinary registration or bypass locking. Plugin names
  remain subject to the registry's namespace rules.
- Only literal test mutation enablement admits reset/restore. Do not enable it in
  production. Stopping your supervising owner controls your registry lifecycle.
