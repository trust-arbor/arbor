# Arbor Historian

The canonical `:arbor_historian` application owns the historical `Arbor.Historian`
facade and complete query, stream, delivery and retirement mechanisms. Version
0.1.0 and all module, supervisor, child, stream, wire and durable identities are
preserved. Source is adopted from Main fafa2689158f29f6aa20ccc03ad8b41052a900b6;
`ADOPTION_SOURCE_MAP.json` and `TEST_DISPOSITIONS.json` account for the exact inputs.

```elixir
{:arbor_historian, path: "../arbor_historian"}
```

This dependency entry is for a sibling Mix project in the Arbor checkout.
Historian's dependencies are Kernel, Support, Persistence and the declared
third-party libraries. The manifest resolves the Arbor dependencies through
literal sibling paths. Product integration with Kernel Runtime, the product
Repo, Capabilities and Signals belongs to the host. Run `../../bin/mix deps.get`
and `../../bin/mix test` from `packages/arbor_historian` to use its local
configuration, lockfile and build inputs.
The Hex payload is restricted to `lib`, `mix.exs`, this README and the license.

## Facade contract and migration

`Arbor.Contracts.API.Historian` is the package-owned facade contract. Its
required callbacks are `recent/1`, `for_agent/2`, `for_category/2`,
`for_session/2`, `for_correlation/2`, `query/1`, `find_by_signal_id/2`,
`start_link/1` and `healthy?/0`. Its 16 optional callbacks cover aggregation,
timelines, stream IDs and metadata, and complete stream-content operations.
The facade also offers default-argument arities for the query methods.

`recent/0` is a facade convenience arity that reads all global entries by
default. The behavior callback is `recent/1` and takes explicit query options,
including `:limit`. Both facade arities return `{:ok, entries}` or a bounded
error when the authoritative target, read, or scan fails.

Use `Arbor.Historian.agent_stream_id(agent_id)` when a caller needs the
canonical `agent:<id>` stream name. `StreamIds` is an internal builder and is
not part of the package Boundary export list.

The former root `authorize_for_category/2,3,4`,
`authorize_for_agent/2,3,4`, and `authorize_recent/1,2,3` shortcuts are
retired. They were not contract callbacks and had no tracked or compiled
product or test callers. The used `authorize_query/1,2,3` method remains,
but it derives a query resource from options and does not reproduce each
retired wrapper's resource choice or read path. The trusted-host
`for_category/2`, `for_agent/2`, and `recent/1` methods do not authorize
agent access; a host must admit an agent before exposing those reads.

The former `Arbor.Historian.cluster_pipeline_events/1,2` root helper is retired.
It embedded Orchestrator's pipeline stream name in this generic package, and no
compiled product caller used it. Orchestrator owns that name and its configured
read path. That path does not reproduce the retired helper's peer-node fallback;
hosts that require cross-node stream reads need an explicit integration design.

The separate `Arbor.Historian.cluster_recent/0,1` helper is also retired. It
queried connected peer nodes over RPC and merged their results with local
history; this mattered for node-local storage. No compiled product caller used
it. The remaining `recent/0,1` facade methods read their configured target and
do not perform peer RPC or merge peer results. They are not a one-for-one
replacement: the old helper sorted newest first, defaulted to 50 entries,
and swallowed read failures; `recent/0,1` does not inherit those defaults and
reports bounded read errors. Hosts that require peer queries need an explicit
cluster integration.

The former root `channel_history/1,2`, `channel_membership/1,2`, and
`agent_channels/1,2` helpers are retired. They reconstructed product channel
state from `:security` events, and no compiled product caller used them. The
generic `query/1` and `for_category/2` facade methods remain available for
trusted-host historical reads, but they do not reconstruct channel membership.
A host must authorize access before exposing either query to an agent.
`Arbor.Comms.channel_history/1,2` reads live channel messages and is not an
equivalent replacement for historical security-event queries.

Historical taint queries live on the public `Arbor.Historian.Taint` facade.
They reconstruct recorded security events; they do not enforce taint policy or
authorize an agent-facing query. A host must admit access before exposing a
query to an agent. The previous root methods have these replacements:

| Former `Arbor.Historian` method | `Arbor.Historian.Taint` method |
| --- | --- |
| `trace_taint/1,2` | `trace/1,2` |
| `taint_flow/1,2` | `flow/1,2` |
| `taint_events/0,1` | `events/0,1` |
| `taint_summary/1,2` | `summary/1,2` |

Options and result tuples are unchanged. `TaintQuery` remains the private
implementation behind this surface.

The duplicate verbose callback names were removed. Callers and behavior
implementers should use these corresponding facade names:

| Former name | Facade name |
| --- | --- |
| `read_recent_history_entries` | `recent` |
| `read_history_entries_for_agent` | `for_agent` |
| `read_history_entries_for_category` | `for_category` |
| `read_history_entries_for_session` | `for_session` |
| `read_history_entries_for_correlation` | `for_correlation` |
| `query_history_entries_with_filters` | `query` |
| `find_history_entry_by_signal_id` | `find_by_signal_id` |
| `count_history_entries_by_category` | `count_by_category` |
| `count_error_history_entries` | `error_count` |
| `read_category_distribution` | `category_distribution` |
| `read_type_distribution` | `type_distribution` |
| `read_agent_activity_summary` | `agent_activity` |
| `reconstruct_timeline_for_span` | `reconstruct` |
| `read_timeline_for_agent` | `timeline_for_agent` |
| `read_causality_chain_for_signal` | `causality_chain` |
| `read_timeline_summary_for_span` | `timeline_summary` |
| `list_all_stream_ids` | `streams` |
| `read_stream_info_by_id` | `stream_info` |
| `read_all_streams_metadata` | `all_streams` |
| `read_historian_stats` | `stats` |
| `delete_complete_history_stream_content` | `delete_stream_content` |
| `check_complete_history_stream_content_absent` | `stream_content_absent?` |

## Trusted composition

Set `:arbor_historian, :authorizer` to an implementation of
`Arbor.Historian.Contracts.Authorizer`: authorize/4 and authorize_self_scoped/6.
Missing, unavailable or malformed providers deny agent-facing queries. These are
`Arbor.Historian.authorize_query/3` and `authorize_causality_chain/4`. Trusted
host query APIs remain intentionally ungated and must not be exposed to agents.
Set `:authority_source` to `Contracts.AuthoritySource`, whose reconcile, batch and
acknowledgement callbacks run synchronously in the actual puller's PID. A proxy
process, Task or remote caller cannot replace that provenance. `:event_provider`
is optional diagnostics (`Contracts.Observation.emit/3`); its failure never
acknowledges durable state or authorizes a read.

Configure `:durable_event_log_target` explicitly as `%{name: atom, backend: module,
opts: keyword}`. Static options retain the existing closed admission and deadline
restrictions. Missing storage returns the existing bounded unavailable errors;
there is no SQL/Repo default. The default hot target is the disposable
`Arbor.Historian.EventLog.ETS` projection. No durable events or identities replay
at startup. A node-restart durable target and exact immutable content readback
are required before the authority source can be acknowledged. Lost append ACKs,
outages and conflicts retain the original operation identity and pending state.
Memory-only tests do not qualify audit retirement.

Trusted host adapters can use `Arbor.Historian.read_authoritative_event_stream/2`
to read raw events. Its read options are `:from`, `:limit` and `:direction`.
The package resolves the configured target and rejects projection reads with
`{:error, :event_log_unavailable}`.

Security events are stored sealed. `Arbor.Historian.persist_security_event/4` writes
them, `read_security_events/1` and `query(category: :security)` read them. The host sets
`:audit_cipher` under `:arbor_historian` to a provider of
`Arbor.Historian.Contracts.AuditCipher`, which seals and opens the content. Without it,
or without a log that survives a restart, writing returns `{:error, :persist_failed}` and
leaves a line in the log. Records that do not open make the answer of a reader an error,
unless it asks for the rest with `skip_closed: true`. The streams `security:sealed:...`
hold one day each and belong to this writer:
`persist_durable_event/4` and `delete_stream_content/1,2` refuse them.

The actual OTP callback still supervises the projection, StreamRegistry and
the internal audit puller directly under `Arbor.Historian.Supervisor`. Trusted
hosts can request a bounded pull with `Arbor.Historian.flush_authority_audit/0`.
The historical public `start_link/1` two-child path remains distinct.
`:start_children` retains its existing suppression behavior. No product host
owns a second authority tree.

## Owning and product tests

Owning tests remain under test with their original assertions and tags. Product
SQL, Capabilities and Signals integration tests live in the passive
`apps/arbor_historian_host` project and are inventoried rather than dropped or
retagged. Their actual production actor/SQL/whole-BEAM proofs remain required.
Use `mix test` in this package for owning tests. Root composition selects explicit
Host.Authorizer, Host.AuthoritySource, Host.Observation and the Host durable-sink
adapter; the historical SecurityEventLog adapter also belongs to that host.
No runtime qualification is claimed by the source disposition records.
