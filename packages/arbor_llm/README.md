# Arbor LLM

Bounded model clients, streaming, OAuth acquisition, tool loops and composable
call plugs, adopted from Arbor Main into an independent OTP package.

```elixir
{:arbor_llm, "~> 0.1.0"}
```

The public facades are `Arbor.LLM`, `Arbor.LLM.Payloads`, `Arbor.LLM.ProviderCatalog`,
`Arbor.LLM.ProviderRoutes`, `Arbor.LLM.Accounts`, `Arbor.LLM.Eval`, `Arbor.LLM.Fallback`,
`Arbor.LLM.DirectCompletion`, and
`Arbor.LLM.OpenCodeZen.ProbeAuthorization`; the public
host dispatch port is `Arbor.LLM.Dispatcher`, and the public multi-turn tool
entry point is `Arbor.LLM.ToolLoop.run/2,3`. Existing
`Arbor.LLM.Request`, `Arbor.LLM.Response`, `Arbor.LLM.Message`, and
`Arbor.LLM.ContentPart` are public data modules.
Other `Arbor.LLM.*` data, error and protocol module identities are preserved. The pure historical
`Arbor.AI.LLMError` and `Arbor.Orchestrator.ToolHooks` modules also belong to
this package; consumers continue using those names through their LLM dependency.

`Arbor.LLM.OpenCodeZen.Admission` is the public pure view of recorded OpenCode
Zen evaluation evidence. Its six operations are `new/1`, `admitted_ids/1`,
`rejected/1`, `record/2`, `well_formed_tool_call?/1`, and `show/1`. The view
does not read or write the catalog, acknowledge disclosure, or admit a request
to the provider. A passing tier 1 with no measured tier 2 failure is admitted;
an absent or skipped tier 2 is not a measured failure. The existing provider
performs its own catalog, disclosure, and dispatch checks.

`Arbor.LLM.OpenCodeZen.Catalog` is the public I/O entry point for that evidence.
`load/0` rereads the configured file and returns an empty admission view if it
cannot be read; provider dispatch still fails closed. `discover/0` asks the
relay for its current free-tier candidates instead of reading the local file.
`persist/1` writes evaluated admission evidence to the configured file; the
next load or provider dispatch check reads it again.
Callers use `Admission.admitted_ids/1` or `Admission.show/1` on the loaded view.

`Arbor.LLM.OpenCodeZen.DisclosurePrompt.prompt/0` is the public CLI path for
acknowledgement. It uses the configured host prompt to show the disclosure and
requires an active yes before saving the version-one acknowledgement. With no
prior valid acknowledgement, a missing or invalid host prompt fails closed.
Direct persistence and the test-only prompt overrides stay private.

`Arbor.LLM.OpenCodeZen.ProbeAuthorization` has eight operations:
`open/2`, `bind_heartbeat/3`, `unbind_heartbeat/2`, `activate_heartbeat/2`,
`heartbeat_ready?/1`, `delegate_worker/2`, `close/1`, and `validate/1`.
The host supplies `:arbor_llm, :opencode_zen_probe_authorizer` and decides
whether the calling process may open a session and for how long. With no valid
host port, lifetime, or liveness callback, `open/2` refuses. The host returns
an opaque liveness pin and rechecks the active identity, exact grant, and
public key before each model dispatch. A failed recheck drops the session and
its proofs; a call already sent to the provider may finish. A session pins
only its named model IDs for its owner; heartbeat services and their workers
require an explicit owner binding and ready transition. Handles expire and
are dropped when the owner dies. The private session store and dispatch proofs
are not public API.

`Arbor.LLM.Payloads` handles complete external data through six operations:
`validate/2`, `decode_json/2`, `decode_json_numbers/3`, `unit_number?/1`,
`finite_number?/1`, and `decode_embeddings/2`. Supply keyword limits to narrow
the existing byte and structural ceilings. JSON decoding also validates nested
tool-argument JSON; tracked number lexemes support exact unit-interval checks.
Embedding decoding verifies each vector's original input index and returns
`{:ok, vectors, usage}`. These pure functions perform no inference or I/O.
The former Root payload helpers are retired; use this facade directly.

`Arbor.LLM.ProviderCatalog` is the provider-discovery facade. Its seven public
operations are `available/0,1`, `all/0,1`, `get_contract/1`,
`capabilities/1`, `loaded_models/2`, `classify/3`, and `refresh/0`. `available` returns
providers that passed their cached runtime checks; `all` also includes
unavailable providers and their check results for diagnostics. `refresh`
recomputes the default catalog.
Checks are cached for five minutes; an expired read can return the prior
entries while a background refresh runs. `loaded_models/2` queries a local
provider now, without using that cache. `classify/3` compares a configured
model id with loaded ids using the local provider's naming rules. Catalog calls
do not perform inference. Arbor's preprocessor selection and warning log live
in the Orchestrator host.

`Arbor.LLM.ProviderRoutes` separates registry identity from route readiness.
Its six operations are `registry_names/0`, `normalize/1`, `registry_member?/1`,
`ready?/1`, `status/1` and `ready_names/0`. Registry operations do not probe and
exclude subscription routes and configured external adapters. Readiness combines
exact catalogue names with locally ready `openai_oauth` and `xai_oauth` routes;
it does not normalize registry aliases or authorize a model effect. `status/1`
preserves `:unknown` for custom routes so fallback does not silently reroute them.

`Arbor.LLM.Accounts` owns local `health/1`, the exact-atom
`external_auth_payload/1`, `subscription_catalog/1,2`, and the six existing
OpenAI/xAI login operations. Health and subscription catalogue accept the existing
case-insensitive subscription route names, while readiness matches them exactly.
No token-store, credential receipt or refresh-ownership helper is public.
The fifteen former Root operations are retired. The complete migration table,
export list and preserved matching/error contracts are in
[`LLM_ROUTES_ACCOUNTS_BOUNDARY.md`](../../docs/arbor/LLM_ROUTES_ACCOUNTS_BOUNDARY.md).

OAuth login returns three public, redacted prompt data types:
`AuthorizationPrompt`, `LoopbackPrompt`, and `DevicePrompt` under
`Arbor.LLM.OAuth.Login`. Their deliberate accessors expose the authorization
URL, loopback flow handle, or device code and verification URIs. Pass an
authorization or device prompt directly to `Arbor.LLM.Accounts.complete_openai_login/3`
or `Arbor.LLM.Accounts.complete_xai_device_login/1`; the legacy string-handle forms still work.
The one-shot correlation handle is not shown by `inspect/1` or by a public
prompt accessor.

The canonical `:arbor_llm` application remains active. Its normal callback owns
`Arbor.LLM.Supervisor`, the OAuth pending and recovery-proof stores, and the
isolated loopback-listener supervisor. Package loading does not acquire an Arbor
Kernel Runtime, AI, Orchestrator, capability authority or product supervisor.

`Arbor.LLM.Fallback.run/3` runs an initial attempt through an ordered chain of
override maps. Callers supply `:do_call` and `:apply_override` callbacks; an
optional `:on_fallback` callback observes each actual fallback in the caller
process. The optional `:eligible?` callback can extend the default transient
error classifier exposed as `Arbor.LLM.Fallback.eligible?/1`. Ineligible errors
stop the chain, and skipped overrides do not call the provider. The facade has
exactly these two functions. `FallbackLoop` and `Retry` remain package-internal
implementation modules.

`Arbor.LLM.DirectCompletion.complete/1,2` takes an `Arbor.LLM.Request` and
returns `{:ok, %Arbor.LLM.Response{}}` or `{:error, reason}`. It forwards
unchanged to the library's ReqLLM adapter without selecting a configured Client
or its middleware. The adapter retains its deadline and response boundary; its
default pipeline performs dispatch and sensitivity checks. The caller supplies
the provider, model, messages, and any tool data in the request. A host still
supplies the egress and sensitivity policy required for a real transport.
The optional second argument carries an owner-bound OpenCode Zen probe session
for host-authorized evaluation; ordinary calls use `complete/1`.

`Arbor.LLM.Dispatcher` defines `dispatch/2` for a host implementation and
exposes `impl/0` and `dispatch/1,2` to callers. The host selects the
implementation with `:arbor_llm, :llm_dispatcher`; without a valid binding,
the wrapper returns `{:error, :llm_dispatcher_unavailable}`. This package
does not select a product dispatcher or start its host.

`Arbor.LLM.ToolLoop.run/2,3` takes a client, a request and optional run
options. It uses the configured host tool executor unless the caller supplies
one, and refuses tool dispatch without an available executor. Its
`:max_turns` option defaults to 50. The existing ToolLoop module identity
remains part of the stock tool-transport identity.

`Arbor.LLM.Message.new/2,3` stores a role, content, and metadata without
validation; the conventional roles are `:system`, `:developer`, `:user`,
`:assistant`, and `:tool`. Content is a string or a list of
`Arbor.LLM.ContentPart` maps. `Message.text/1` concatenates the text parts.
`ContentPart` supplies text, image, audio, document, tool-call, tool-result,
and thinking constructors. Its `*_base64` constructors expect already encoded
data, and its `*_file` constructors store paths. `ContentPart.normalize/1`
reads local attachment URLs beginning `/`, `./`, or `~/` when possible;
other relative paths remain URLs. `Message.text/1` may also read those files
while normalizing content. No constructor selects a product policy or provider.

`Arbor.LLM.RequestTimeoutError` is the public typed deadline failure. A
deadline-bound call may return it in `{:error, error}`, and consuming a timed-out
stream may raise it. `exception/1` records the caller's optional `:timeout_ms`;
an integer value is appended to the default or supplied message. Constructing
the exception does not enforce a deadline.

`Arbor.LLM.Eval` provides the evaluation catalogue and readiness observations:
`subject/1`, `subject_names/0`, and `preflight/1,2`. Lookup uses exact symbolic
names; `subject_names/0` returns `["llm"]`. Exact subscription routes use local
account health without OAuth refresh. Other routes use the existing cached
catalogue, whose cold or forced availability checks can make bounded HTTP
probes. This API does not request inference, admit a model effect, or prove
operator identity. Successful preflight is a readiness observation, and can
become stale. The old Root evaluation names are retired; see
[the migration and cutover contract](../../docs/arbor/LLM_EVALUATION_BOUNDARY.md).

`Arbor.LLM.Eval.Subject.run/1,2` implements the `Arbor.Eval.Subject` contract
for the symbolic name `"llm"`; `Arbor.LLM.Eval.subject("llm")` returns that
module. It accepts a prompt string or prompt map, chooses the configured
provider or an explicit `Arbor.LLM.Client`, and supports fail-closed named
fixture replay. Its existing defaults are `"lm_studio"` for `:provider`, an
empty `:model`, a 60-second timeout, and a 16 MiB output ceiling. The
Orchestrator compatibility wrapper still delegates to the same module.

The first-party runtime dependencies are Kernel, Support and OAuth.
Capabilities and Signals are compile-only test dependencies so the import
guard can check both packages. ReqLLM, LLMDB and the HTTP libraries are public package
dependencies. Existing streaming, request deadlines, response budgets,
cancellation and typed failure behavior are retained.

## Budget for paid calls

A call that costs money is refused until the host sets an amount above zero, in
US dollars: `ARBOR_LLM_USAGE_BUDGET_USD`, or

```elixir
config :arbor_llm, Arbor.LLM.Plugs.Usage, default_max_cost_usd: 20.0
```

The refusal is `{:error, {:budget_not_configured, message}}`, or
`{:error, :budget_exceeded}` once the amount is used up. Local models at a private
address, the keyless free tier, subscription logins and recordings are exempt.

A call counts from the moment it is let through, first with an estimate and then
with the tokens that the provider reports. `Arbor.LLM.Plugs.Usage.Budget` describes
the estimate, the accounts, the limits for one agent or API key, which addresses
are private, and what is not counted. The running `:arbor_llm` application keeps
the count in memory. `Arbor.LLM.budget_notice/1,2` returns the sentence to show a
person when a call would be refused.

## Host composition

The host explicitly selects sensitivity policy and classification, invocation
auditing, tool execution, dispatch, provider extensions and product observation.
Required admission failures remain closed; missing configuration is not evidence
of permission. In particular, a standalone consumer must provide its own trusted
egress policy before an actual model transport can run. Product wiring belongs
to Arbor's host and the existing AI/Orchestrator owners, which depend on this
package rather than becoming package dependencies.

The `:tool_invocation_auditor` host port supplies `run/2` around each tool
dispatch; only an explicit `:disabled` setting bypasses it. Stock transport
qualification reads `execution_policy_snapshot/0` from the separate
`:tool_invocation_audit_policy` host port and requires the canonical Capabilities
invocation facade and security policy provider. Arbor binds both ports in its
product configuration.

Typed steering uses the canonical Kernel taint contract by default. A host
can set `:steering_taint_provider` under `:arbor_llm` to supply
`for_llm_output/1` and `propagate_taint/1`. Arbor supplies its configured
Signals taint provider.

OAuth acquisition uses the existing public OAuth package. Callers own its HTTP
pool lifetime. Credential storage and OpenCode disclosure acknowledgements have
explicit `:arbor_llm` path settings; qualification consumers must use private
paths without changing the user's home directory. No credentials are required
to load the package or run its isolated local protocol fixtures.

The packaged `priv/opencode_zen/admission.json` is the existing recorded model
admission evidence. The provider's disclosure acknowledgement and the actual
transport admission checks remain required; moving the evidence grants no
additional endpoint or model authority.

## Building and qualification

In the Arbor checkout Mix resolves Kernel, Support, OAuth, Capabilities and
Signals from literal sibling paths at build time, using Mix's default
dependency environments. Capabilities and Signals are marked `runtime: false`.
Third-party dependencies use version requirements. Run `../../bin/mix deps.get`
and `../../bin/mix test` from `packages/arbor_llm` to use its own lockfile and
configuration.

The package enables strict alias-aware Boundary compilation. Owning tests and
security regression tests remain alongside the implementation. Adoption and cold
consumer receipts record the exact source, test and runtime qualifications for
a reviewed revision; this README does not substitute for those receipts.

The published payload contains `lib`, `priv`, `mix.exs`, this README and the MIT
license. Tests, configuration, qualification fixtures and source-map evidence
are excluded. Publication requires a separate explicit decision.
