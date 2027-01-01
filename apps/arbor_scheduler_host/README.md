# Scheduler product host

This host supplies Arbor's Scheduler composition: compiled policy data in
`config/scheduler_host.exs`, the execution module, Repo/Oban settings, operator
Mix tasks and pipeline assets. It declares Scheduler compile-only and starts
the separate `:arbor_scheduler` application explicitly after its normal lower
host dependencies.

`:core_restart_type` is explicit: production uses `:permanent`; the existing
development/test composition uses `:temporary`. Startup validates the actual
OTP restart policy and the same live Core instance on both sides of that
observation. A preexisting incompatible Core is refused and left running.
Failed startup rolls back only applications newly started by that attempt.
Stopping or restarting this host leaves the independently owned Core running;
stop `:arbor_scheduler` explicitly when that is the operator's intent.

The host adds no supervisor hop above the authority owner. Its own supervisor
has no Core children. The signed owner selector remains
`:arbor_scheduler` → `Arbor.Scheduler.RuntimeSupervisor` →
`Arbor.Scheduler.Identity`.

Shipped assets moved from `apps/arbor_scheduler/priv` to this application's
`priv`. Morning Digest and the upstream dependency check use the selected
`morning_digest.v2.dot` and `upstream_deps_check.v2.dot` paths. They require fresh
operator attestations for their new relative paths. Retained legacy capability
files are migration evidence, not aliases or automatically valid attestations
for the new graphs. Unsigned v2 packets under `priv/migrations` require explicit
issuer/workdir data, operator review and signing. This adoption does not issue
grants, sign files, enable a schedule or deploy an operator graph.

The optional Morning Digest runtime configuration now supplies
`:routine_pipeline_paths`, preserving other configured routine entries. It
expects the v2 graph and its v2 capability-file sibling in the explicitly
configured operator directory. Existing opt-in, canonical-directory,
symlink/file, workdir and authorization restrictions remain unchanged.

See [the migration guide](../../docs/arbor/SCHEDULER_MORNING_DIGEST_MIGRATION.md).
