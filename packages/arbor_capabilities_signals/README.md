# Capabilities Signals adapters

This passive package supplies `Arbor.Capabilities.Signals` for the three
Signals authorization, crypto and identity-key ports. Bind all eight callbacks
to a provider explicitly before calling them:

```elixir
config :arbor_capabilities_signals, provider_module: Arbor.Security
```

The provider module must implement the three Signals contracts. A missing,
invalid or incomplete binding raises
`Arbor.Capabilities.Signals.ProviderUnavailableError`; this package chooses no
implicit provider. It reads the binding at call time and returns the selected
provider's result or exception unchanged. Its callers own the provider
lifetimes. A standalone peer can bind `Arbor.Security` for process-free crypto
without starting the Capabilities or Signals applications, provided that the
Capabilities module is available on its code path.

In the product, non-test runtime configuration binds `Arbor.Security`, and the
Security host supplies
`Arbor.Security.Adapters.SignalsTransport` for the reverse synchronization
port. A standalone host with a running Signals runtime can use the public
`Arbor.Signals` facade as its `:arbor_capabilities, :signal_transport`
provider. A nil transport keeps synchronization local-only.

## Local development

In the Arbor checkout the manifest uses the sibling Signals package as a
compile-only dependency for its behaviours. Capabilities is a test-only,
compile-only dependency for the standalone crypto round-trip fixture. Both
resolve the same sibling Kernel.
Run `../../bin/mix deps.get` and `../../bin/mix test` from
`packages/arbor_capabilities_signals`. The owning suite verifies that starting
the adapter leaves both runtime providers stopped and that explicitly bound
crypto works without starting them.
