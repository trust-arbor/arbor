# Arbor Capabilities

`arbor_capabilities` owns capability authorization, cryptographic identity,
revocation, signing and receipt authorities, durable authority stores, and the
complete authority supervision tree. Its canonical OTP application and
configuration namespace is `:arbor_capabilities`. Existing `Arbor.Security.*`
public module identities are preserved.

The package depends on the public Kernel contracts, Custody, Support and OAuth
libraries. It does not depend on KernelRuntime, Signals, Historian, Persistence,
Trust or another product host. OIDC protocols are an optional, caller-composed
`arbor_capabilities_oidc` provider. Configured OIDC policy remains authoritative
when that provider is absent or unavailable, so provider failure cannot enable
local-human admission.

## Ownership and configuration

The real OTP callback is `Arbor.Security.Application`. The historical
`Arbor.Security.Supervisor`, child IDs, ETS names, persistent-term identities,
signed domains and durable wire formats remain stable. A host must not start a
second copy of the authority tree.

Standalone consumers leave `:runtime_host` unset or set it to `nil`. The closed
local runtime configuration is `[start_profile: :full]` or
`[start_profile: :activation_only]`. A full standalone start omits the product's
HTTP provider gate and preserves the authority foundation, hydration, readiness,
downstream startup order and partial-start cleanup.

Configure an absolute `:authority_state_root` and an independent absolute
`:revocation_ledger_path` when using durable stores, a private `:master_key_path`,
and the required explicit `:signing_key_owner_roles`. The package supplies no
checkout-relative authority root or implicit product providers. Ephemeral test
consumers may explicitly select `storage_backend: nil`,
`audit_journal_mode: :ephemeral` and `system_authority_mode: :ephemeral`.
Configure the session-token secret using the existing
`Arbor.Security.SessionToken` contract before starting the application.

Full startup requires the internal `:system_authority`, `:signing_broker` and
`:channel_broker` roles plus the closed `:scheduler_owner`, `:trust_grant_owner`
and `:system_lifecycle_owner` descriptors. Each role specifies its application,
exact supervised path, registered name and purposes. Unused external roles may
name dormant owners; operations remain denied while those owners are absent.
The required `:approval_receipt_issuer_owner` descriptor similarly specifies
`:application`, `:path` and `:registered_name` for the exact supervised approval
issuer. A dormant descriptor permits broker startup without admitting an issuer;
it supplies no fallback authority.

Product integration selects one trusted static `:runtime_host` module implementing
`Arbor.Security.Contracts.RuntimeHost`. Its preparation runs before authority
claims or freezes. It supplies the bound boot profile and the existing provider
gate startup operations. Invalid, unavailable or crashing configured hosts fail
closed; they never select standalone fallback. Standalone boot-profile reads
return `{:error, :not_bound}`.

Optional audit, consensus, interaction routing, signal and other ports require
explicit trusted configuration. Their concrete adapters belong to the caller.
The public root has a strict independent Boundary and preserves historical
authority module identities. `SigningAuthorityBroker`, `ChannelAuthorityBroker`
and `Store.JSONFile` remain exported configuration interfaces. The URI registry
implementation is private; catalog callers use `Arbor.Security.UriCatalog`,
while `Arbor.Security.uri_registered?/1` remains the authorization predicate.
OIDC browser operations use the exported `Arbor.Security.OIDC` facade.
Native conversation notice publication uses the exported
`Arbor.Security.Notices` facade. Its broker and worker custody implementation
remain private.
Scoped notice reads build their closed payload for signing through
`Arbor.Security.Notices.read_request_payload/4`; admission remains with
`Arbor.Security.with_authenticated_conversation_notice_read/5`.
Consumers read the host's selected Security settings through the exported
`Arbor.Security.Configuration` view. It exposes the identity, signing,
delegation and constraint enforcement predicates; invocation audit mode;
the frozen authority root and revocation-ledger path; and the validated
signing-key owner roles. The view preserves the existing results and frozen
claims. `Arbor.Security.Config` still owns configuration and freezing inside
the Security host but is no longer a production Boundary export. Consumers
that previously read these eight values from `Config` should call the
same-named functions on `Configuration`; configuration writes and freeze
operations remain host-owned.
`Arbor.Security.maybe_escalate/3,4` routes a previously admitted capability
through the configured approval provider without doing capability lookup or
authorization. `Arbor.Security.Escalation`, `Crypto`, `EgressGate`, and
`SupervisedOwner` are package implementation modules rather than production
Boundary exports.

Read persisted security event history through `Arbor.Security.Audit`:
`get_history/0,1`, `get_by_type/1,2`, `get_for_principal/1,2`, and
`get_recent/0,1`. These methods preserve the event-log adapter's results,
filtering, and order. The former direct `Arbor.Security.Events` query calls
move to `Arbor.Security.Audit`; `Events` is an internal event recorder and is
not a production Boundary export. The event-history queries are distinct from
the capability mutation audit journal and its delivery controls.

A host that stores security events seals them with
`Arbor.Security.seal_audit_record/2` and opens them with `open_audit_record/2`. The
key is derived from the master key and never leaves the package. The second argument
names the place of the record, for example its stream, its ID and its time: the record
opens there only. Without a master key both return `{:error, :audit_key_unavailable}`,
and no new key is made.

## Private-memory authority API migration

Use `Arbor.Security.MemoryAccess` for private-memory admission and provenance.
Its [complete 15-operation surface](../../docs/arbor/CAPABILITIES_MEMORY_ACCESS_BOUNDARY.md)
keeps the former root method names and arities, including receipt exchange,
engagement activation/checks, current read/write authorization, owner binding,
closure and purpose-specific record/source/goal/relationship attestation and
verification. Those fifteen methods are removed from `Arbor.Security`.

Hosts that used the root as Memory's `:private_memory_security` provider must
bind `Arbor.Security.MemoryAccess` instead. The ten provider callbacks and their
failure contracts stay the same; unbound Memory still has no implicit authority.
Caller PID custody, one-use receipt admission, revocation checks and persisted
signing-root identities are unchanged. Verification proves historical origin,
not current read authority or freshness. `PrivateMemory`, `DeliveryReceiptBroker`
and admission-token internals remain private.

## Operator key-file API migration

Use `Arbor.Security.OperatorKeyFile.parse/1` for caller-supplied `.arbor.key`
contents and `Arbor.Security.OperatorKeyFile.write/2` to create a private
mode-0600 file without overwriting one. These replace the former root
`parse_operator_key_file_contents/1` and `write_key_file/2` names with the
same results and validation. Parsing returns caller-held private key bytes;
callers must keep them private. The implementation `Arbor.Security.KeyFile`
remains behind Boundary, including its device-reading operations. The root
`key_file_principal/1` and `sign_key_file_request/2` remain available for
their existing caller-opened key-file flow.

## Channel authority API migration

Use `Arbor.Security.Channel` to issue a caller-bound `:send` or `:read`
authority from a live signing authority. The owner can then sign, seal,
unseal, or resolve the principal for the matching operation and must close
the authority after use. Copying the authority to another process does not
transfer permission. Signature verification takes no authority; it returns
`true` for a valid domain-bound signature, `false` for an invalid signature,
and `nil` when verification cannot be completed.

| Former `Arbor.Security` method | `Arbor.Security.Channel` method |
| --- | --- |
| `issue_channel_authority/2` | `issue/2` |
| `close_channel_authority/1` | `close/1` |
| `channel_authority_principal/2` | `principal/2` |
| `sign_channel_message/3` | `sign/3` |
| `seal_channel_message/3` | `seal/3` |
| `unseal_channel_message/3` | `unseal/3` |
| `verify_channel_message_signature/4` | `verify/4` |

The root methods are removed. `ChannelAuthorityBroker` remains an exported
configuration interface. The new facade keeps the same broker, custody,
cryptographic checks, results, and fail-closed behavior.

The former root `new_keychain/1`, `keychain_seal_for_peer/3`, and
`keychain_unseal_from_peer/3` methods are also retired together. They exposed
caller-held raw key material and have no one-for-one `Channel` replacement.
For new peer-channel operations, issue a live caller-bound authority with
`Channel.issue/2`, then use `Channel.seal/3` or `Channel.unseal/3` and close the
authority after use. The internal `Arbor.Security.Keychain` module and its
serialized terms remain unchanged for existing package-internal use.

## URI prefix catalog API migration

Use `Arbor.Security.UriCatalog` to read canonical prefixes, read the active
canonical plus provider prefixes, or register a configured provider's immutable
prefix projection. The registry remains private in production. The canonical
list is available without starting the registry; registration keeps the
existing owner and allowlist checks.

| Former `Arbor.Security` method | `Arbor.Security.UriCatalog` method |
| --- | --- |
| `canonical_uri_prefixes/0` | `canonical_prefixes/0` |
| `registered_uri_prefixes/0` | `registered_prefixes/0` |
| `register_uri_provider/1` | `register_provider/1` |

Those three root methods are removed. `Arbor.Security.uri_registered?/1`
remains the one public authorization predicate for a resource URI, including
security collaborators that supply it as a callback. The retired
`register_uri_prefix/1` entry point still refuses caller-chosen prefixes with
`{:error, :uri_mutation_unauthorized}`.

## Identity alias API migration

Use `Arbor.Security.IdentityAlias` for principal alias resolution and comparison:

| Former `Arbor.Security` method | `Arbor.Security.IdentityAlias` method |
| --- | --- |
| `resolve_identity_alias/1` | `resolve/1` |
| `same_principal?/2` | `same_principal?/2` |

The root convenience methods are removed. `resolve/1` still returns an error
when no resolver is configured or its store is unavailable; it does not turn
that outage into a successful resolution. `same_principal?/2` still fails
closed on a resolution error, while identical ids compare equal without a
store lookup. Resolver configuration and admission rules are unchanged.

## OIDC browser API migration

Callers of the former root convenience methods must use the OIDC facade:

| Former `Arbor.Security` method | `Arbor.Security.OIDC` method |
| --- | --- |
| `oidc_enabled?/0` | `enabled?/0` |
| `authenticate_oidc/0,1` | `authenticate_device_flow/0,1` |
| `oidc_providers/0` | `providers/0` |
| `generate_oidc_state/0` | `generate_state/0` |
| `generate_oidc_nonce/0` | `generate_nonce/0` |
| `build_oidc_authorize_url/3,4` | `build_authorize_url/3,4` |
| `exchange_oidc_code/4` | `exchange_code/4` |
| `verify_oidc_token/2` | `verify_token/2` |

The former root methods are removed. The OIDC facade delegates to the same
configured provider policy, authorization-code flow, and token verifier; the
runtime configuration and admission rules are unchanged.

Token callers can use `Arbor.Security.OIDC.authenticate_token/1,2`. The root
`authenticate_oidc_token/1,2` remains a delegate for consumers that inject a
combined Security module. The human-principal check is internal to
`issue_human_session_token/3`, which returns an error for nonhuman IDs.

Callers deriving a stable human ID from OIDC `iss` and `sub` claims use
`Arbor.Security.OIDC.derive_agent_id/1`. The former direct
`Arbor.Security.OIDC.IdentityStore.derive_agent_id/1` entry point is now
internal to Capabilities. The facade delegates to the same derivation for
atom-keyed and string-keyed claim maps.

## Native conversation notice API migration

Use `Arbor.Security.Notices` for the local source, worker and publication
lifecycle. The source owner opens a signed session or heartbeat source, then
delegates a one-use bootstrap to a worker. The worker claims it before
processing notice data and closes it when done. The store must call
`authorize_commit/2` before a new write, or `mark_reconciled/2` after it has
verified an existing write. An uncertain write remains reserved against
blind replay.

| Former `Arbor.Security` method | `Arbor.Security.Notices` method |
| --- | --- |
| `begin_native_notice_profile_mutation/1` | `begin_profile_mutation/1` |
| `finish_native_notice_profile_mutation/1` | `finish_profile_mutation/1` |
| `open_native_notice_source/1` | `open_source/1` |
| `delegate_native_notice_worker/2` | `delegate_worker/2` |
| `claim_native_notice_worker/1` | `claim_worker/1` |
| `native_notice_action_resource/1` | `resource/1` |
| `prepare_native_notice_publication/2` | `prepare/2` |
| `activate_native_notice_publication/1` | `activate/1` |
| `native_notice_publication_value/1` | `value/1` |
| `consume_native_notice_commit/2` | `authorize_commit/2` |
| `reconcile_native_notice_commit/2` | `mark_reconciled/2` |
| `finish_native_notice_publication/2` | `finish/2` |
| `close_native_notice_worker/0` | `close_worker/0` |
| `discard_native_notice_publication/0` | `discard/0` |
| `validate_notice_publication_scope/1` | `validate_scope/1` |
| `validate_notice_publication_value/2` | `validate_value/2` |
| `notice_publication_facts_digest/2` | `facts_digest/2` |
| `conversation_notice_read_request_payload/4` | `read_request_payload/4` |

The former root methods are removed. Lifecycle operations delegate to the same
private broker; pure fact operations delegate to the same private core and grant
no publication authority. Existing reservation and denial behavior is unchanged.

## MCP server approval URI API migration

Use the exported `Arbor.Security.McpServerApproval` facade to derive the exact
resource for a server connection and its shared prefix:

| Former `Arbor.Security` method | `Arbor.Security.McpServerApproval` method |
| --- | --- |
| `mcp_server_approval_uri/2` | `resource_uri/2` |
| `mcp_server_approval_prefix/0` | `prefix/0` |

The former root methods are removed. The facade delegates to the same pure
core, preserving the URI bytes. It does not grant or authorize a connection.

A host calls `admit/1` before it grants the URI. It refuses a command that
fetches an npm or PyPI package without an exact version, archived servers, and
environment variables that make the command run other code. The code that starts
the server repeats the last check with `admit_env/1`.

## Capability issuer API migration

Use the exported `Arbor.Security.Issuers` facade for issuer lookup and
actor-authorized mutation:

| Former `Arbor.Security` method | `Arbor.Security.Issuers` method |
| --- | --- |
| `lookup_issuer/1` | `lookup/1` |
| `register_issuer/2,3` | `register/2,3` |
| `update_issuer_envelopes/2,3` | `update_envelopes/2,3` |
| `revoke_issuer/1,2,3` | `revoke/1,2,3` |
| `issuer_mutation_payload_digest/3,4` | `mutation_payload_digest/3,4` |
| `prepare_key_file_issuer_mutation/3` | `prepare_key_file_mutation/3` |

The root methods are removed, so callers must update their package API calls.
The facade preserves the same actor proof checks, digest, errors and authority
store. External envelope checks use `Issuers.verify_envelope/2` instead of
calling the internal `IssuerRegistry` directly. `IssuerRegistry` remains the
supervised authority owner with its existing module identity.

## Authority audit delivery migration

The registered audit consumer reaches the mutation journal through
the exported `Arbor.Security.AuthorityAuditDelivery` facade:

| Former `Arbor.Security` method | `Arbor.Security.AuthorityAuditDelivery` method |
| --- | --- |
| `reconcile_authority_audit/0` | `reconcile/0` |
| `authority_audit_delivery_batch/0` | `batch/0` |
| `acknowledge_authority_audit/2` | `acknowledge/2` |

The former root methods are removed. The facade calls the same journal and
capability owners directly, preserving the registered consumer's caller PID
and the existing admission and durability checks. `Arbor.Security.Audit`
remains the separate read-only event query API.

## Approval receipt API migration

Use the exported `Arbor.Security.ApprovalReceipts` facade for exact-argument
digests, issuer custody, signed receipts, and consumption confirmation:

| Former `Arbor.Security` method | `Arbor.Security.ApprovalReceipts` method |
| --- | --- |
| `approval_argument_digest/1` | `argument_digest/1` |
| `issue_approval_receipt/5,6` | `issue/5,6` |
| `claim_approval_receipt_issuer/0,1` | `claim_issuer/0,1` |
| `confirm_consumed_approval_receipt/5` | `confirm_consumed/5` |

The former root methods are removed. The five-argument `issue/5` retains its
existing fail-closed behavior; authorized issuance uses `issue/6` with custody
claimed by the configured owner. The facade calls the same private broker in
the caller's process, preserving ownership checks, receipt bytes, errors, and
one-use consumption.

### Running what a person approved

A capability with the `requires_approval` constraint is refused wherever it is
presented without an approval, by `Arbor.Security.authorize/4` and by
`Arbor.Security.FileGuard` (`{:error, :approval_required}`). The approved
operation usually passes such checks itself while it runs, for example when it
opens the approved file. Run it with `run_approved/6`, and give it the receipt
that `authorize/4` has just accepted:

```elixir
opts = [approved_invocation: receipt, argument_digest: digest]

with {:ok, :authorized} <- Arbor.Security.authorize(agent, uri, :execute, opts) do
  Arbor.Security.ApprovalReceipts.run_approved(receipt, agent, uri, :execute, digest, fn ->
    # Checks for `agent` on `uri` and below it count as approved in here.
    perform_the_operation()
  end)
end
```

The approval holds in the calling process, for that principal, for that address
and the ones below it, and until the function returns. It adds no authority: the
grant, its other constraints, reflexes and the egress policy still decide. One
receipt starts one invocation. Use `run_unapproved/1` for an operation that an
approved one starts and that nobody was asked about, so that it does not borrow
the approval. A policy layer above Security asks `running_approved?/2` before it
puts a question to a person again.

## Invocation provenance migration

Use the exported `Arbor.Security.InvocationProvenance` facade to run a trusted
adapter invocation with durable attempt, authorization, effect-admission, and
outcome evidence. These calls stay in the invoking process; the package creates
the invocation ID rather than accepting one from the caller.

| Former `Arbor.Security` method | `Arbor.Security.InvocationProvenance` method |
| --- | --- |
| `with_invocation_audit/2` | `run/2` |
| `current_invocation_id/0` | `current_id/0` |
| `admit_invocation_effect/0` | `admit_effect/0` |

In required mode, `run/2` returns `{:error, :invocation_audit_unavailable}`
when attempt admission fails; a later outcome-write failure does not roll back
an acknowledged effect. In explicitly disabled mode it runs the callback
without an invocation ID. `current_id/0` returns `nil` outside an admitted
invocation. Call `admit_effect/0` before an authorized side effect; a required
audit failure denies admission. The former root methods are removed.
`InvocationAudit` remains the package's private implementation, including its
internal authorization observation.

The Arbor host binds LLM's `tool_invocation_auditor` port to this facade. LLM
calls `run/2` through that configured port. Stock transport qualification still
reads the unchanged `Arbor.Security.execution_policy_snapshot/0` through the
separate host-configured `tool_invocation_audit_policy` port. Its auditor module
identity changes with this migration, so existing stock transport attestations
must be captured again.

## Authority audit status migration

Use the exported `Arbor.Security.AuthorityAuditStatus` facade for read-only
journal and capability-mutation diagnostics. It is separate from the persisted
event-history queries in `Arbor.Security.Audit` and consumer delivery in
`Arbor.Security.AuthorityAuditDelivery`.

| Former `Arbor.Security` method | `Arbor.Security.AuthorityAuditStatus` method |
| --- | --- |
| `audit_journal_status/0` | `journal_status/0` |
| `audit_journal_pending_operations/0` | `pending_operations/0` |
| `capability_mutation_audit_status/0` | `mutation_status/0` |

The facade reads the same journal owner and capability store, preserving their
status maps and unavailable errors. These diagnostics grant no mutation or
delivery authority. The former root methods are removed.

## Security and Identity behavior migration

The package-owned `Arbor.Contracts.API.Security` and `.Identity` behaviors now
name the same short operations as the `Arbor.Security` facade. The former verbose
facade aliases are removed. Callers should use these direct replacements:

| Former method | Current method |
| --- | --- |
| `check_if_principal_has_capability_for_resource_action/4` | `authorize/4` |
| `grant_capability_to_principal_for_resource/1` | `grant/1` |
| `delegate_capability_from_principal_to_principal/3` | `delegate/3` |
| `revoke_capability_by_id/2` | `revoke/2` |
| `list_capabilities_for_principal/2` | `list_capabilities/2` |
| `issue_signing_authority_bootstrap_from_owner_bound_possession_proof/2` | `issue_signing_authority_bootstrap/2` |
| `claim_signing_authority_from_bootstrap_for_calling_process/1` | `claim_signing_authority/1` |
| `close_signing_authority_bootstrap_and_active_authority/1` | `close_signing_authority_bootstrap/1` |
| `open_ephemeral_signing_authority_from_owner_bound_proof_and_private_key/2` | `open_ephemeral_signing_authority/2` |
| `issue_signed_platform_activation_authorization_from_live_authority_and_transaction/3` | `issue_platform_activation_authorization/3` |
| `generate_cryptographic_identity_keypair/1` | `generate_identity/1` |
| `register_agent_identity_with_public_key/1` | `register_identity/2` with the caller's actor authority |
| `lookup_public_key_for_agent/1` | `lookup_public_key/1` |
| `lookup_non_authoritative_principal_ids_by_identity_display_name/1` | `lookup_identity_ids_by_display_name/1` |
| `verify_signed_request_authenticity/1` | `verify_request/1` |

The old one-argument registration callback always denied registration.
`register_identity/1` continues to deny without an actor authority; callers
must use `register_identity/2` for authorized registration. The current short
methods retain their existing results, audit effects and fail-closed checks.
In particular, `authorize/4` records the decision when an invocation audit is
active and returns `{:error, :invocation_audit_unavailable}` if that record
cannot be written. The former verbose authorization callback did not perform
this observation; callers migrating from it must account for the stricter
audit result. For non-list input, `grant/1` returns `{:error, :invalid_request}`;
the former verbose grant method returned
`{:error, :capability_mutation_unauthorized}`. No current in-repository
consumer calls either former method.

## Development

Build from `packages/arbor_capabilities` in the Arbor checkout. The manifest
resolves Kernel, Custody, Support, OAuth and the optional OIDC adapter through
literal sibling paths. The package owns its configuration, lockfile and build
inputs. Run `../../bin/mix deps.get` and `../../bin/mix test` from this directory.

The Hex archive contains only `lib`, `mix.exs`, this README and the license.
Tests, qualification fixtures and adoption evidence are repository tooling.
Umbrella tests use `Arbor.Security.TestBootstrap.start!/0` to start the owned
stores and `Arbor.Security.TestOIDC.put_jwks/2` and `delete_jwks/1` to seed
and clear verifier keys. These helpers compile only in test builds.
`Arbor.Security.TestConversationSession.issue/2` supplies an exact-target chat
proof for negative authorization tests and also compiles only in test builds.
`Arbor.Security.TestSigningKeys.store/2` and `delete/1` seed or remove one
principal's signing key in tests. They replace the test-only root methods
`store_signing_key_fixture/2` and `delete_signing_key_fixture/1` without
changing the owned signing-key store. `put_keypair/3` remains available for
tests that need both signing and encryption keys. These helpers are absent
from production builds.
See `ADOPTION.md` and `ADOPTION_SOURCE_MAP.json` in the repository for the bounded
source relocation record.
