# Scheduler

Scheduler stores durable one-shot jobs in Oban and executes reviewed pipeline
files through a host-supplied execution module. It also supports owner-bound
routine requests with signed enqueue/list/cancel operations. It never grants
itself execution authority. An unprovisioned identity remains dormant and Oban
stays in standby until an operator supplies every required capability.

The application remains `:arbor_scheduler`. Existing module names, Oban worker
names, authority owners, signed request formats and lease identities are
preserved. There is one copy of each module in the composed application.

## Public surface

`Arbor.Scheduler` is the scheduling facade: identity status and activation,
owner-bound routine request payloads/enqueue/list/cancel/effect checking,
one-shot pipeline scheduling, and job cancellation, lookup and listing.
`validate_running/0` provides a sampled startup-compatibility check for hosts.
It returns the current journal PID for a paired instance check; the PID confers
no authority. It is not continuous attestation or a same-VM integrity boundary.

The explicit additional Boundary exports are:

- `Arbor.Scheduler.Attestations`: eleven file/manifest validation and audit
  operations. Validating a manifest does not sign it or grant its capabilities.
- `Arbor.Scheduler.CapsFile.Attestation`: the existing manifest value type.
- `Arbor.Scheduler.Workers.PipelineRunner` and
  `Arbor.Scheduler.Workers.OwnedRoutineRunner`: preserved Oban worker identities.
- `Arbor.Scheduler.Contracts.Execution`: the host execution behaviour.

Implement `run_file_as/4` and `classify_run_result/1` on the configured execution
module. The first receives the exact file, execution principal, owner-bound
credential and options; the second admits only a successful result. Retry,
partial, skipped, failure and malformed results retain their closed handling.
Internals such as identity owners, lease stores, catalogue and proof builders
are not public exports.

## Host contract

Supply a complete literal `config :arbor_scheduler, :host_spec, spec` before
compiling this package. It contains identity names and readiness capabilities,
resource URIs, per-run identity prefixes, and fixed routine definitions. Routine
definitions bind graph hashes, exact JSON arguments, resource directories and
closed filename rules. The validator rejects incomplete, inconsistent or
unbounded data. The required capabilities must include the configured
invocation URI followed by `/**`. Rebuild to change these compiled bindings;
runtime application-env writes cannot replace them.

Supply an explicit runtime `:orchestrator_module` implementing both behaviour
callbacks. Both full and passive startup validate the data and provider before
creating any Scheduler-owned process or table. A host must also configure its
Oban Repo/queues/plugins, pipeline roots, `:routine_pipeline_paths` map and
`:routine_logs_root` for the operations it uses. The library supplies no product
pipeline catalogue, Repo, implicit execution provider, URI or filesystem root.

The normal profile starts the original identity/lease/reaper/Oban topology.
`:start_children, false` retains the passive journal/runtime-supervisor profile;
it does not bypass configuration validation. Readiness and all live capability,
Trust, owner, attempt-token, cancellation and filesystem checks remain in force.

The host also configures Capabilities' signing-owner role for application
`:arbor_scheduler`, child path
`[Arbor.Scheduler.RuntimeSupervisor, Arbor.Scheduler.Identity]` and registered
name `Arbor.Scheduler.Identity`. Its admitted purpose must match the compiled
`:authority_purpose`. These are stable owner identities, not callable private
APIs. Configure the lower libraries through their published
[Capabilities](../arbor_capabilities/README.md) and
[Trust](../arbor_trust/README.md) contracts; starting Scheduler does not install
their product catalogues or grant an operator's permissions.

### Complete configuration shape

This example supplies every required host-map field. Replace the zero graph
hash and file paths with reviewed, attested inputs. The example execution
module below intentionally refuses all work until the host implements it.

```elixir
config :arbor_scheduler,
  host_spec: %{
    identity: %{
      name: "example-scheduler",
      legacy_signing_locator: "legacy-example-scheduler",
      authority_purpose: :scheduler,
      required_capabilities: [
        "arbor://pipeline/execute/**",
        "arbor://security/identity/register",
        "arbor://security/grant/**",
        "arbor://security/revoke/**",
        "arbor://security/identity/deregister/**"
      ],
      trust_rule_prefix: "arbor://pipeline/execute"
    },
    resources: %{
      scheme: "arbor",
      invocation: "arbor://pipeline/execute",
      file_operations: %{read: "arbor://fs/read", write: "arbor://fs/write"}
    },
    run_identity: %{name_prefix: "example-run", runtime_id_default: "local"},
    owned_run_id_prefix: "example-owned",
    routines: %{
      "example_report" => %{
        graph_hash: "0000000000000000000000000000000000000000000000000000000000000000",
        action_resource: "arbor://action/example/report",
        initial_args: %{},
        resource_directories: [{:write, ["reports"]}],
        effect_paths: [{:write, ["reports"], {:utc_date, ".json"}}]
      }
    }
  },
  orchestrator_module: Example.Execution,
  pipeline_roots: %{"reviewed" => "/host/approved"},
  routine_pipeline_paths: %{"example_report" => "/host/approved/example.dot"},
  routine_logs_root: "/host/logs"

config :arbor_scheduler, Oban,
  repo: Example.Repo,
  queues: [scheduler: 1],
  plugins: []
```

Only `:read` and `:write` directory operations are supported. Each effect rule
must use a directory declared for that same operation. A complete filename is
either the bound UTC ISO date plus its suffix, or a literal prefix plus an exact
positive count of lowercase hex digits plus a literal suffix, for example
`{:hex_token, ".upload-", 32, ".tmp"}`. Extra path depth and partial filename
matches are denied. Principal equality, canonical workdir equality and live
authorization remain independent checks. Initial arguments are bounded plain
JSON data; functions, structs and encoder hooks are rejected.

```elixir
defmodule Example.Execution do
  @behaviour Arbor.Scheduler.Contracts.Execution

  @impl true
  def run_file_as(_path, _principal, _credential, _opts),
    do: {:error, :example_execution_unavailable}

  @impl true
  def classify_run_result(_envelope), do: {:error, :invalid_run_result}
end
```

The real implementation must authenticate the supplied principal/credential,
recheck `:graph_hash` while reading the graph and honor owned-run
`:routine_effect_token` checks before each effect. Only a fully successful
result classifies as `{:ok, :success}`. Providing callbacks alone grants no
authority.

The package has normal sibling dependencies on Custody, Capabilities, Support
and Trust, plus Ecto/SQL, Oban and Jason. It has no dependency on the assembled
product's Actions, Orchestrator, Persistence host or Kernel Runtime.

## Tests

From this directory use `../../bin/mix test`. The package's explicit test
composition uses lower libraries and an opaque execution fixture. Real product
pipeline, Repo and journal integration cases live in the Orchestrator suite;
operator CLI and shipped pipeline tests live with `arbor_scheduler_host`.
