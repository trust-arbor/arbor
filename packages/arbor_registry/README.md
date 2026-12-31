# Arbor Registry

A passive L1 library for caller-owned OTP registries. Its only normal library
dependency is the sibling `arbor_custody` package. Starting this application
creates no registry, ETS table, heir or pg scope.

```elixir
defmodule MyApp.Handlers do
  use Arbor.Common.RegistryBase, table_name: :my_app_handlers
end

# In the host supervisor:
children = [MyApp.Handlers]
```

Register local modules with `register/3`, look them up with `resolve/1`, and
inspect their public entries with `resolve_entry/1` or `list_all/0`. Optional
behaviour validation, failure counters, core namespace locking and crash-surviving
ETS ownership are shared mechanics. Bare local registration is not permission
to execute an effect. Remote-peer resolution remains refused until an
authenticated transport exists.

The named exports are `Arbor.Common.RegistryBase` (the `__using__/1` macro), its
`ConfigProvider` port, and the separate `Arbor.Contracts.Handler.Registry`
behaviour. The port defines two host callbacks and the instance helpers
`validate/1` and `read/2`. Generated instances have 18 client function names / 23 arities, plus
`child_spec/1` and OTP callbacks. See `RegistryBase` documentation for their
signatures and custody-checked core registration options.

Hosts may pass `config_provider: MyApp.RegistryConfig`, implementing both
`registry_distribution_policy/0` and `registry_lock_core_timeout/0`. The module
interface is validated before startup allocates resources; getters are read
independently on each use. An absent provider permits local startup, makes
policy unavailable and retains the 60,000 ms default for `lock_core/0`.
Configured timeout getter failures propagate; explicit timeout arities do not
consult that getter.

`pg_scope: nil` performs no pg calls. An explicit atom selects an existing
scope, with best-effort behavior if it is down; the library never starts it.
Other values refuse startup. Scope and provider are independent options.

Only literal `allow_test_mutations: true` enables `reset/0` and `restore/1`.
The default and every other value disable both. Hosts migrating from the old
embedded macro must explicitly supply any former product configuration, pg
scope and test-fixture flag they relied on. Module names, snapshots and entry
formats have been preserved.
