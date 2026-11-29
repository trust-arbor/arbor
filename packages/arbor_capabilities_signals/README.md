# Capabilities Signals adapters

This passive package supplies `Arbor.Capabilities.Signals` for the three
Signals authorization, crypto and identity-key ports. Its callers own the
provider lifetimes. In the umbrella, the Security host supplies
`Arbor.Security.Adapters.SignalsTransport` for the reverse synchronization
port. A standalone host with a running Signals runtime can use the public
`Arbor.Signals` facade as its `:arbor_capabilities, :signal_transport`
provider. A nil transport keeps synchronization local-only.

## Local development

In the Arbor checkout the manifest uses the sibling Capabilities and Signals
packages as compile-only dependencies. Both resolve the same sibling Kernel.
Run `../../bin/mix deps.get` and `../../bin/mix test` from
`packages/arbor_capabilities_signals`. The owning suite verifies that starting
the adapter leaves both runtime providers stopped.
