# Capabilities Signals adapters

This passive package supplies `Arbor.Capabilities.Signals` for the three
Signals authorization, crypto and identity-key ports. The historical
`Arbor.Security.Adapters.SignalsTransport` implements Capabilities' explicit
security synchronization transport through the public Signals facade in the
actual security-store caller process. It starts no authority tree or Signals
supervisor. Hosts select both adapters explicitly; nil transport remains local-only.

## Local development

In the Arbor checkout the manifest uses the sibling Capabilities and Signals
packages as compile-only dependencies. Both resolve the same sibling Kernel.
Run `../../bin/mix deps.get` and `../../bin/mix test` from
`packages/arbor_capabilities_signals`. The owning suite verifies that starting
the adapter leaves both runtime providers stopped.
