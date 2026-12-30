# LLM route observation and subscription accounts boundary

Design for the reference cleanup after Payloads, based on
`4b7e883fd54a62bdf4b4a024474528db806a62c1` (2026-12-29). This changes API
ownership and names, preserving existing runtime bodies. The export list below
is the public surface; implementation helpers remain private.

## Named exports and counts

Add exactly `{LLM.ProviderRoutes, []}` and `{LLM.Accounts, []}` to the existing
strict list. Leave ProviderCatalog's seven operations and nine arities intact.
Keep the existing three public Login Prompt exports. Keep OAuth, Login,
ModelCatalog, ProviderRegistry and LoopbackFlow unexported.

| Old Root operation | Canonical public operation |
| --- | --- |
| `known_providers/0` | `ProviderRoutes.registry_names/0` |
| `normalize_provider/1` | `ProviderRoutes.normalize/1` |
| `known_provider?/1` | `ProviderRoutes.registry_member?/1` |
| `provider_available?/1` | `ProviderRoutes.ready?/1` |
| `provider_route/1` | `ProviderRoutes.status/1` |
| `available_providers/0` | `ProviderRoutes.ready_names/0` |
| `oauth_health/1` | `Accounts.health/1` |
| `oauth_external_auth_payload/1` | `Accounts.external_auth_payload/1` |
| `oauth_model_catalog/1,2` | `Accounts.subscription_catalog/1,2` |
| `start_openai_login/0,1` | `Accounts.start_openai_login/0,1` |
| `complete_openai_login/3` | `Accounts.complete_openai_login/3` |
| `start_openai_loopback_login/0,1` | `Accounts.start_openai_loopback_login/0,1` |
| `await_openai_loopback_login/1,2` | `Accounts.await_openai_loopback_login/1,2` |
| `start_xai_device_login/0` | `Accounts.start_xai_device_login/0` |
| `complete_xai_device_login/1` | `Accounts.complete_xai_device_login/1` |

After the subsequent [evaluation surface move](LLM_EVALUATION_BOUNDARY.md),
the current target is Root **28 names / 33 arities** and Eval **three/four**.
The original route/account cutover left Root at 31/37. ProviderRoutes remains
**six/six**; Accounts **nine/13**; ProviderCatalog
unchanged **seven/nine**; Payloads unchanged **six/six**. Freeze the complete
function/arity lists in guards. There are no extra public helpers or Root
forwarding aliases. Private helpers use `defp`.

## Provider sets and observation contract

There are three different sets. Do not merge their membership rules:

- **Registry names:** `ProviderRegistry.list/0`'s cloud, local, keyless and
  implicit Client-adapter names. This list does not include configured external
  adapters or the two subscription OAuth routes.
- **Catalogue names:** existing ProviderCatalog entries, including configured
  external adapters. These operations do not add subscription OAuth routes.
- **Subscription route names:** `openai_oauth` and `xai_oauth`.

Readiness is the union of available catalogue names and locally ready exact
subscription route names. It is an observation for selection and fallback,
not authorization, identity proof, a guaranteed future dispatch, or a coherent
atomic snapshot across all providers. Preserve existing cache and observation
timing, including the catalogue's five-minute TTL.

| ProviderRoutes operation | Input/matching | Set and result | Refresh/probe behavior |
| --- | --- | --- | --- |
| `registry_names/0` | No input | Registry-name string list, unchanged ordering | No refresh, network or credential check |
| `normalize/1` | Atom or string; the existing Registry alias table only; unknown strings unchanged | Canonical provider-name string; unsupported types retain current `FunctionClauseError` | No refresh/probe |
| `registry_member?/1` | Same Registry normalization, no route-only OAuth normalization | Registry membership boolean; unsupported input errors unchanged | No refresh/probe |
| `ready?/1` | Non-nil atoms become strings; binaries are tested without downcasing or Registry alias folding; other values false | Exact subscription strings use local health status `"ready"`; other strings use exact catalogue membership; raises/catches become false | Catalogue may refresh/probe as today; OAuth health does no network/refresh |
| `status/1` | Same atom conversion and exact string handling | `:available` if ready; else `:unavailable` for either canonical subscription name or a name found in catalogue `all/0`; else `:unknown` | Same existing catalogue observations and failure handling |
| `ready_names/0` | No input | Sorted unique union of available catalogue names and the two exact subscription names whose health is ready | Catalogue failure becomes an empty catalogue contribution; subscription observations remain local |

`status/1` is a readiness classification, not route resolution. Its private
catalogue-membership helper preserves both map and tuple entry forms and
false-on-rescue/catch. Do not substitute Registry membership: existing catalogue
failures can result in `:unknown` even for a Registry name. Preserve that behavior
and the caller's rule that unknown custom-adapter routes are not rerouted.

ProviderCatalog remains the metadata/capabilities surface:

| Existing catalogue operation | Existing inputs/set/result | I/O/cache |
| --- | --- | --- |
| `available/0,1` | Existing keyword options; catalogue-only `{name, capabilities}` tuples | Existing cache refresh/probes |
| `all/0,1` | Existing keyword options; catalogue-only status entries including unavailable/external adapters | Existing cache refresh/probes |
| `get_contract/1`, `capabilities/1` | Existing exact binary catalogue key; `{:ok, value}` or `{:error, :not_found}` | Existing cache refresh/probes |
| `loaded_models/2` | Existing provider/endpoint inputs; unchanged bounded live inventory result/errors | Separate live query, not the catalogue cache; no inference |
| `classify/3` | Existing provider/model/loaded-ID inputs; unchanged status result | Pure classification |
| `refresh/0` | Refresh existing registry and configured external-adapter entries | Existing refresh/probes |

Update the existing catalogue module description from an unqualified single
source for all available providers to its actual catalogue/capability role.
Do not change any catalogue operation body or broaden its provider set.

## The three OAuth matchers remain different

1. `Accounts.health/1` and `subscription_catalog/1,2` retain private OAuth's
   current `route_only/1`: valid bounded binary names are downcased before the
   two canonical route names are matched; atom handling and invalid-input errors
   are unchanged. Mixed-case `"OpenAI_OAuth"` remains accepted. Bare `xai`,
   `grok` and the broader `OAuth.route/1` aliases remain rejected. Do not replace
   this with a new case-sensitive public guard or the broader alias resolver.
2. ProviderRoutes readiness/status retains Root's non-nil atom-to-string and
   then exact canonical OAuth-string check. No downcase and no Registry alias
   fold is introduced. Uppercase strings stay on the existing catalogue/unknown
   path. Listing readiness retains exactly the two current canonical strings.
3. `Accounts.external_auth_payload/1` keeps Root's exact atom `:xai_oauth`
   clause. Strings, mixed-case atoms and every other value return the existing
   `{:error, :unsupported_oauth_external_auth_route}`.

## Account contracts and credential boundary

Accounts exports exactly the nine names/13 arities in the migration table.
No access_token, credential_receipt, publish_arbor_owned, provenance, store-path,
configured?, private available?, token-store or other OAuth helper is exposed.
The existing private admission/ownership checks remain on the same call path.

- `health/1`: delegate to the same private OAuth health implementation. Preserve
  the closed `Arbor.Contracts.LLM.OAuthHealth` result and errors, including the
  permitted owner/origin/source enum metadata and generation. It proves local
  liveness, not account/operator identity, and contains no token, account ID,
  token hash, filesystem path or expiry timestamp. No network/refresh occurs.
- `external_auth_payload/1`: preserve exactly the existing bounded JSON binary
  with only access_token and expires_in for the admitted atom route; no refresh
  token, credential receipt or broader ownership material crosses the facade.
- `subscription_catalog(route, opts \\ [])`: preserve the Root public head,
  `when is_list(opts)` clause and bare `{:error, :keyword_options_required}`
  non-list result. Only an admitted list reaches ModelCatalog.fetch/2. Its own
  closed failures, forbidden-option checks and before-credential/network ordering
  stay unchanged; do not flatten them into a new error shape.
- OpenAI start/manual completion: same closed redirect selector options,
  :port_1455 default and :port_1457 alternative, rejection order, AuthorizationPrompt
  or legacy handle completion, PKCE/state checks and one-shot `:ok` completion.
- OpenAI loopback start: same listener binding before URL disclosure, existing
  LoopbackPrompt and supervised opaque flow ownership. No listener/host changes.
- OpenAI await: accept both existing LoopbackPrompt and opaque LoopbackFlow values,
  preserving their module names. Flow ID extraction and `:invalid_loopback_flow`
  remain; the sole `:timeout_ms` option retains its 600,000 ms default, positive
  integer validation and current errors. Success is this flow's own completion
  health snapshot, not an unrelated global-ready observation. Keep LoopbackFlow
  private and unexported; normal clients carry the opaque value from their prompt.
- xAI device start/completion: preserve DevicePrompt or legacy handle acceptance,
  issuance-anchored polling limits, token/handle ownership, one-shot completion,
  returned errors and existing bounded/redacted inspection.

## Internal ownership, identity and documentation

- ProviderRoutes owns the moved private `known_catalog_provider?/1` helper.
  Its subscription-readiness clause calls private `OAuth.health/1` directly
  after the exact string guard, preserving `"ready"` comparison and false-on-
  failure handling. Accounts independently delegates to the same private health
  implementation. No ProviderRoutes-to-Accounts dependency or cycle is needed.
- Registry observations delegate directly to Registry.list/normalize/known?.
  They must not be reimplemented through catalogue lookup, readiness or network.
- Move every old public head, default, guard, clause, catch/rescue and wrapper
  result, changing only the target names, local references and ordinary aliases.
  Update remaining Root internals to the named owners; no retired Root call remains.
- Update Root/README examples and the existing Login and await documentation that
  names retired Root APIs. Engine executable AST stays unchanged. Byte changes
  to an engine file are permitted only for those doc attributes/links and must
  be independently shown to be documentation-only; other engine bytes stay protected. The sole configuration edit is the
  equivalent configured MFA migration recorded below; all other config stays
  byte-identical. Keep all contracts, Prompt/LoopbackFlow module names, handle/store
  identities, return shapes and process ownership unchanged.
- Before retirement, inventory production, internal, test, capture, configured
  dispatch, CLI, docs and durable/serialized references for every old MFA. If a
  persisted Root MFA/capture is found, hold retirement until its original behavior
  has an explicit compatible path; do not hide a data/envelope migration here.
- Root's implementation fingerprint changes. Preserve fail-closed qualification
  matching and document fresh deployment qualification owed. No live pins,
  paid probes, credentials or stored user data are changed by this slice.

## Production callers and validation

The pinned dev import table identifies Root known_providers from Orchestrator
LlmRouting.Sensitivity; known_provider? from Actions.Agent.SpawnWorker;
normalize_provider from Actions.AI, Actions.Agent.SpawnWorker,
AI.Backends.OpenAIEmbedding and AI.UnifiedBridge; provider_route from Orchestrator
CodingPlan.ReviewPanel and Handlers.LlmHandler; external auth payload from
AI.AcpSession.RuntimeHome; and model catalogue from AI.ProviderModelCatalogRefresh.
Zero other measured static production imports do not prove the other arities unused.

First capture intended red compiled export/import regressions, then migrate all
callers/tests atomically. Retain original assertion inputs, outputs and failures.
Add set/matcher regressions for mixed-case health versus exact readiness, Registry
aliases versus readiness, external adapters, unavailable versus unknown routes,
catalogue failure, forbidden OAuth aliases, non-list public option precedence,
prompt/legacy handles and LoopbackFlow await. Prove identity operations do not
probe. Assert exact facade exports and private credential helpers' nonexposure.

Verify transferred AST/arguments/defaults/errors after reversing only route and
alias edits. Force LLM manifests, run strict dev/test builds, canonical owning
suite, actual dependent app suites including Voice, guards, census, committed
coupling, format and scoped lint. Require a fresh Grok full-diff review of the
final committed implementation before any local merge. No new dependency, lock,
startup, timeout, budget, sensitivity, endpoint, authorization, provider-selection
or product/standalone default is part of this design.

This design supplies no implementation, test, merge, policy or physical-adoption
credit. Actual validation and fresh source review are required for this slice.


## Complete caller inventory and composition migrations

The tracked source inventory adds paths not represented by ordinary BEAM imports:

- `Arbor.AI.ProviderRouteReadiness` captures the health reader in its struct
  default and `init/1`. It is volatile GenServer state; its public status is a
  bounded JSON-clean projection. It does not serialize or persist the reader.
- `Arbor.AI.Runtime.RouteInputAssembler` selects a health reader locally and
  immediately applies it while constructing observations; the function is not
  included in the resulting observation envelope.
- `Arbor.LLM.Eval.ProviderResolver` calls health internally. It moves to Accounts
  without changing its error handling or admission semantics.
- `Mix.Tasks.Arbor.Login` constructs local `Function.capture/3` values and remote
  RPC closures dynamically. The module target moves from Root to Accounts and
  the selected `:oauth_health` operation becomes `:health`. Its injected
  `:oauth_health` option key, CLI syntax, RPC budgets and result processing do
  not change. These closures are invocation-local, not checkpoint data.
- `Arbor.Actions.Agent.SpawnWorker` uses a module attribute and a local variable
  to call registry operations; its target and two method names migrate together.
- Consensus reads `:provider_route_mfa` from application config at call time.
  The product's sole default changes from `{Arbor.LLM, :provider_route}` to
  `{Arbor.LLM.ProviderRoutes, :status}`. This is a composition target migration
  to the moved, AST-equivalent body; route behavior, fallback order, opt-outs and
  the standalone nil default remain unchanged. No Consensus dependency is added.
  The Council setup documentation follows this exact target change.

This inventory corrects V2's over-broad assertion that all configuration bytes
could remain unchanged. No other configuration change is authorized. Regression
coverage must pin the configured MFA and both local/remote CLI targets, alongside
ordinary imports and external captures. The source scan covers all tracked text
and all fifteen retired names, with compiler imports supplying the measured
ordinary caller set. It does not prove arbitrary computed dispatch or external
user data absent. No persisted Root MFA, stored function, envelope or checkpoint
reference was found in the tracked sources. Existing live processes must restart
when deploying this pre-release API migration; this is not a hot-code upgrade.

`adoption-source-map.json` and platform inventory descriptions are historical
records of prior source/tests, not executable callers. They are not rewritten to
make this extraction pass. All current executable callers, active documentation
and tests migrate atomically; private engine functions with the same names keep
their names and identities.
