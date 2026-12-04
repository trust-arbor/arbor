# Arbor Persistence SQL

PostgreSQL and SQLite implementations of the generic Store and EventLog
protocols in `arbor_persistence`. It depends directly on Kernel for the Store
behaviour and on Core for contract selection. It has no Security, Signals,
product-schema or native-vector dependency.

The public adapter modules are `Arbor.Persistence.SQL` (repository selection)
and its `Repo` child, `Arbor.Persistence.EventLog.Ecto`,
`Arbor.Persistence.QueryableStore.Postgres`, `Arbor.Persistence.MigrationHelper`,
and `Arbor.Persistence.SQLiteBusyTimeout`. The separate
`Arbor.Persistence.EventLog.PostgresRepair` root is optional operator tooling.
`Arbor.Persistence.Schemas` exposes the adapter's `Event`,
`EventLogOperation`, and `Record` Ecto schema identities for its backends and
migrations. `Arbor.Persistence.SQL.Config` remains internal; use
`Arbor.Persistence.SQL.default_repo/0` to read the selected repository.

The ordinary application starts no Repo and runs no migrations. Supply a Repo
through backend options (`repo: MyRepo`) or configure
`config :arbor_persistence_sql, repo: MyRepo`. The optional
`Arbor.Persistence.SQL.Repo` selects its adapter at compilation through
`:arbor_persistence_sql, :repo_adapter`. The legacy backend name
`Arbor.Persistence.QueryableStore.Postgres` also supports SQLite.

Independent generic migrations live in `priv/repo/migrations` under
`Arbor.Persistence.SQL.Repo.Migrations`. They preserve schema/protocol versions;
they do not replace an application's historical migration directory. Arbor's
host keeps its original full history and Repo identity.

Call `Arbor.Persistence.EventLog.Client` for event-log operations and
`Arbor.Persistence.Core` for key-value and authorized operations. Contract providers are
configured atomically on the core application; the SQL adapter captures the
selected exact Record/Revision/Filter types before each operation. Host struct
identities and generation/revision fencing remain the same as standalone
Kernel defaults.

Database tests are excluded by default. For SQLite, set an explicit private
`PERSISTENCE_SQLITE_PATH`, select `PERSISTENCE_SQL_ADAPTER=sqlite`, and set
`PERSISTENCE_MIGRATE=1` before including database tests. For PostgreSQL, select
`postgres` and explicitly set `PERSISTENCE_POSTGRES_DB` plus the matching private
host/port/user/password variables. Select backend-specific test files as listed
in `test-lanes.json`; including `:database` can override a dialect exclusion.

The protocol's fencing and database-restart guarantees are not a power-loss or
distributed-failover certification. Restoring an obsolete binary must not
re-enable writers fenced by the installed schema epoch.
