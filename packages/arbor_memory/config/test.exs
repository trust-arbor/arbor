import Config

config :arbor_memory,
  start_children: false,
  signal_bus_provider: Arbor.Memory.Test.SignalBusProvider,
  durable_provenance_provider: Arbor.Memory.Test.DurableProvenanceProvider,
  signal_source_prefixes: %{memory: "fixture-memory:", bridge: "fixture-bridge:"}
