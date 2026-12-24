<!-- markdownlint-disable MD013 -->

# Arbor Security Architecture

**State reviewed:** 2026-07-20

**Scoped update:** 2026-09-07, product/security priorities and the current egress
decision path. This is not a fresh audit of every subsystem described below.

**Scoped update:** 2026-12-22, Gateway MCP sessions are bound to the
authenticated caller.

This document describes the security controls represented by the current source and
the Phase 6 decisions. It deliberately separates implemented controls from planned
work and from historical design material. It is an architecture overview, not a
compliance certification, a deployment guide, or a promise that every caller uses
every available gate.

## Executive Summary

Arbor treats an agent operation as a chain of questions:

1. **Who is asking?** The principal has a registered cryptographic identity.
2. **What is it asking to do?** The operation has a registered resource URI and
   requires a capability that covers that URI. Delegated grants can only narrow
   authority, and revoking a parent grant can revoke its delegated children. In the
   reviewed coding workflow, a worker receives authority for its task and workspace,
   while the workflow adds only task-scoped steering and approval-answer rights to
   its delegator. Neither grant becomes authority over unrelated workers or tasks.
3. **What does the operator's policy allow?** Granular rules can block, ask for
   approval, allow with notification, or allow automatically. System ceilings can
   still make an operation more restrictive.
4. **Where can the operation reach?** File paths are checked against capability
   roots, and outbound data is classified by destination and taint. Some outbound
   operations are blocked or require approval.
5. **Did the thing being approved remain the same?** Authorized runs can bind the
   principal, caller, author, worktree, graph, compiled code, and action/handler
   bindings. The coding workflow can bind approval and independent council review
   to the exact Git tree that was inspected; this review control is not universal
   to every Arbor action.
6. **Who cleans up?** Worktrees, ACP sessions, and containment units have owners and
   monitored registries. Cleanup does not depend only on a final graph node.
7. **What evidence remains?** Signed requests, immutable run bindings, checkpoints,
   journals, and bounded artifacts help attribute and recover supported operations.
   They are not one complete, tamper-proof audit or incident-response system. Some
   approval state is intentionally volatile, and distributed security synchronization
   is asynchronous rather than a consensus protocol.

In plain language, one lock is not trusted to do every job. Identity, permission,
path checks, information-flow checks, approval, code binding, and operating-system
containment cover different failure modes. That is defense in depth. Arbor still
trusts the host operating system and code running inside its BEAM; compromise of
either boundary can defeat in-process controls. Enforcement also depends on which
caller path is used: explicitly trusted and legacy paths do not all invoke every
gate. A control described as implemented is not necessarily provisioned or enabled in
a particular deployment. The sections below identify those boundaries.

### Personal Use Does Not Mean Weaker Security

Arbor's first delivery target is one person managing several persistent agents;
developer factory features and enterprise governance are additional product needs.
The [product architecture](PRODUCT_PROFILES.md) favors a modular trusted host and
optional features, without requiring every subsystem to become a dynamic plugin.

The baseline promise is that sensitive information does not leave the user's
approved local boundary without explicit, informed user consent. Content from a
document, website, tool, memory, or skill cannot give an agent new authority. A
trusted skill library must distinguish discovered content from an approved immutable
version. These are required outcomes, not a claim that every current route already
delivers them.

| Requirement | Source-level status and remaining evidence |
|---|---|
| Sensitive-data consent | Exact interactive disclosure capabilities and regressions exist. All-route coverage, derived/recalled data, recipient/purpose disclosure, and standing-consent semantics require the personal-profile audit. |
| Prompt-injection containment | Capabilities, taint, path/egress controls and containment provide layers. They do not guarantee perfect attack detection; provenance must survive recall, delegation, and recovery. |
| Trusted skills | Import tags, catalog/activation checks, and regression tests exist. Review-to-digest binding, update invalidation, provenance, and revocation need a current end-to-end coverage assessment. |
| Local authority/recovery | Identity, replay, revocation and durable ownership mechanisms exist. Secure one-host restart and wrong-agent paths still need profile-specific qualification; single-node operation is not proof of safety. |
| Enterprise governance | Fleet consistency, centralized retention, separation of duties and compliance integrations are separate requirements. Do not claim them based on local receipts or a protocol model. |

Consent must cover the actual data/recipient/purpose, including additional recalled
context and downstream recipients. Provider credentials, earned autonomy, a generic
task approval, or a delegator's scoped worker-approval right are not disclosure
consent from the user. Explicit narrowly scoped standing consent can reduce redundant
prompts; route, purpose, or material data changes require renewed consent. An
autonomous task without required consent holds or uses an authorized local/redacted
path. Unknown sensitivity cannot be classified by silently exporting it first.

Audit actual effects, not just LLM calls: embeddings, summaries, council/fallback
routes, ACP/MCP, web searches, Voice, telemetry and exports also count. A local CLI
can use a cloud backend, and LAN placement alone is not consent. Taint describes
provenance/trust, not all aspects of data sensitivity; trusted content can be private.

Retain redacted local approval/denial/revocation/recovery evidence even while enterprise
audit integration is deferred. Optional first-party code loaded in the BEAM remains
trusted code. External executable plugins require real OS containment and mediated
effects; a package name, signature, BEAM process, or MCP connection is not isolation.

## Status Vocabulary

- **Implemented today** means the source contains the control and a supported caller
  path uses it. It does not mean every deployment has provisioned or enabled that path;
  configuration and caller selection still matter.
- **Partial / planned / unsupported** means the mechanism exists only for a bounded
  path, needs further wiring or provisioning, or intentionally refuses execution.
- **Historical target** means useful rationale from an earlier architecture document;
  it is not a statement about the current runtime.

## Implemented Today

### Identity and external authentication

- Arbor identities use Ed25519 signing keys. The public security facade owns identity
  registration, status, signing-key storage, signed-request verification, and
  suspension/revocation operations. Identity status is part of authorization; a
  suspended or revoked identity is denied.
- `Arbor.Contracts.Security.SignedRequest` signs a canonical payload containing the
  request payload, principal ID, timestamp, and random nonce. The verifier checks
  freshness, looks up the registered public key, verifies the Ed25519 signature, and
  rejects a reused nonce.
- Gateway clients can authenticate each HTTP request with
  `Authorization: Signature <base64-envelope>`. The gateway binds the signature to
  the actual method, request path, and body before verification. This is the current
  external-agent authentication path; the gateway still permits its existing JWT or
  API-key paths when a signature is absent or invalid.
- Signing authority migration is underway. Newer long-lived callers can hold a
  reload-stable, owner-bound authority reference, while the compatibility
  `Arbor.Security.make_signer/2` closure remains for callers not yet migrated. The
  compatibility path keeps decrypted key material in the caller process, so it is
  not equivalent to an external signer or hardware boundary.

Authoritative code: [`Arbor.Security`](../../apps/arbor_security/lib/arbor/security.ex),
[`SignedRequest`](../../packages/arbor_kernel/lib/arbor/contracts/security/signed_request.ex),
[`SignedRequestAuth`](../../apps/arbor_gateway/lib/arbor/gateway/signed_request_auth.ex),
[`Identity.Verifier`](../../apps/arbor_security/lib/arbor/security/identity/verifier.ex),
and [`Reload-Stable Signing Authority`](../../.arbor/decisions/2026-07-11-reload-stable-signing-authority.md).

### Gateway MCP session binding

`ExMCP.HttpPlug` stores a principal with each `/mcp` session. Every later GET/SSE,
POST or DELETE that presents the session's `mcp-session-id` must resolve to the same
principal; otherwise the plug answers 404 (`Session not found`), replays nothing and
leaves the owner's stream open. `Arbor.Gateway.Router.mcp_principal_id/3` resolves the
principal:

1. the `agent_id` assigned by signed-request or JWT authentication;
2. otherwise `apikey:<sha256-hex>`, the fingerprint of the API key that
   `Arbor.Gateway.Auth` accepted.

A request with neither is refused; it never gets an unbound session. The binding
protects the transport session only. Tool authorization is a separate check, made on
every call against the caller's own identity.

Authoritative code: [`Arbor.Gateway.Router`](../../apps/arbor_gateway/lib/arbor/gateway/router.ex)
and [`Arbor.Gateway.Auth`](../../apps/arbor_gateway/lib/arbor/gateway/auth.ex). For
clients: [External MCP client](./EXTERNAL_MCP_CLIENT.md#session-binding).

### Capabilities, delegation, and revocation

Capabilities are signed, principal-scoped grants for resource URIs. The security
facade supports:

- grant, lookup, expiration, time bounds, usage/rate constraints, and optional
  session/task scope;
- Ed25519 capability signatures and verification;
- signed delegation records with constrained delegation depth and a verifiable
  delegation chain;
- direct revocation, principal-wide revocation, session/task cleanup, and cascade
  revocation of delegated children; and
- persistent capability storage when the configured backend is enabled, with
  in-memory-only operation possible by configuration.

Authorization is not just a string comparison. The URI registry, identity status,
capability store, scope, delegation chain, time constraints, approval constraints,
and relevant taint/egress checks participate in the decision. Production configuration
requires signed capabilities and enables strict identity and policy settings.

Authoritative code: [`Arbor.Security`](../../apps/arbor_security/lib/arbor/security.ex),
[`Capability.Signer`](../../apps/arbor_security/lib/arbor/security/capability/signer.ex),
[`CapabilityStore`](../../apps/arbor_security/lib/arbor/security/capability_store.ex),
and [`config/prod.exs`](../../config/prod.exs).

### Granular trust policy

The current trust model is **granular policy**, not a scalar trust score or a band of
trust tiers. A profile has a baseline and URI-prefix rules. Rules use
segment-boundary-aware longest-prefix matching and resolve one of four modes:

- `block`: deny;
- `ask`: require confirmation;
- `allow`: proceed with notification semantics handled by the caller; or
- `auto`: proceed without an approval prompt.

The effective decision is the most restrictive combination of the profile rule,
system security ceiling, optional model constraint, and taint-derived restriction.
A rule about a path applies to the file under every name that leads to it. A
capability that Trust grants under `ask` is marked, and the security kernel and
FileGuard refuse it until a person has approved the use at hand.

A person can freeze the trust of an agent, on its page in the dashboard or with
`mix arbor.trust.freeze`. `allow` and `auto` count as `ask` from then on, until a person
lifts the freeze, and a step that cannot ask is refused. The agent can still think, use
its own memory and call its model. A freeze does not stop a command or a coding worker
that is running, and it does not reach code that checks an explicit capability with the
security kernel alone: messages to another agent, spawning agents, memory requests over
the Gateway, sandboxes and signal subscriptions. Nothing freezes an agent automatically
today; the circuit breaker exists, but no part of Arbor feeds it.

An agent that has read a web page or an incoming message asks more for 24 hours. While it
works alone (a heartbeat, a stored plan, a tool loop in a pipeline), `allow` and `auto`
count as `ask` for sending something out, starting a process, spending money or changing
an identity. Reading more of the web needs no question. A heartbeat goes on while a
person is asked, and the call runs once after a yes. This does not cover an instruction
that stays in the agent's memory for longer, what a coding agent or a shell command
reads by itself, or a later step of a pipeline that its author fixed.

Trust policy can also resolve egress standing per destination tier. A capability may
refine an ask only when its egress constraints cover the resolved tier and destination.

The old scalar tier model, including language such as `untrusted` through
`autonomous` as a progression or a 0-100 authorization score, is retired. Taint levels
such as `trusted`, `derived`, `untrusted`, and `hostile` remain a separate
information-flow classification; they are not trust tiers.

Use [`Arbor.Trust`](../../apps/arbor_trust/lib/arbor/trust.ex),
[`Policy`](../../apps/arbor_trust/lib/arbor/trust/policy.ex), and
[`ProfileResolver`](../../apps/arbor_trust/lib/arbor/trust/profile_resolver.ex) for
the current model. The retirement rationale is recorded in
[`finish-retiring-trust-tiers.md`](../../.arbor/roadmap/5-completed/finish-retiring-trust-tiers.md).

### FileGuard and path containment

`Arbor.Security.FileGuard` is an authorization layer for filesystem capabilities. It
combines capability lookup with safe-root resolution, traversal rejection, symlink or
junction containment, file-pattern and exclusion constraints, and depth limits. It
refuses a path that a blocking reflex protects, such as a credential file in the home
directory, whatever the grant. It does not read trust rules; its callers do.

The security facade integrates FileGuard into filesystem authorization in two ways:

- when a caller supplies `file_path`, the concrete path is normalized and checked
  against the matched capability; and
- for a path-bearing `arbor://fs/...` URI without `file_path`, the URI path is
  normalized against the capability root as defense in depth.

Failures in this binding path fail closed. `SafePath` is also used by authorized run
workdir checks and other workspace boundaries. This protects the path decision; it
does not turn a process with unrestricted host privileges into a filesystem sandbox.

Authoritative code: [`FileGuard`](../../apps/arbor_security/lib/arbor/security/file_guard.ex),
[`Arbor.Security`](../../apps/arbor_security/lib/arbor/security.ex), and
[`SafePath`](../../apps/arbor_kernel_runtime/lib/arbor/common/safe_path.ex).

### RunAuthorization and immutable execution identity

Authorized Engine runs can carry a `RunAuthorization` that binds:

- execution principal, caller, author, task, and session IDs;
- canonical workdir and filesystem identity;
- source graph hash and compiled graph hash.

When the caller supplies a validated execution manifest, the same authorization
also binds the JSON-clean manifest and digest plus exact action, handler, and
node-module indexes. Authorized runs without a manifest retain the identity,
workdir, and graph bindings but do not acquire those exact implementation indexes.

The binding is digest-checked, inherited by child graphs as a restricted subset, and
verified on checkpoint/resume. Authorized graph nodes cannot replace the principal or
adapt the graph. Workdir identity is rechecked so a path replacement is not silently
accepted. Signing authority itself stays in trusted runtime options rather than the
checkpoint projection.

This is an execution identity and code-binding control. It does not prove that the
BEAM process, the operating system, or every un-authorized legacy run is uncompromised.

### In-VM code evaluation

Host `Code.eval_string` / `Code.compile_string` of untrusted input is refused.
Agent eval goes through `Arbor.Sandbox.authorize_eval/4` (Dune). The closed
inventory of remaining host loaders, with justifications and Hysun flags, is
[`docs/security/code-eval-inventory.md`](../security/code-eval-inventory.md).

Authoritative code: [`RunAuthorization`](../../apps/arbor_orchestrator/lib/arbor/orchestrator/engine/run_authorization.ex),
[`ExecutionManifest`](../../apps/arbor_orchestrator/lib/arbor/orchestrator/coding_plan/execution_manifest.ex),
and [`DOT pipeline guide`](./DOT_PIPELINE_GUIDE.md).

### Taint and egress gates

Arbor tracks taint through action inputs and outputs and uses resolved security
classification rather than guessing from a URI name. When enforcement is enabled,
hostile taint is blocked at external egress. Untrusted taint is also blocked except
for a separately validated interactive disclosure capability bound to the exact
external-provider route. Ordinary capabilities and trust standing cannot make that
exception; an explicit policy block still wins. The disclosure authority does not
downgrade taint. The gate also considers destination tier:

- `on_host` and `none` are local and allowed;
- `on_premises` is allowed unless the operator enables
  `:arbor_security, :gate_on_premises_egress`;
- `external_provider` uses caller-supplied egress policy and may allow, ask, or block;
  missing/malformed policy defaults to ask; and
- `external_peer` remains allow at the policy tier, but the preceding external-taint
  checks still apply. It is not equivalent to complete peer-path disclosure coverage.

The gate is enabled in development and production configuration, while tests keep it
dark unless a test explicitly enables it. Production's default cloud-provider
standing is `allow`, so enabling the gate alone is not equivalent to denying all
external traffic. Operators can provision stricter per-agent egress modes and enable
on-premises gating. The pure gate also permits most destinations when enforcement
is disabled, with an independent explicit allowance required for recognized keyless
destinations. Enabling a gate and provisioning a capability do not by themselves
prove informed sensitive-data consent at every producer/consumer path.

Authoritative code: [`EgressGate`](../../apps/arbor_security/lib/arbor/security/egress_gate.ex),
[`Arbor.Trust.Policy`](../../apps/arbor_trust/lib/arbor/trust/policy.ex),
[`disclosure regressions`](../../apps/arbor_security/test/arbor/security/disclosure_egress_regression_test.exs),
[`config/prod.exs`](../../config/prod.exs), and the
[`interactive disclosure decision`](../../.arbor/decisions/2026-08-03-interactive-egress-disclosure-capability.md).

### Durable ownership, approval, and review

The coding workflow uses ownership boundaries below the graph:

- the Engine run process owns pipeline execution by default;
- `arbor_actions` owns monitored worktree leases;
- `arbor_ai` owns managed ACP sessions and keeps their PIDs private; and
- registries monitor owners and make cancellation and cleanup independent of happy-path
  finalizer nodes.

Public task and Engine context carry opaque or JSON-clean handles, not PIDs, functions,
or rich authority structs. Worktree cleanup removes only paths created by the lease;
reused or pre-existing worktrees are not automatically removed. Owner death, task
cancellation, and process loss have explicit cleanup paths, with durable retention
state for the coding workspace lifecycle.

Workspace teardown also observes dependency order. A one-shot owner that will delete
a task worktree first settles idle ACP pool sessions for the exact task and agent.
Settlement runs outside the pool GenServer, continues if its caller exits, and keeps
any unconfirmed live process tracked. The owner removes the workspace only after a
positive settlement receipt; busy or unconfirmed sessions retain the workspace and
surface cleanup failure. Normal same-task pool reuse remains unchanged.

Coding approval is not a generic "the operator saw some diff" flag. The reviewed commit
action binds approval to the inspected HEAD, a bounded worktree fingerprint, and, when
available, the exact committable tree OID. It rechecks those values after approval and
immediately before mutation. A fresh exact-resource signed request is minted for the
nested Git commit authorization. Denial and rework do not mutate Git.

The council review path is similarly bound to the reviewed task/worktree data and
review-cycle ledger rather than being a free-standing approval of arbitrary later
content. This is a workflow-specific control, not a claim that every Arbor action is
council-reviewed.

When a coding task creates a delegated worker, lifecycle code adds only the steering
and approval-answer capabilities scoped to that exact task or worker to the delegator.
Those grants are revoked when the task becomes terminal and do not authorize answers
for another principal's worker. The worker separately receives only the capabilities
needed for its reviewed task and workspace; it does not inherit the delegator's full
authority.

While an approval is live, its origin-node `InteractionRegistry.Authority` serializes
answer, abandonment, expiry, and owner timeout under one non-extendable deadline. The
Tracker entry is discovery data, not lifecycle truth, so a late answer loses once
timeout has won. This authority is currently volatile: authority or node restart fails
closed by making the request unanswerable, but it does not reconstruct or resume the
approval. Durable admission, terminal-state recovery, and failover remain planned.

Authoritative docs and code: [`Coding task dispatch`](./CODING_TASK_DISPATCH.md),
[`coding workflow execution boundaries`](../../.arbor/decisions/2026-07-09-coding-workflow-execution-boundaries.md),
[`ReviewedCommit`](../../apps/arbor_actions/lib/arbor/actions/coding/reviewed_commit.ex),
[`ReviewTree`](../../apps/arbor_actions/lib/arbor/actions/coding/review_tree.ex),
[`code-review-council.dot`](../../apps/arbor_actions/priv/pipelines/code-review-council.dot),
[`InteractionRegistry.Authority`](../../apps/arbor_comms/lib/arbor/comms/interaction_registry/authority.ex),
and [`durable interaction terminal authority`](../../.arbor/roadmap/0-inbox/durable-interaction-terminal-authority.md).

### Shell containment and ACP boundaries

Arbor has two intentionally different Shell execution modes:

- **Direct execution** is a trusted structured-argv primitive for childless commands.
  It pins executable and cwd identity, applies one deadline and output ceiling, tracks
  ownership, and requires containment exhaustion before timeout, cancellation, launcher
  failure, or owner loss becomes terminal. Agent-facing authorization rejects compound
  commands, wrappers, noncanonical executables, and nonempty ambient environments.
- **Spawn-capable execution** is a separate closed contract for Mix, compilers, and
  test runners that need descendants. It does not use a caller-selected backend or
  self-declared capability. The built-in Apple Container path performs preflight,
  admission, owner binding, closed-environment setup, no-network unit creation, and
  positive settlement before publishing terminal output. If a required guarantee or
  admission asset is missing, it refuses to start candidate work.

The direct launcher is not a substitute for descendant containment. A process group can
be escaped by `setsid`, so spawn-capable cleanup requires an OS-owned unit or an
equivalent proof of whole-unit exhaustion.

Darwin trusted-build has one reviewed residual: the host has no `fexecve`, so the
launcher verifies the already-opened Mix wrapper descriptor, re-opens that same
wrapper path with `O_NOFOLLOW`, verifies the new descriptor against the same
pinned identity, and only then `execve`s the wrapper under `sandbox-exec`. That
reopen does not apply to Hex archive entries or writable workspace roots; those
are hashed and checked through the `openat`/`O_NOFOLLOW` descriptor whose uid,
mode, type, and nlink were just validated. The residual does not skip the closed
environment, sandbox profile, or process-group exhaustion.

Authoritative code: [`Arbor.Shell`](../../apps/arbor_shell/lib/arbor/shell.ex),
[`Executor`](../../apps/arbor_shell/lib/arbor/shell/executor.ex), and
[`spawn-capable shell containment decision`](../../.arbor/decisions/2026-07-13-spawn-capable-shell-containment.md).

### Grok ACP private runtime and no-shell profile

The managed Grok ACP path creates a private Arbor runtime tree and a private `grok`
home with restrictive modes. It stages authentication only into that private home,
binds a verified Arbor agent profile, and overlays mandatory settings that disable
ambient MCP/configuration sources, hooks, telemetry, memory, subagents, and web
fetch. The overlay replaces security-relevant Grok variables but preserves unrelated
caller-supplied environment entries; it is not a complete environment allowlist.

The `arbor-no-shell` profile exposes native file tools and disallows terminal commands,
task/subagent controls, and task-output/kill controls. The launch command is checked
against the expected strict Grok command, including `--deny Bash(*)`, and the worktree
authority is verified before and during launch. This is a strong profile-specific
boundary, not a universal guarantee for every ACP provider or every manually launched
CLI.

Authoritative code: [`RuntimeHome`](../../apps/arbor_ai/lib/arbor/ai/acp_session/runtime_home.ex),
[`GrokSandbox`](../../apps/arbor_ai/lib/arbor/ai/acp_session/grok_sandbox.ex), and
[`ACP trust enforcement status`](../../.arbor/decisions/2026-07-06-acp-trust-enforcement-status.md).

### Distributed security signal caveat

Signals are normally fire-and-forget observability and must not be treated as the
execution lifecycle or authorization source of truth. There is a deliberate,
load-bearing exception in `arbor_security`: cluster-scoped security signals currently
carry distributed nonce, capability, and identity state synchronization.

Ordinary callers remain unable to subscribe to restricted `security.*` topics under
the capability authorizer. The nonce cache, capability store, and identity registry
instead use a narrow internal subscription path. The Signals bus verifies that the
caller PID is the configured, registered owner for a fixed role and exact event; it
does not accept wildcard or dotted event configuration. These subscriptions are bound
to and monitored with the owner process, survive a test/reset operation while the
owner is alive, and cannot be removed through the ordinary unsubscribe path by another
caller. Each security store fails startup when its required subscriptions cannot be
established. It monitors the bus, retries subscription after a bus restart with a
bounded backoff, and stops rather than continuing unsynchronized when recovery is
exhausted.

This closes the previously unwired subscription path, but it does not turn Signals
into a consensus protocol or durable security journal. Delivery and cluster
propagation remain asynchronous: a partition or simultaneous use of one nonce on two
nodes can create a window before peers observe the update. The registered-owner check
also assumes code inside the same BEAM is trusted; it is process ownership, not a
cryptographic isolation boundary. The signal transport must remain security-critical
until an explicit distributed synchronization mechanism replaces it.

Authoritative code: [`CapabilityStore`](../../apps/arbor_security/lib/arbor/security/capability_store.ex),
[`Identity.Registry`](../../apps/arbor_security/lib/arbor/security/identity/registry.ex),
[`SignalSync`](../../apps/arbor_security/lib/arbor/security/signal_sync.ex),
[`Arbor.Signals`](../../apps/arbor_kernel_runtime/lib/arbor/signals.ex), and
[`Signals.Bus`](../../apps/arbor_kernel_runtime/lib/arbor/signals/bus.ex).

### Stored security events

Arbor stores what its security checks decided: permitted and refused access, grants and
revocations, registered identities, changed trust profiles, questions to a person and the
answers. A question and its answer have the same ID (`proposal_id` and `request_id`), and
an answer names the person if it came from their signed-in session. If no answer follows a
question, it was withdrawn, nobody answered in time, whoever asked could not wait, or an
approval came to nothing because the workspace had changed.

An access counts as permitted only when the trust rules have agreed, not when the
capability allows it and a person still has to be asked. A refusal is stored if

- no grant covers the address,
- a trust rule blocks it, or trust is frozen,
- the data may not leave for the model or service that was chosen (`arbor://egress/<tier>`),
- a model call or a prompt for a coding agent holds something that is too sensitive for
  where it would go (`arbor://ai/sensitivity`),
- a person would have to be asked where nobody can be, as during a model call,
- somebody answers a question, or overrides the vote of a council, without the right to or
  without proof of who it is, or
- the security kernel refuses for another reason, for example because a limit is used up.

For a coding agent this covers its tools and the files that it reads and writes through
Arbor.

A refusal names whoever was claimed, so if the proof was missing or wrong it does not show
that this person tried. A model call that Arbor makes for no agent stands under `system`,
and an answer over Signal from a number that may not answer under `signal:<number>`.

Some calls may be made with a grant for the one task or agent, or with a general one. Arbor
then asks only for the addresses that a grant covers, so what the general grant permits
does not look refused. It does if there is a grant for the exact address that does not
permit the call, for example because its rate limit is reached or because it belongs to
another task. If there is no grant at all, the refusal names the exact address.

The database holds each event sealed with AES-256-GCM. Outside the seal stand only the
day, whether the event is a change or a check, a random ID and the time. The type, the
principal and the content are inside. A record that was copied to another place does not
open.

The key is derived from the master key, `~/.arbor/security/master.key`. Without that
file the events stay closed for good, like the stored signing keys. Keep a backup of it,
apart from the backup of the database: whoever has both can read everything.

An event counts as stored when it survives a restart. Two steps are refused without
that: applying a trust profile, and doing what a person approved, be it a call of an
agent, a tool of a coding agent such as Claude Code or Codex, or the adoption of a
commit. Everything else goes on. The log then has a line `security event not stored`
with the time and the type, and a `security_events_missed` record follows as soon as the
store works again.

`mix arbor.security.events` shows the events through the running node. An agent needs
`arbor://historian/query/security` to read them. A search that meets records which do not
open says so instead of leaving them out in silence.

The limits:

- Arbor deletes no old events, and nothing shows that somebody deleted some in the
  database.
- What a person decides inside a pipeline (`wait.human`) or about a design checkpoint is
  not among the events.
- Some parts of Arbor compare the rights of an agent with its request by themselves: who
  may run or resume a pipeline for somebody else, whose routine the scheduler runs, and who
  may start another agent. What they refuse stands only in the answer and in the node's
  log. The same is true of a notice that an agent may not add to a conversation, and of a
  model whose runtime cannot keep a private turn from changing the memory. A search does
  not tell which files it left out.
- Somebody who tries to grant, revoke or delegate a capability without the right to gets
  an answer, but the attempt is not stored. Nor is a refused look at the memory of an
  agent or at suggested trust rules on the dashboard, which asks again by itself.
- An answer that Arbor turns away before it checks the right to it is not stored: one from
  the terminal chat, where nobody can approve, one in a chat to a question of another
  conversation, one over MCP without a signed request, and a message over Signal that names
  no open question.
- Text that is too sensitive for the model that would compute its embedding is not stored
  as refused, because each entry of a memory and each search would leave an event. Nor is a
  call of the parts that use the model library directly: advisers who answer without tools,
  as for `mix arbor.consult`, the sorting of a memory search, and some evaluations.
- A request that Arbor cannot check is not an access, for example an action that does not
  exist or a command line with several commands.
- Propagated and audited taint is only sent to those who listen at that moment. So taint
  cannot be traced back through the stored events.
- Code that runs inside Arbor's BEAM can read the events, and so can anybody who can
  read the key file.
- Two other records have writers of their own and are not sealed: the
  [journal of capability changes](./DURABLE_CAPABILITY_MUTATION_AUDIT.md) in
  `security:authority_mutation:` and the record of authorized invocations in
  `security:invocation:`. They name principals and resources in plain text.
- Until December 2026 the events were written to the stream `security:events` in plain
  text. That stream takes no new events, and Arbor does not delete it.

Authoritative code: [`SecurityEvents`](../../packages/arbor_historian/lib/arbor/historian/security_events.ex),
[`AuditSeal`](../../packages/arbor_capabilities/lib/arbor/security/audit_seal.ex) and
[`Signals.durable_emit/4`](../../packages/arbor_signals/lib/arbor/signals.ex).

## Partial, Planned, or Unsupported Controls

The following boundaries are important because their names can otherwise sound more
complete than their current implementation.

### Signing and identity boundaries

- The reload-stable signing-authority broker is the intended owner of long-lived signing
  authority, but migration is staged. Legacy signer closures remain in some callers.
- The old four-layer external signer and hardware-backed key architecture is not
  implemented as a general Arbor deployment mode. There is no claim here that private
  keys are outside the BEAM, that a separate UID is mandatory, or that Secure Enclave,
  TPM, HSM, or cloud KMS integration is complete.
- Signed-request authentication is available, but Gateway intentionally passes through
  to other auth schemes when the signature is absent or invalid. Deployment policy must
  decide which schemes are acceptable on each endpoint.
- The Gateway has a single API key, so all its holders are one principal and can use
  each other's MCP sessions. There are no per-client keys: do not share
  `ARBOR_GATEWAY_API_KEY` between clients that must be kept apart.

### ACP authorization granularity

The ACP permission callback can route a tool request through trust policy and capability
authorization when the session is launched in the callback-enabled mode. It is not safe
to infer that from every ACP session: `permission_mode: bypass` intentionally skips the
callback and is prohibited for the reviewed coding-agent path. Callback authorization
is by tool name, and grants for coding agents name the tools exactly
(`Arbor.AI.acp_tool_uris/1`). Two kinds of request are also checked for their arguments:
a command has to pass the shell gate, and a file tool may not change a file outside the
session's directory, or read one there without the agent's own right to it. Both rely on
what the provider puts into the request; a file request that names no path is decided by
the tool alone, and a provider asks only about the uses its own rules send to Arbor.
Worktree isolation, tool allowlists, and the Grok no-shell profile therefore remain
necessary defense in depth.

Codex asks only about what its own sandbox does not allow; the sandbox limits writes and
the network, not reads. Arbor holds Codex to the mode in which these requests come to
Arbor. The modes in which Codex answers them itself are refused, unless the host sets
`config :arbor_ai, :codex_allow_builtin_approval_reviewer, true`. An edit that Codex asks
about is refused, because the request names no file. Wider permissions for its sandbox
are refused too, because they open as much as a command and the request names none.

Codex asks nothing about what its settings allow. The workers therefore have a settings
folder of their own (`Arbor.AI.AcpSession.CodexHome`) that shares only the login with the
operator's: no allow rules, MCP servers, plugins, hooks or connected apps. The settings of
a repository (`.codex`) are not used either, and an approval that Codex would keep as a
rule is never given.

### Egress and URI work

- `external_peer` ACP egress is classified and emits telemetry but remains advisory in
  Arbor 1.0; the accepted URI-classification decision deliberately defers universal
  enforcement while ACP endpoint coverage is completed.
- Full consolidation of all historical URI shapes and destination-specific coverage for
  every comms/ACP path remain tracked work. Classification and runtime destination
  resolution are the current enforcement direction.
- Egress enforcement depends on the caller supplying the resolved tier, taint, and trust
  standing to the security gate. The kernel does not derive an agent's trust profile by
  itself on every entry path.

### Spawn-capable platform work

- The spawn-capable API is deliberately unavailable when the production containment
  backend or its admission evidence is missing. A configured callback, arbitrary module,
  or legacy `spawn_backend` setting cannot reactivate it.
- On macOS, the implemented spawn-capable backend is Apple Container on macOS 26 or later
  with the reviewed signed 1.1.x CLI/API-server/plugin layout, pinned kernel,
  immutable local images, and a verified Linux/arm64 guest toolchain. The accepted
  live proof used macOS 26 and Apple Container 1.1.0; later accepted host versions
  still require the same admission evidence. Provisioning those assets is an
  operator prerequisite; code presence alone does not prove a host can execute this
  path. The [`Phase 6 live matrix`](../../.arbor/roadmap/3-in-progress/dot-orchestrated-coding-workflow.md)
  records the accepted host proof and its evidence digest.
- Native Linux validation is implemented through rootless Podman/OCI, a pinned
  root-owned Podman executable, immutable images, a reviewed dependency baseline,
  private build/workspace mounts and explicit network denial. The dedicated
  Debian 12 / amd64 factory exercised contained compile and owner-isolated tests
  on 2026-09-07/08. This is not support for arbitrary OCI runtimes or an automatic
  fallback to host execution. See [Software Factory](SOFTWARE_FACTORY.md) for the
  supported setup and admission prerequisites.
- Operator-owned validation-runtime documents are pinned to the current UID with
  restricted file permissions. Writable non-sticky ancestors are rejected even
  when root-owned; root-owned sticky shared directories such as `/tmp` remain
  usable, but do not relax target-file or user-owned ancestor checks. Admission
  and re-verification regressions run under both UID 0 and a non-root operator.
  An operator-only test image or successful source test is not activation of a
  changed live factory image or runtime configuration.
- Windows has path-containment handling for filesystem links/reparse-point behavior,
  but no supported Windows spawn-capable containment backend is claimed. The Windows
  shell-containment compatibility item remains open.

## Current Platform Support and Limitations

| Platform | Current position |
| --- | --- |
| macOS | Core Elixir security and direct childless Shell paths are the primary development surface. Spawn-capable admission accepts macOS 26 or later with Apple Container 1.1.x evidence and required locally provisioned assets; the accepted live proof used macOS 26 and Apple Container 1.1.0. Missing assets fail closed. |
| Linux | Native rootless Podman/OCI validation with pinned runtime/image/baseline and fail-closed admission. Debian 12 / amd64 factory compile and isolated test execution were observed on 2026-09-07/08. Native arm64 follows the same configured backend; this run is not a new arm64 qualification. |
| Windows | FileGuard/SafePath code accounts for Windows junction and reparse-point containment behavior. Native spawn-capable containment and equivalent whole-unit cleanup are not a supported Arbor platform mode. |

Platform support means that the relevant code path can run or fail closed; it does not
mean the same OS-level isolation primitive exists everywhere. Operators must verify
the actual runtime, signed assets, configuration, and authorization mode for the
deployment.

## Historical Target Architecture

The previous version of this document described a four-layer target:

1. a dedicated `arbor` service account;
2. an authenticated CLI-to-daemon RPC boundary;
3. a separate signer process holding the private key; and
4. hardware-backed signing through Secure Enclave, TPM, HSM, or cloud KMS.

That model remains useful historical rationale: a UID boundary protects against an
operator-shell compromise, an RPC boundary separates a CLI from daemon authority, a
signer process reduces the BEAM's access to raw keys, and hardware can protect keys
even from a compromised daemon or root-level insider. It is **not** the current Arbor
deployment architecture. The current implementation instead uses in-process security
facades, staged signing-authority migration, capability/trust policy, run binding, and
bounded Shell/ACP containment.

Likewise, early Arbor documents described progressive scalar trust tiers and scores.
Those terms are historical rationale only. As of the 2026-06-29 trust-policy retirement,
current design work must use profile baselines, URI-prefix rules, system ceilings,
capabilities, approval modes, and taint classification.

Do not use this historical section to infer that daemon RPC, external signer processes,
hardware keys, service-account installation, or scalar trust graduation are available
features.

## Related Authority

- [`docs/arbor-security-design.md`](../arbor-security-design.md) - action authorization
  risks and remaining hardening context.
- [`Agent security gates`](../../.claude/skills/agent-security-gates.md) - gate-by-gate
  operational checklist.
- [`CONTRACT_RULES.md`](./CONTRACT_RULES.md) - facade and dependency-boundary rules.
- [`Coding task dispatch`](./CODING_TASK_DISPATCH.md) - reviewed coding workflow contract.
- [`2026-07-13 spawn-capable containment decision`](../../.arbor/decisions/2026-07-13-spawn-capable-shell-containment.md)
  - platform admission and containment boundary.
- [`2026-07-06 ACP trust enforcement status`](../../.arbor/decisions/2026-07-06-acp-trust-enforcement-status.md)
  - callback-enabled ACP limitations.
