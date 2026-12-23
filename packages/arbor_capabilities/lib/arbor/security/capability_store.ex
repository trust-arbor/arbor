defmodule Arbor.Security.CapabilityStore do
  @moduledoc """
  Capability storage with pluggable persistence.

  Stores capabilities indexed by ID and by principal for fast lookup.
  Handles expiration cleanup automatically.

  Capabilities are persisted via a configurable storage backend
  (implementing `Arbor.Contracts.Persistence.Store`) and restored on startup.

  ## Configuration

      config :arbor_capabilities, :storage_backend, Arbor.Security.Store.JSONFile

  Set to `nil` to disable persistence (in-memory only).
  """

  use GenServer

  require Logger

  alias Arbor.Contracts.Persistence.Record
  alias Arbor.Contracts.Security.Capability
  alias Arbor.Contracts.Security.CapabilityUri
  alias Arbor.Security.Capability.Signer
  alias Arbor.Security.CapabilityAuditCore, as: AuditCore
  alias Arbor.Security.CapabilityStore.Serializer
  alias Arbor.Security.CapabilityMutationAudit
  alias Arbor.Security.AuditJournalOwner
  alias Arbor.Security.AuthorityStore
  alias Arbor.Security.AuthorityAuditConsumer
  alias Arbor.Security.Config
  alias Arbor.Security.ReceiptIssuanceProof
  alias Arbor.Security.RevocationFence
  alias Arbor.Security.SignalSync
  alias Arbor.Security.SupervisedOwner
  alias Arbor.Security.SystemAuthority

  @cap_store :arbor_security_capabilities
  @owner_directory :arbor_security_capability_store_owner_directory
  @audit_writer_custody :arbor_security_capability_store_audit_writer_custody
  @audit_writer_proof_bytes 32
  @audit_writer_digest_domain "arbor.security.audit_writer.v1"
  @test_env Mix.env() == :test

  # VP-05D2A0 — interactive-disclosure capability namespace, kept distinct
  # from ordinary `constraints.egress` refinement. Segment-aware membership
  # only (never String.starts_with?/2) — see CapabilityUri.prefix_match?/2.
  @disclosure_uri_prefix "arbor://egress/disclose"

  @cleanup_interval_ms 60_000

  # Phase 4C C3A live-state shape version. A live process whose code was
  # development-reloaded WITHOUT an OTP upgrade keeps a pre-C3A state missing
  # by_resource / pending_intents / state_version; migrate_state/1 normalizes
  # it lazily (from every C3A-field-touching callback) and from code_change/3.
  @current_state_version 1

  # Phase 4C C3A one-time validation certificate. A private state-resident
  # field produced ONLY by init, a successful deep validation, or a
  # successful legacy migration. Live value is
  # {@cert_epoch, store_md5, uri_md5}: a source-byte change, a same-source
  # executable change, or a CapabilityUri reload stale-marks it. Ordinary
  # callbacks on a certified state skip deep validation entirely (O(1)
  # readiness). code_change/3 always deep-validates regardless of the
  # certificate. Never serialized; not defended against :sys.replace_state
  # that preserves/forges a trusted certificate.
  @cert_field :__c3a_cert__
  # Domain-separated SHA-256 of this file's exact source bytes. The path is a
  # compile-time locator only and is not hashed. Identical source compiles to
  # the same epoch; any source-byte change changes the epoch so a preserved
  # live certificate becomes stale. First element of the live certificate.
  @cert_epoch_domain "arbor.security.capability_store.cert_epoch.v1"
  @cert_epoch :crypto.hash(:sha256, [@cert_epoch_domain, <<0>>, File.read!(__ENV__.file)])
  @signal_events [
    :capability_granted,
    :capability_revoked,
    :capabilities_revoked_all,
    :capabilities_cascade_revoked,
    :capabilities_scope_revoked
  ]

  # Client API

  @doc """
  Start the capability store.
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc false
  @spec complete_startup(pid()) :: :ok | {:error, term()}
  def complete_startup(supervisor) do
    with {:ok, timeout} <- Config.startup_timeout_ms() do
      complete_startup(supervisor, timeout)
    end
  end

  @spec complete_startup(pid(), timeout()) :: :ok | {:error, term()}

  def complete_startup(supervisor, timeout)
      when is_pid(supervisor) and is_integer(timeout) and timeout > 0 do
    case SupervisedOwner.child_pid(supervisor, __MODULE__) do
      store when is_pid(store) ->
        GenServer.call(store, {:startup_call, supervisor, :complete_startup}, timeout)

      nil ->
        {:error, :capability_store_unavailable}
    end
  rescue
    _ -> {:error, :capability_store_unavailable}
  catch
    :exit, {:timeout, _} -> {:error, :capability_store_startup_timeout}
    :exit, _ -> {:error, :capability_store_unavailable}
  end

  def complete_startup(_supervisor, _timeout),
    do: {:error, :invalid_capability_store_startup}

  @doc false
  @spec audit_writer_proof() :: binary() | nil
  def audit_writer_proof do
    # This table is private, so only code already executing in the live
    # CapabilityStore process can recover the bearer. In particular, calling
    # this public seam from an arbitrary process returns nil.
    case :ets.lookup(@audit_writer_custody, :proof) do
      [{:proof, proof}] when byte_size(proof) == @audit_writer_proof_bytes -> proof
      _ -> nil
    end
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end

  @doc false
  @spec audit_writer_authorized?(pid(), term()) :: boolean()
  def audit_writer_authorized?(pid, proof)
      when is_pid(pid) and is_binary(proof) and
             byte_size(proof) == @audit_writer_proof_bytes do
    case :ets.lookup(@owner_directory, :owner) do
      [{:owner, ^pid, _test_isolated?, expected_digest}]
      when is_binary(expected_digest) and byte_size(expected_digest) == 32 ->
        # The directory is protected and the bearer table is private; both
        # are created and owned by CapabilityStore itself. The digest lets the
        # journal authenticate a call without retaining or exposing the raw
        # bearer. The registered pid and both ETS owners bind the proof to the
        # current store lifetime, so a restart rotates it automatically.
        Process.alive?(pid) and Process.whereis(__MODULE__) == pid and
          :ets.info(@owner_directory, :owner) == pid and
          :ets.info(@audit_writer_custody, :owner) == pid and
          :crypto.hash_equals(expected_digest, audit_writer_digest(proof))

      _ ->
        false
    end
  rescue
    _ -> false
  catch
    :exit, _ -> false
  end

  def audit_writer_authorized?(_pid, _proof), do: false

  @doc "Refuse the retired unauthenticated capability mutation API."
  @spec put(term()) :: {:error, :capability_mutation_unauthorized}
  def put(_cap), do: {:error, :capability_mutation_unauthorized}

  @doc false
  @spec put_authorized(Capability.t(), atom(), term()) ::
          {:ok, Capability.t()} | {:error, term()}
  def put_authorized(%Capability{} = cap, operation, receipt) when is_atom(operation) do
    mutation_call({:put_authorized, cap, operation, receipt})
  end

  def put_authorized(_cap, _operation, _receipt),
    do: {:error, :capability_mutation_unauthorized}

  @doc false
  @spec put_local_genesis_authorized(Capability.t(), term()) ::
          {:ok, Capability.t()} | {:error, :genesis_closed | term()}
  def put_local_genesis_authorized(%Capability{} = cap, receipt) do
    mutation_call({:put_local_genesis_authorized, cap, receipt})
  end

  def put_local_genesis_authorized(_cap, _receipt),
    do: {:error, :capability_mutation_unauthorized}

  if Mix.env() == :test do
    @doc false
    @spec put_fixture(Capability.t()) :: {:ok, :stored} | {:error, term()}
    def put_fixture(%Capability{} = cap) do
      mutation_call({:put_fixture, cap})
    rescue
      _ -> {:error, :capability_store_unavailable}
    catch
      :exit, _ -> {:error, :capability_store_unavailable}
    end

    @doc false
    def revoke_fixture(capability_id), do: mutation_call({:revoke_fixture, capability_id})

    @doc false
    def revoke_all_fixture(principal_id), do: mutation_call({:revoke_all_fixture, principal_id})

    @doc false
    def cascade_revoke_fixture(capability_id),
      do: mutation_call({:cascade_revoke_fixture, capability_id})

    @doc false
    def revoke_by_session_fixture(session_id),
      do: mutation_call({:revoke_by_scope_fixture, :session_id, session_id})

    @doc false
    def revoke_by_task_fixture(task_id),
      do: mutation_call({:revoke_by_scope_fixture, :task_id, task_id})

    @doc false
    def increment_usage_fixture(capability_id),
      do: mutation_call({:increment_usage_fixture, capability_id})

    @doc false
    def revoke_local_genesis_blockers_fixture,
      do: mutation_call(:revoke_local_genesis_blockers_fixture)

    @doc false
    def acknowledged_put_fixture(%Capability{} = cap),
      do: mutation_call({:acknowledged_put_fixture, cap}, acknowledged_call_timeout_ms())

    @doc false
    def acknowledged_revoke_fixture(capability_id),
      do:
        mutation_call(
          {:acknowledged_revoke_fixture, capability_id},
          acknowledged_call_timeout_ms()
        )

    @doc false
    def acknowledged_revoke_fixture(capability_id, fence),
      do:
        mutation_call(
          {:acknowledged_revoke_fixture, capability_id, fence},
          acknowledged_call_timeout_ms()
        )
  end

  @doc """
  Get a capability by ID.
  """
  @spec get(String.t()) :: {:ok, Capability.t()} | {:error, :not_found}
  def get(capability_id) do
    server_call({:get, capability_id})
  end

  @doc """
  List capabilities for a principal.
  """
  @spec list_for_principal(String.t(), keyword()) :: {:ok, [Capability.t()]}
  def list_for_principal(principal_id, opts \\ []) do
    server_call({:list_for_principal, principal_id, opts})
  end

  @doc """
  List the principals that hold at least one stored capability.
  """
  @spec list_principals() :: {:ok, [String.t()]} | {:error, :capability_store_unavailable}
  def list_principals do
    server_call(:list_principals)
  end

  @doc false
  def authorization_view_current?(owner, revision)
      when is_pid(owner) and is_reference(revision) do
    with ^owner <- Process.whereis(__MODULE__),
         table when is_reference(table) <- :ets.whereis(@owner_directory),
         ^owner <- :ets.info(table, :owner),
         [{:authorization_view_revision, ^revision}] <-
           :ets.lookup(table, :authorization_view_revision) do
      true
    else
      _ -> false
    end
  rescue
    ArgumentError -> false
  end

  @doc """
  Find a capability that authorizes access to the given resource.

  The action is encoded in the resource URI: `arbor://{type}/{action}/{path}`
  """
  @spec find_authorizing(String.t(), String.t()) ::
          {:ok, Capability.t()} | {:error, :not_found}
  def find_authorizing(principal_id, resource_uri) do
    server_call({:find_authorizing, principal_id, resource_uri})
  end

  @doc "Refuse the retired unauthenticated capability-revocation API."
  @spec revoke(term()) :: {:error, :capability_mutation_unauthorized}
  def revoke(_capability_id), do: {:error, :capability_mutation_unauthorized}

  @doc false
  @spec revoke_authorized(map(), term()) :: :ok | {:error, term()}
  def revoke_authorized(fence, receipt) when is_map(fence),
    do: mutation_call({:revoke_authorized, :revoke, fence, receipt})

  def revoke_authorized(_fence, _receipt),
    do: {:error, :capability_mutation_unauthorized}

  @doc "Refuse the retired unauthenticated principal-wide revocation API."
  @spec revoke_all(term()) :: {:error, :capability_mutation_unauthorized}
  def revoke_all(_principal_id), do: {:error, :capability_mutation_unauthorized}

  @doc false
  @spec revoke_all_authorized(String.t(), term()) ::
          {:ok, non_neg_integer()} | {:error, term()}
  def revoke_all_authorized(principal_id, receipt) when is_binary(principal_id),
    do: mutation_call({:revoke_authorized, :revoke_all, principal_id, receipt})

  def revoke_all_authorized(_principal_id, _receipt),
    do: {:error, :capability_mutation_unauthorized}

  @doc """
  Cascade revoke a capability and all its delegated children.

  Revokes the specified capability and recursively revokes all capabilities
  that were delegated from it (directly or transitively).

  Returns `{:ok, count}` where count is the total number of capabilities revoked.
  """
  @spec cascade_revoke(term()) :: {:error, :capability_mutation_unauthorized}
  def cascade_revoke(_capability_id), do: {:error, :capability_mutation_unauthorized}

  @doc false
  @spec cascade_revoke_authorized(map(), term()) ::
          {:ok, non_neg_integer()} | {:error, term()}
  def cascade_revoke_authorized(fence, receipt) when is_map(fence),
    do: mutation_call({:revoke_authorized, :cascade_revoke, fence, receipt})

  def cascade_revoke_authorized(_fence, _receipt),
    do: {:error, :capability_mutation_unauthorized}

  @doc "Refuse the retired unauthenticated capability-usage mutation API."
  @spec increment_usage(term()) :: {:error, :capability_mutation_unauthorized}
  def increment_usage(_capability_id), do: {:error, :capability_mutation_unauthorized}

  @doc "Refuse the retired unauthenticated capability-usage consumption API."
  @spec consume_usage(term(), term()) :: {:error, :capability_mutation_unauthorized}
  def consume_usage(_capability_id, _max_uses),
    do: {:error, :capability_mutation_unauthorized}

  @doc false
  @spec consume_usage_authorized(function()) ::
          {:ok, :available | :exhausted} | {:error, term()}
  def consume_usage_authorized(proof) when is_function(proof, 1),
    do: mutation_call({:consume_usage_authorized, proof})

  def consume_usage_authorized(_proof),
    do: {:error, :capability_mutation_unauthorized}

  @doc """
  Revoke all capabilities bound to a specific session.

  Called when a session ends to clean up session-scoped capabilities.
  Returns `{:ok, count}` of revoked capabilities.
  """
  @spec revoke_by_session(term()) :: {:error, :capability_mutation_unauthorized}
  def revoke_by_session(_session_id), do: {:error, :capability_mutation_unauthorized}

  @doc false
  @spec revoke_by_session_authorized(String.t(), term()) ::
          {:ok, non_neg_integer()} | {:error, term()}
  def revoke_by_session_authorized(session_id, receipt) when is_binary(session_id),
    do: mutation_call({:revoke_authorized, :revoke_by_scope, {:session_id, session_id}, receipt})

  def revoke_by_session_authorized(_session_id, _receipt),
    do: {:error, :capability_mutation_unauthorized}

  @doc """
  Revoke all capabilities bound to a specific task.

  Called when a task/pipeline execution ends to clean up task-scoped capabilities.
  Returns `{:ok, count}` of revoked capabilities.
  """
  @spec revoke_by_task(term()) :: {:error, :capability_mutation_unauthorized}
  def revoke_by_task(_task_id), do: {:error, :capability_mutation_unauthorized}

  @doc false
  @spec revoke_by_task_authorized(String.t(), term()) ::
          {:ok, non_neg_integer()} | {:error, term()}
  def revoke_by_task_authorized(task_id, receipt) when is_binary(task_id),
    do: mutation_call({:revoke_authorized, :revoke_by_scope, {:task_id, task_id}, receipt})

  def revoke_by_task_authorized(_task_id, _receipt),
    do: {:error, :capability_mutation_unauthorized}

  @doc """
  Get store statistics.
  """
  @spec stats() :: map()
  def stats do
    server_call(:stats)
  end

  @doc """
  List capabilities for a principal that are current, stored, signed when
  required, delegation-chain valid, and scope-matched (VP-05D2A0 hardened
  replacement for the raw `list_for_principal/2` shortcut as an authorization
  candidate source). Excludes any capability in the `arbor://egress/disclose`
  namespace — disclosure caps never participate in ordinary refinement.

  `opts`: `:session_id`, `:task_id`, `:principal_scope` — the live request's
  scope, used for `Capability.scope_matches?/2` filtering.

  Fails closed to `{:ok, []}` if the store process itself is unreachable —
  callers treat an empty candidate list identically to "no covering cap".
  """
  @spec list_valid_for_principal(String.t(), keyword()) :: {:ok, [Capability.t()]}
  def list_valid_for_principal(principal_id, opts \\ []) do
    server_call({:list_valid_for_principal, principal_id, opts})
  rescue
    _ -> {:ok, []}
  catch
    :exit, _ -> {:ok, []}
    :throw, _ -> {:ok, []}
  end

  @doc """
  Fetch and validate an exact disclosure capability by id in one linearized
  store call (VP-05D2A0). Checks: stored under this id, in the
  `arbor://egress/disclose` namespace, `principal_id` matches, current
  (`Capability.valid?/1`), ALWAYS signed (regardless of the global
  `capability_signing_required?` config), delegation-chain valid, and
  scope-matched against `scope_context` (`:session_id`/`:task_id`/`:principal_scope`).

  Because this all happens inside one `handle_call`, a concurrent `revoke/1`
  cannot interleave mid-check — whichever message the store's mailbox
  processes first determines the outcome.

  Fails closed to `{:error, :capability_store_unavailable}` if the store
  process itself is unreachable.
  """
  @spec get_valid_disclosure(String.t(), String.t(), keyword()) ::
          {:ok, Capability.t()} | {:error, atom()}
  def get_valid_disclosure(capability_id, principal_id, scope_context \\ []) do
    server_call({:get_valid_disclosure, capability_id, principal_id, scope_context})
  rescue
    _ -> {:error, :capability_store_unavailable}
  catch
    :exit, _ -> {:error, :capability_store_unavailable}
    :throw, _ -> {:error, :capability_store_unavailable}
  end

  @doc false
  @spec get_valid_exact_ordinary(String.t(), String.t(), String.t(), keyword()) ::
          {:ok, Capability.t()} | {:error, atom()}
  def get_valid_exact_ordinary(capability_id, principal_id, resource_uri, scope_context \\ []) do
    server_call(
      {:get_valid_exact_ordinary, capability_id, principal_id, resource_uri, scope_context}
    )
  rescue
    _ -> {:error, :capability_store_unavailable}
  catch
    :exit, _ -> {:error, :capability_store_unavailable}
    :throw, _ -> {:error, :capability_store_unavailable}
  end

  @doc false
  @spec get_valid_selected_ordinary(String.t(), String.t(), String.t(), String.t()) ::
          {:ok, Capability.t()} | {:error, atom()}
  def get_valid_selected_ordinary(capability_id, principal_id, resource_uri, digest) do
    server_call({:get_valid_selected_ordinary, capability_id, principal_id, resource_uri, digest})
  rescue
    _ -> {:error, :capability_store_unavailable}
  catch
    _, _ -> {:error, :capability_store_unavailable}
  end

  # ===========================================================================
  # Acknowledged exact mutation client API (Phase 4C C3A).
  #
  # Crash-journal-safe grant/revoke. The caller (the Arbor.Security facade)
  # supplies a fully signed capability built from a deterministic id +
  # granted_at. Returns bounded status + opaque capability id only; never a
  # Capability struct or persistence Record. Exit mapping at the client: a
  # definitively-down store (:noproc / not registered) is
  # :capability_store_unavailable; a timeout or other exit (which may occur
  # after a durable admission) is :outcome_unknown — never success.
  # ===========================================================================

  @doc """
  Acknowledged, crash-journal-safe exact put of an already-signed capability.

  Never replaces a different capability: a same-principal+resource occupant
  under a different id returns `:resource_conflict`, a mismatched occupant
  under the same id returns `:id_conflict`, and an exact durable replay
  returns `{:ok, :idempotent, id}`. A fresh grant is durably acknowledged and
  its authoritative record is decoded and verified before the live projection,
  cluster signal, or success advance.
  """
  @spec acknowledged_put(term()) :: {:error, :capability_mutation_unauthorized}
  def acknowledged_put(_cap), do: {:error, :capability_mutation_unauthorized}

  @doc false
  @spec acknowledged_put_authorized(Capability.t(), atom(), term()) ::
          {:ok, :applied | :idempotent, String.t()}
          | {:error, term()}
  def acknowledged_put_authorized(%Capability{} = cap, operation, receipt)
      when is_atom(operation) do
    if is_nil(server_pid()) do
      {:error, :capability_store_unavailable}
    else
      mutation_call(
        {:acknowledged_put_authorized, cap, operation, receipt},
        acknowledged_call_timeout_ms()
      )
    end
  rescue
    _ -> {:error, :outcome_unknown}
  catch
    :exit, {:noproc, _} -> {:error, :capability_store_unavailable}
    :exit, :timeout -> {:error, :outcome_unknown}
    :exit, _ -> {:error, :outcome_unknown}
    :throw, _ -> {:error, :outcome_unknown}
  end

  def acknowledged_put_authorized(_cap, _operation, _receipt),
    do: {:error, :capability_mutation_unauthorized}

  @doc """
  Acknowledged, crash-journal-safe exact revoke by id.

  Authoritative absence is `{:ok, :idempotent, id}`; a durably-acknowledged
  deletion precedes live eviction and `{:ok, :applied, id}`. An ambiguous
  persistence result is never reported as applied (`:outcome_unknown`).

  Idempotent convergence: an authoritative-absent revoke that newly evicts a
  stale live projection emits exactly one restricted revocation signal (cluster
  sync) and advances no stat; a true replay (absent everywhere) emits no signal
  and advances no stat. Only an applied (durably-acknowledged) delete advances
  the revoked stat and emits its signal. The durable layer remains
  authoritative.
  """
  @spec acknowledged_revoke(term()) :: {:error, :capability_mutation_unauthorized}
  def acknowledged_revoke(_capability_id),
    do: {:error, :capability_mutation_unauthorized}

  @doc false
  @spec acknowledged_revoke_authorized(map(), term()) ::
          {:ok, :applied | :idempotent, String.t()}
          | {:error, term()}
  def acknowledged_revoke_authorized(fence, receipt) when is_map(fence) do
    if is_nil(server_pid()) do
      {:error, :capability_store_unavailable}
    else
      mutation_call(
        {:acknowledged_revoke_authorized, fence, receipt},
        acknowledged_call_timeout_ms()
      )
    end
  rescue
    _ -> {:error, :outcome_unknown}
  catch
    :exit, {:noproc, _} -> {:error, :capability_store_unavailable}
    :exit, :timeout -> {:error, :outcome_unknown}
    :exit, _ -> {:error, :outcome_unknown}
    :throw, _ -> {:error, :outcome_unknown}
  end

  def acknowledged_revoke_authorized(_fence, _receipt),
    do: {:error, :capability_mutation_unauthorized}

  # ===========================================================================
  # Expected-Record fenced revoke (Phase 4C C3B4a / C3B4a2).
  #
  # Fence schema lives in Arbor.Security.RevocationFence. Binary prepare returns
  # a closed fence for the current verified occupant; expected-identity prepare
  # returns a fence only when that occupant matches the caller's prior
  # observation. acknowledged_revoke/2 deletes only on exact fence match.
  # ===========================================================================

  @doc """
  Prepare a closed v1 expected-Record revocation fence for one capability id.

  Performs one owner-mediated authoritative read, restore-grade decode and
  authority signature verification, and returns a JSON-clean fence binding
  capability identity plus Record id/generation/revision and a domain-separated
  digest of `Capability.signing_payload/1`. Authoritative absence is
  `:not_found`. Unavailable or unverifiable authority is not a usable fence.
  """
  @spec prepare_acknowledged_revoke(String.t()) ::
          {:ok, map()}
          | {:error, :not_found | :capability_store_unavailable | :outcome_unknown}
  def prepare_acknowledged_revoke(capability_id) when is_binary(capability_id) do
    if is_nil(server_pid()) do
      {:error, :capability_store_unavailable}
    else
      server_call(
        {:prepare_acknowledged_revoke, capability_id},
        acknowledged_call_timeout_ms()
      )
    end
  rescue
    _ -> {:error, :outcome_unknown}
  catch
    :exit, {:noproc, _} -> {:error, :capability_store_unavailable}
    :exit, :timeout -> {:error, :outcome_unknown}
    :exit, _ -> {:error, :outcome_unknown}
    :throw, _ -> {:error, :outcome_unknown}
  end

  def prepare_acknowledged_revoke(_capability_id), do: {:error, :outcome_unknown}

  # Internal entry for capability-bound prepare. Public surface is
  # `Arbor.Security.prepare_acknowledged_revoke/1`, which admits, verifies the
  # current-authority signature on a chain-stripped verification copy, and
  # reduces to a closed expected identity before calling this function.
  # Only the four-key expected map crosses this owner mailbox.
  @doc false
  @spec prepare_acknowledged_revoke_expected(map()) ::
          {:ok, map()}
          | {:error,
             :not_found
             | :identity_conflict
             | :capability_store_unavailable
             | :outcome_unknown}
  def prepare_acknowledged_revoke_expected(expected) when is_map(expected) do
    # Bounded-before-owner: admit and reduce to the closed four-key identity
    # before any mailbox/GenServer crossing. Owner re-admits as defense in depth.
    case RevocationFence.admit_expected_identity(expected) do
      {:error, :invalid_request} ->
        {:error, :outcome_unknown}

      {:ok, canonical} ->
        if is_nil(server_pid()) do
          {:error, :capability_store_unavailable}
        else
          server_call(
            {:prepare_acknowledged_revoke_expected, canonical},
            acknowledged_call_timeout_ms()
          )
        end
    end
  rescue
    _ -> {:error, :outcome_unknown}
  catch
    :exit, {:noproc, _} -> {:error, :capability_store_unavailable}
    :exit, :timeout -> {:error, :outcome_unknown}
    :exit, _ -> {:error, :outcome_unknown}
    :throw, _ -> {:error, :outcome_unknown}
  end

  def prepare_acknowledged_revoke_expected(_expected), do: {:error, :outcome_unknown}

  @doc """
  Acknowledged revoke gated by an expected-Record fence from
  `prepare_acknowledged_revoke/1`.

  Deletes only when the current verified Record exactly matches the fence.
  Authoritative absence is idempotent. A present replacement is
  `:identity_conflict` with zero mutation. Never falls back to occupancy-only
  revoke (`acknowledged_revoke/1`).
  """
  @spec acknowledged_revoke(term(), term()) :: {:error, :capability_mutation_unauthorized}
  def acknowledged_revoke(_capability_id, _fence),
    do: {:error, :capability_mutation_unauthorized}

  defp acknowledged_call_timeout_ms, do: 5_000

  # Capture provenance before crossing the owner mailbox. Caller metadata and
  # mutation options never select this identifier; it grants no authority.
  defp mutation_call(message, timeout \\ 5_000) do
    correlation = Arbor.Security.InvocationProvenance.current_id()

    case server_pid() do
      pid when is_pid(pid) ->
        Arbor.Custody.authenticated_call(pid, {:audited_mutation, correlation, message}, timeout)

      nil ->
        exit({:noproc, {Arbor.Custody, :authenticated_call, [__MODULE__, message, timeout]}})
    end
  end

  @doc false
  def reconcile_authority_audit do
    case server_pid() do
      pid when is_pid(pid) ->
        Arbor.Custody.authenticated_call(pid, :reconcile_authority_audit, 30_000)

      nil ->
        {:error, :capability_store_unavailable}
    end
  catch
    :exit, _ -> {:error, :capability_store_unavailable}
  end

  defp server_call(message, timeout \\ 5_000) do
    case server_pid() do
      pid when is_pid(pid) -> GenServer.call(pid, message, timeout)
      nil -> exit({:noproc, {GenServer, :call, [__MODULE__, message, timeout]}})
    end
  end

  defp server_pid do
    case :ets.lookup(@owner_directory, :owner) do
      [{:owner, owner, test_isolated?, _audit_writer_digest}] when is_pid(owner) ->
        cond do
          not Process.alive?(owner) -> nil
          :ets.info(@owner_directory, :owner) != owner -> nil
          @test_env and test_isolated? == true -> owner
          SupervisedOwner.authorized?(owner, :arbor_capabilities, [__MODULE__]) -> owner
          true -> nil
        end

      _ ->
        nil
    end
  rescue
    _ -> nil
  end

  defp claim_owner_directory(opts) do
    test_isolated? = @test_env and Keyword.get(opts, :test_isolated_owner, false) == true
    proof = :crypto.strong_rand_bytes(@audit_writer_proof_bytes)

    custody = :ets.new(@audit_writer_custody, [:named_table, :private, :set])
    true = :ets.insert(custody, {:proof, proof})

    directory =
      :ets.new(@owner_directory, [:named_table, :protected, :set, read_concurrency: true])

    true = :ets.insert(directory, {:owner, self(), test_isolated?, audit_writer_digest(proof)})
    :ok
  rescue
    _ -> {:error, :capability_store_owner_directory_unavailable}
  end

  defp audit_writer_digest(proof) do
    :crypto.hash(:sha256, [@audit_writer_digest_domain, <<0>>, proof])
  end

  # Server callbacks

  @impl true
  def init(opts) do
    Process.flag(:sensitive, true)

    with {:ok, supervisor_pid} <- startup_supervisor_pid(),
         :ok <- claim_owner_directory(opts) do
      # Restoring durable capabilities reconciles the authority audit journal.
      # Cold Application startup cannot use application-root ownership proofs:
      # the application master does not publish its root until start/2 returns.
      # Keep the owner pending until Application completes it through the exact
      # linked supervisor. Ordinary restarts happen after publication and use
      # the normal continuation path.
      state = empty_store(supervisor_pid)

      if SupervisedOwner.application_started?(:arbor_capabilities),
        do: {:ok, state, {:continue, :restore_store}},
        else: {:ok, state}
    else
      {:error, reason} -> {:stop, reason}
    end
  end

  defp empty_store(supervisor_pid) do
    %{
      by_id: %{},
      by_principal: %{},
      by_resource: %{},
      pending_intents: %{},
      by_issuer: %{},
      by_parent: %{},
      by_usage: %{},
      authenticated_calls: Arbor.Custody.new_authenticated_call_custody(),
      initialization: :pending,
      security_supervisor_pid: supervisor_pid,
      state_version: @current_state_version,
      signal_sync: nil,
      stats: %{
        total_granted: 0,
        total_revoked: 0,
        total_expired: 0,
        total_cascade_revoked: 0,
        restore_scanned: 0,
        restore_active: 0,
        restore_expired: 0,
        restore_superseded: 0,
        restore_rejected: 0
      }
    }
  end

  @impl true
  def handle_continue(:restore_store, state) do
    case restore_from_store(state, :runtime) do
      {:ok, restored} ->
        case certify(restored) do
          {:ok, certified} ->
            schedule_cleanup()

            {:noreply, %{certified | initialization: :hydrated},
             {:continue, :establish_signal_sync}}

          {:error, reason} ->
            {:stop, {:capability_restore_failed, reason}, state}
        end

      {:error, reason} when is_atom(reason) ->
        {:stop, {:capability_restore_failed, reason}, state}

      # Never let Serializer exception terms or other non-atoms reach OTP stop.
      {:error, _reason} ->
        {:stop, {:capability_restore_failed, :invalid_capability_record}, state}
    end
  end

  @impl true
  def handle_continue(:establish_signal_sync, state) do
    case subscribe_to_distributed_signals() do
      {:ok, signal_sync} ->
        {:noreply, %{state | signal_sync: signal_sync, initialization: :ready}}

      {:error, reason} ->
        {:stop, {:security_sync_subscription_failed, reason}, state}
    end
  end

  @impl true
  def handle_call(
        {:startup_call, supervisor, :complete_startup},
        _from,
        %{security_supervisor_pid: supervisor} = state
      ) do
    cond do
      SupervisedOwner.child_pid(supervisor, __MODULE__) != self() ->
        {:reply, {:error, :invalid_capability_store_startup}, state}

      state.initialization == :ready ->
        {:reply, :ok, state}

      state.initialization == :pending ->
        case complete_pending_startup(state, supervisor) do
          {:ok, ready} -> {:reply, :ok, ready}
          {:error, reason, failed} -> {:stop, reason, {:error, reason}, failed}
        end

      true ->
        {:reply, {:error, :invalid_capability_store_startup}, state}
    end
  end

  def handle_call({:startup_call, _supervisor, :complete_startup}, _from, state),
    do: {:reply, {:error, :invalid_capability_store_startup}, state}

  def handle_call(_request, _from, %{initialization: initialization} = state)
      when initialization != :ready,
      do: {:reply, {:error, :capability_store_unavailable}, state}

  def handle_call(request, from, state) do
    if raw_read_request?(request) do
      dispatch_call(request, from, state)
    else
      {:reply, {:error, :capability_mutation_unauthorized}, state}
    end
  end

  defp dispatch_call({:audited_mutation, correlation, message}, from, state) do
    CapabilityMutationAudit.with_correlation(correlation, fn ->
      dispatch_call(message, from, state)
    end)
  end

  defp dispatch_call({:put, _cap}, _from, state) do
    {:reply, {:error, :capability_mutation_unauthorized}, state}
  end

  # A genesis receipt is consumable only through the genesis entry below, which
  # decides "genesis is open" in the same call that stores the capability.
  defp dispatch_call({:put_authorized, _cap, :genesis, _receipt}, _from, state),
    do: {:reply, {:error, :capability_mutation_unauthorized}, state}

  defp dispatch_call({:put_authorized, cap, operation, receipt}, _from, state) do
    case migrate_state(state) do
      {:ok, state} ->
        exec_put_authorized(cap, operation, receipt, state)

      {:error, reason} ->
        {:stop, reason, {:error, :capability_store_unavailable}, state}
    end
  end

  defp dispatch_call({:put_local_genesis_authorized, cap, receipt}, _from, state) do
    case migrate_state(state) do
      {:ok, state} ->
        exec_put_local_genesis_authorized(cap, receipt, state)

      {:error, reason} ->
        {:stop, reason, {:error, :capability_store_unavailable}, state}
    end
  end

  if Mix.env() == :test do
    defp dispatch_call(:revoke_local_genesis_blockers_fixture, _from, state) do
      case migrate_state(state) do
        {:ok, state} -> exec_revoke_local_genesis_blockers(state)
        {:error, reason} -> {:stop, reason, {:error, :capability_store_unavailable}, state}
      end
    end

    defp dispatch_call({:put_fixture, cap}, _from, state) do
      case migrate_state(state) do
        {:ok, state} -> exec_put(cap, state)
        {:error, reason} -> {:stop, reason, {:error, :capability_store_unavailable}, state}
      end
    end

    defp dispatch_call({:revoke_fixture, capability_id}, _from, state) do
      case migrate_state(state) do
        {:ok, state} -> exec_revoke(capability_id, state)
        {:error, reason} -> {:stop, reason, {:error, :capability_store_unavailable}, state}
      end
    end

    defp dispatch_call({:revoke_all_fixture, principal_id}, _from, state) do
      case migrate_state(state) do
        {:ok, state} -> exec_revoke_all(principal_id, state)
        {:error, reason} -> {:stop, reason, {:error, :capability_store_unavailable}, state}
      end
    end

    defp dispatch_call({:cascade_revoke_fixture, capability_id}, _from, state) do
      case migrate_state(state) do
        {:ok, state} -> exec_cascade_revoke(capability_id, state)
        {:error, reason} -> {:stop, reason, {:error, :capability_store_unavailable}, state}
      end
    end

    defp dispatch_call({:revoke_by_scope_fixture, scope_field, scope_value}, _from, state) do
      case migrate_state(state) do
        {:ok, state} -> exec_revoke_by_scope(scope_field, scope_value, state)
        {:error, reason} -> {:stop, reason, {:error, :capability_store_unavailable}, state}
      end
    end

    defp dispatch_call({:increment_usage_fixture, capability_id}, _from, state) do
      increment_usage_reply(capability_id, state)
    end

    defp dispatch_call({:acknowledged_put_fixture, cap}, _from, state) do
      case migrate_state(state) do
        {:ok, state} -> exec_acknowledged_put(cap, state)
        {:error, reason} -> {:stop, reason, {:error, :capability_store_unavailable}, state}
      end
    end

    defp dispatch_call({:acknowledged_revoke_fixture, capability_id}, _from, state) do
      case migrate_state(state) do
        {:ok, state} -> exec_acknowledged_revoke(capability_id, state)
        {:error, reason} -> {:stop, reason, {:error, :capability_store_unavailable}, state}
      end
    end

    defp dispatch_call({:acknowledged_revoke_fixture, capability_id, fence}, _from, state) do
      case migrate_state(state) do
        {:ok, state} -> exec_acknowledged_revoke_fenced(capability_id, fence, state)
        {:error, reason} -> {:stop, reason, {:error, :capability_store_unavailable}, state}
      end
    end
  end

  defp dispatch_call(:mutation_audit_status, _from, state) do
    {:reply, {:ok, CapabilityMutationAudit.last_status()}, state}
  end

  defp dispatch_call(:reconcile_authority_audit, {pid, _tag}, state) do
    reply =
      if AuthorityAuditConsumer.authorized?(pid),
        do: CapabilityMutationAudit.reconcile(),
        else: {:error, :unauthorized_audit_consumer}

    {:reply, reply, state}
  end

  defp dispatch_call({:get, capability_id}, _from, state) do
    {:reply, lookup_capability(state, capability_id), state}
  end

  defp dispatch_call({:list_for_principal, principal_id, opts}, _from, state) do
    caps = principal_capabilities(state, principal_id, Keyword.get(opts, :include_expired, false))

    {:reply, {:ok, caps}, state}
  end

  defp dispatch_call(:list_principals, _from, state) do
    {:reply, {:ok, for({principal_id, [_ | _]} <- state.by_principal, do: principal_id)}, state}
  end

  defp dispatch_call({:authorization_view, actor_id, capability_id}, _from, state) do
    caps = principal_capabilities(state, actor_id, false)
    cap = lookup_capability(state, capability_id)
    {:reply, {:ok, authorization_view_revision(), caps, cap}, state}
  end

  defp dispatch_call({:find_authorizing, principal_id, resource_uri}, _from, state) do
    cap_ids = Map.get(state.by_principal, principal_id, [])

    result =
      cap_ids
      |> Enum.map(&Map.get(state.by_id, &1))
      |> Enum.reject(&is_nil/1)
      |> Enum.find(fn cap ->
        Capability.valid?(cap) and authorizes_resource?(cap, resource_uri) and
          signature_acceptable?(cap) and delegation_chain_valid?(cap)
      end)
      |> case do
        nil -> {:error, :not_found}
        cap -> {:ok, cap}
      end

    {:reply, result, state}
  end

  defp dispatch_call({:list_valid_for_principal, principal_id, opts}, _from, state) do
    now = DateTime.utc_now()

    scope_context = [
      session_id: Keyword.get(opts, :session_id),
      task_id: Keyword.get(opts, :task_id),
      principal_scope: Keyword.get(opts, :principal_scope)
    ]

    caps =
      state.by_principal
      |> Map.get(principal_id, [])
      |> Enum.map(&Map.get(state.by_id, &1))
      |> Enum.reject(&(is_nil(&1) or disclosure_namespaced?(&1)))
      |> Enum.filter(&candidate_cheaply_valid?(&1, principal_id, scope_context, now))
      |> verify_ordinary_candidates()

    {:reply, {:ok, caps}, state}
  rescue
    _ -> {:reply, {:ok, []}, state}
  catch
    :exit, _ -> {:reply, {:ok, []}, state}
    :throw, _ -> {:reply, {:ok, []}, state}
  end

  defp dispatch_call(
         {:get_valid_disclosure, capability_id, principal_id, scope_context},
         _from,
         state
       ) do
    now = DateTime.utc_now()

    result =
      case Map.get(state.by_id, capability_id) do
        nil ->
          {:error, :not_found}

        cap ->
          cond do
            not disclosure_namespaced?(cap) ->
              {:error, :not_disclosure_capability}

            cap.principal_id != principal_id ->
              {:error, :disclosure_capability_wrong_principal}

            not candidate_cheaply_valid?(cap, principal_id, scope_context, now) ->
              {:error, :disclosure_capability_rejected}

            not disclosure_time_candidate?(cap, now) ->
              {:error, :disclosure_capability_rejected}

            not authority_signature_ok?(cap) or not delegation_chain_valid?(cap) ->
              {:error, :disclosure_capability_rejected}

            true ->
              {:ok, cap}
          end
      end

    {:reply, result, state}
  rescue
    _ -> {:reply, {:error, :disclosure_capability_validation_error}, state}
  catch
    :exit, _ -> {:reply, {:error, :disclosure_capability_validation_unavailable}, state}
    :throw, _ -> {:reply, {:error, :disclosure_capability_validation_unavailable}, state}
  end

  defp dispatch_call(
         {:get_valid_exact_ordinary, capability_id, principal_id, resource_uri, scope_context},
         _from,
         state
       ) do
    now = DateTime.utc_now()

    result =
      case Map.get(state.by_id, capability_id) do
        %Capability{} = cap ->
          if exact_ordinary_capability_valid?(
               cap,
               capability_id,
               principal_id,
               resource_uri,
               scope_context,
               now
             ) do
            {:ok, cap}
          else
            {:error, :exact_capability_rejected}
          end

        _ ->
          {:error, :not_found}
      end

    {:reply, result, state}
  rescue
    _ -> {:reply, {:error, :exact_capability_validation_error}, state}
  catch
    :exit, _ -> {:reply, {:error, :exact_capability_validation_unavailable}, state}
    :throw, _ -> {:reply, {:error, :exact_capability_validation_unavailable}, state}
  end

  defp dispatch_call(
         {:get_valid_selected_ordinary, capability_id, principal_id, resource_uri, digest},
         _from,
         state
       ) do
    result =
      with %Capability{} = cap <- Map.get(state.by_id, capability_id),
           true <-
             selected_ordinary_capability_valid?(
               cap,
               capability_id,
               principal_id,
               resource_uri,
               digest,
               DateTime.utc_now()
             ) do
        {:ok, cap}
      else
        _ -> {:error, :selected_capability_rejected}
      end

    {:reply, result, state}
  rescue
    _ -> {:reply, {:error, :selected_capability_rejected}, state}
  catch
    _, _ -> {:reply, {:error, :selected_capability_rejected}, state}
  end

  defp dispatch_call({:revoke, _capability_id}, _from, state),
    do: {:reply, {:error, :capability_mutation_unauthorized}, state}

  defp dispatch_call({:revoke_all, _principal_id}, _from, state),
    do: {:reply, {:error, :capability_mutation_unauthorized}, state}

  defp dispatch_call({:revoke_authorized, operation, target, receipt}, _from, state) do
    case migrate_state(state) do
      {:ok, state} ->
        exec_revoke_authorized(operation, target, receipt, state)

      {:error, reason} ->
        {:stop, reason, {:error, :capability_store_unavailable}, state}
    end
  end

  defp dispatch_call(:stats, _from, state) do
    stats =
      Map.merge(state.stats, %{
        active_capabilities: map_size(state.by_id),
        principals_with_capabilities: map_size(state.by_principal),
        quota_max_per_agent: Config.max_capabilities_per_agent(),
        quota_max_global: Config.max_global_capabilities(),
        quota_max_delegation_depth: Config.max_delegation_depth(),
        quota_enforcement_enabled: Config.quota_enforcement_enabled?()
      })

    {:reply, stats, state}
  end

  defp dispatch_call({:increment_usage, _capability_id}, _from, state),
    do: {:reply, {:error, :capability_mutation_unauthorized}, state}

  defp dispatch_call({:consume_usage, _capability_id, _max_uses}, _from, state),
    do: {:reply, {:error, :capability_mutation_unauthorized}, state}

  defp dispatch_call({:consume_usage_authorized, proof}, {caller, _tag}, state) do
    with {:ok, %{capability: %Capability{} = submitted} = payload} <-
           ReceiptIssuanceProof.admit(proof, caller, :capability_usage),
         true <- map_size(payload) == 1,
         %Capability{} = authoritative <- Map.get(state.by_id, submitted.id),
         true <- authoritative == submitted,
         max_uses when is_integer(max_uses) and max_uses > 0 <- authoritative.max_uses do
      consume_usage_reply(authoritative, max_uses, state)
    else
      nil -> {:reply, {:error, :not_found}, state}
      _ -> {:reply, {:error, :capability_mutation_unauthorized}, state}
    end
  end

  defp dispatch_call({:revoke_by_scope, _scope_field, _scope_value}, _from, state),
    do: {:reply, {:error, :capability_mutation_unauthorized}, state}

  defp dispatch_call({:cascade_revoke, _capability_id}, _from, state),
    do: {:reply, {:error, :capability_mutation_unauthorized}, state}

  # ===========================================================================
  # Acknowledged exact mutation handlers (Phase 4C C3A).
  #
  # Acknowledged put pre-arms a bounded uncertainty intent, then runs the body
  # against that armed state. Any rescue/exit/throw replies :outcome_unknown
  # with the ARMED state (incoming + pending intent), not the raw incoming
  # state, so a post-admission ambiguity retains the ledger entry. Durable
  # admission is the only irreversible effect; uncommitted live mutations are
  # not retained; finalize_acknowledged_put_intent/2 clears the exact-id
  # intent on every definitive outcome and keeps it on :outcome_unknown.
  # Retry reconciles idempotently from durable truth.
  # ===========================================================================
  defp dispatch_call({:acknowledged_put, _cap}, _from, state) do
    {:reply, {:error, :capability_mutation_unauthorized}, state}
  end

  defp dispatch_call({:acknowledged_put_authorized, _cap, :genesis, _receipt}, _from, state),
    do: {:reply, {:error, :capability_mutation_unauthorized}, state}

  defp dispatch_call({:acknowledged_put_authorized, cap, operation, receipt}, _from, state) do
    case migrate_state(state) do
      {:ok, state} ->
        exec_acknowledged_put_authorized(cap, operation, receipt, state)

      {:error, reason} ->
        {:stop, reason, {:error, :capability_store_unavailable}, state}
    end
  end

  defp dispatch_call({:acknowledged_revoke, _capability_id}, _from, state),
    do: {:reply, {:error, :capability_mutation_unauthorized}, state}

  defp dispatch_call({:acknowledged_revoke_authorized, fence, receipt}, _from, state) do
    case migrate_state(state) do
      {:ok, state} ->
        exec_acknowledged_revoke_authorized(fence, receipt, state)

      {:error, reason} ->
        {:stop, reason, {:error, :capability_store_unavailable}, state}
    end
  end

  defp dispatch_call({:prepare_acknowledged_revoke, capability_id}, _from, state) do
    case migrate_state(state) do
      {:ok, state} ->
        exec_prepare_acknowledged_revoke(capability_id, state)

      {:error, reason} ->
        {:stop, reason, {:error, :capability_store_unavailable}, state}
    end
  end

  defp dispatch_call({:prepare_acknowledged_revoke_expected, expected}, _from, state) do
    case migrate_state(state) do
      {:ok, state} ->
        exec_prepare_acknowledged_revoke_expected(expected, state)

      {:error, reason} ->
        {:stop, reason, {:error, :capability_store_unavailable}, state}
    end
  end

  defp dispatch_call({:acknowledged_revoke, _capability_id, _fence}, _from, state),
    do: {:reply, {:error, :capability_mutation_unauthorized}, state}

  defp dispatch_call(_request, _from, state) do
    {:reply, {:error, :unsupported_request}, state}
  end

  defp raw_read_request?(request)
       when request in [:list_principals, :mutation_audit_status, :stats],
       do: true

  defp raw_read_request?({:get, _capability_id}), do: true
  defp raw_read_request?({:list_for_principal, _principal_id, _opts}), do: true
  defp raw_read_request?({:authorization_view, _actor_id, _capability_id}), do: true
  defp raw_read_request?({:find_authorizing, _principal_id, _resource_uri}), do: true
  defp raw_read_request?({:list_valid_for_principal, _principal_id, _opts}), do: true

  defp raw_read_request?({:get_valid_disclosure, _id, _principal, _scope_context}),
    do: true

  defp raw_read_request?({:get_valid_exact_ordinary, _id, _principal, _resource, _scope}),
    do: true

  defp raw_read_request?({:get_valid_selected_ordinary, _id, _principal, _resource, _digest}),
    do: true

  defp raw_read_request?({:prepare_acknowledged_revoke, _capability_id}), do: true
  defp raw_read_request?({:prepare_acknowledged_revoke_expected, _expected}), do: true
  defp raw_read_request?(_request), do: false

  @impl true
  def handle_info(message, %{initialization: initialization} = state)
      when initialization != :ready do
    case Arbor.Custody.handle_authenticated_call(message, state.authenticated_calls) do
      {:authenticated, _caller, _request, reply_to} ->
        :ok =
          Arbor.Custody.reply_authenticated_call(
            reply_to,
            {:error, :capability_store_unavailable}
          )

        {:noreply, state}

      _other ->
        {:noreply, state}
    end
  end

  @impl true
  def handle_info(:cleanup, state) do
    case migrate_state(state) do
      {:ok, state} ->
        exec_cleanup(state)

      {:error, reason} ->
        {:stop, reason, state}
    end
  end

  # Handle distributed capability signals from other nodes
  @impl true
  def handle_info({:signal_received, delivery_ref, signal}, state) do
    if SignalSync.admit_delivery?(state.signal_sync, delivery_ref, signal) do
      case migrate_state(state) do
        {:ok, state} ->
          exec_signal_received(signal, state)

        {:error, reason} ->
          {:stop, reason, state}
      end
    else
      {:noreply, state}
    end
  end

  @impl true
  def handle_info(message, state) do
    case Arbor.Custody.handle_authenticated_call(message, state.authenticated_calls) do
      {:authenticated, caller, request, reply_to} ->
        case dispatch_call(request, {caller, reply_to}, state) do
          {:reply, reply, next_state} ->
            publish_authorization_view_change(state, next_state)
            :ok = Arbor.Custody.reply_authenticated_call(reply_to, reply)
            {:noreply, next_state}

          {:stop, reason, reply, next_state} ->
            :ok = Arbor.Custody.reply_authenticated_call(reply_to, reply)
            {:stop, reason, next_state}
        end

      result when result in [:pending, :expired, :rejected] ->
        {:noreply, state}

      :unrecognized ->
        case SignalSync.handle_info(message, state.signal_sync) do
          {:ok, signal_sync} ->
            {:noreply, %{state | signal_sync: signal_sync}}

          {:stop, reason, signal_sync} ->
            {:stop, reason, %{state | signal_sync: signal_sync}}

          :unhandled ->
            {:noreply, state}
        end
    end
  end

  @impl true
  def terminate(_reason, state) do
    SignalSync.release(Map.get(state, :signal_sync))
  end

  # OTP release-upgrade path. Development code reload does NOT invoke this —
  # the lazy migrate_state/1 call at the top of every C3A-field-touching
  # callback covers reloads. Unlike the lazy path, code_change/3 ALWAYS forces
  # deep validation of a current-version state (even one carrying a valid
  # certificate), so an upgrade boundary never trusts a pre-existing
  # certificate. Absent state_version migrates; present nil or any unsupported
  # value fails closed with the fixed bounded reason.
  @impl true
  def code_change(_old_vsn, state, _extra) do
    invalidate_authorization_views()

    case fetch_state_version(state) do
      :absent ->
        migrate_legacy(state)

      {:present, @current_state_version} ->
        deep_validate_and_certify(state)

      {:present, _nil_or_unsupported} ->
        {:error, :unsupported_state_version}
    end
  end

  defp principal_capabilities(state, principal_id, include_expired) do
    state.by_principal
    |> Map.get(principal_id, [])
    |> Enum.map(&Map.get(state.by_id, &1))
    |> Enum.reject(&is_nil/1)
    |> maybe_filter_expired(include_expired)
  end

  defp lookup_capability(state, capability_id) do
    case Map.get(state.by_id, capability_id) do
      nil -> {:error, :not_found}
      cap -> check_expiration(cap)
    end
  end

  defp authorization_view_revision do
    case :ets.lookup(@owner_directory, :authorization_view_revision) do
      [{:authorization_view_revision, revision}] -> revision
      [] -> invalidate_authorization_views()
    end
  end

  # The revision marks publication of the live authorization projection.
  # A reader can linearize against it without calling back into the store.
  defp publish_authorization_view_change(previous, next) do
    if previous.by_id !== next.by_id or previous.by_principal !== next.by_principal do
      invalidate_authorization_views()
    end
  end

  defp invalidate_authorization_views do
    if :ets.info(@owner_directory, :owner) == self() do
      revision = make_ref()
      true = :ets.insert(@owner_directory, {:authorization_view_revision, revision})
      revision
    end
  end

  # ===========================================================================
  # C3A lazy-normalization callback bodies (Phase 4C C3A).
  #
  # Each wrapped handle_call/handle_info above delegates its body here so the
  # handle_* clauses stay grouped. Every body runs ONLY after migrate_state/1
  # has normalized (or validated) the live state; a migration failure stops the
  # server before any of these run.
  # ===========================================================================

  defp exec_put(cap, state) do
    case check_capability_id_occupancy(state, cap) do
      :ok -> exec_put_unoccupied(cap, state)
      {:error, _} = error -> {:reply, error, state}
    end
  end

  defp exec_put_unoccupied(cap, state) do
    case check_quotas(state, cap) do
      :ok ->
        # Deduplicate: if a capability with the same principal+resource already exists,
        # replace it instead of appending (prevents unbounded growth from re-grants)
        replaced_id = existing_capability_id(state, cap)

        case replaced_id do
          nil ->
            case persist_capability(cap, acknowledged: true) do
              :ok ->
                state = add_capability_to_state(state, cap)
                emit_capability_signal(state, :capability_granted, cap)
                {:reply, {:ok, :stored}, state}

              {:error, _} = error ->
                {:reply, error, state}
            end

          id ->
            existing_cap = Map.fetch!(state.by_id, id)

            case replace_persisted_capability(existing_cap, cap) do
              :ok ->
                {state, ^id} = maybe_replace_existing(state, cap)
                state = add_capability_to_state(state, cap)

                if existing_cap.id != cap.id do
                  emit_revocation_signal(
                    state,
                    :capability_revoked,
                    [existing_cap.id],
                    existing_cap.principal_id
                  )
                end

                emit_capability_signal(state, :capability_granted, cap)
                {:reply, {:ok, :stored}, state}

              {:error, reason} = error ->
                Logger.error(
                  "Capability replacement failed for #{cap.id}; " <>
                    "superseded #{id} was retained: #{inspect(reason)}"
                )

                {:reply, error, state}
            end
        end

      {:error, _} = error ->
        {:reply, error, state}
    end
  end

  defp check_capability_id_occupancy(state, cap) do
    case Map.get(state.by_id, cap.id) do
      nil ->
        :ok

      %{principal_id: principal_id, resource_uri: resource_uri}
      when principal_id == cap.principal_id and resource_uri == cap.resource_uri ->
        :ok

      _ ->
        {:error, :id_conflict}
    end
  end

  # The receipt was issued against an earlier state of this store, and it does
  # not cover the delegation chain. So what a later revocation relies on is
  # checked in the call that stores the capability:
  #
  # - Its parent is live. Otherwise it would be stored after that parent was
  #   revoked.
  # - Its chain names every ancestor.
  # - It does not replace an ancestor. That one would be gone without a
  #   revocation, and nobody could revoke it any more.
  defp check_delegation_source(state, :delegate, cap) do
    with %Capability{} = parent <- Map.get(state.by_id, cap.parent_capability_id),
         true <- exact_delegation_chain_valid?(cap),
         true <- Signer.extends_chain?(cap, parent),
         false <- existing_capability_id(state, cap) in Enum.map(ancestors(cap), &elem(&1, 0)) do
      :ok
    else
      _ -> {:error, :capability_mutation_unauthorized}
    end
  end

  defp check_delegation_source(_state, _operation, _cap), do: :ok

  defp exec_put_authorized(cap, operation, receipt, state) do
    with :ok <- consume_capability_mutation(receipt, operation, cap),
         :ok <- check_delegation_source(state, operation, cap),
         {:ok, signed_cap} <- sign_capability_from_store(cap) do
      case exec_put(signed_cap, state) do
        {:reply, {:ok, :stored}, next} -> {:reply, {:ok, signed_cap}, next}
        {:reply, {:error, _reason} = error, next} -> {:reply, error, next}
        other -> other
      end
    else
      {:error, _reason} = error -> {:reply, error, state}
      _ -> {:reply, {:error, :capability_mutation_unauthorized}, state}
    end
  end

  # First-run local genesis. This owner is the single serialized writer of
  # capability state: every grant, fixture, restore and remote hydration
  # passes through this mailbox. Deciding "genesis is open" and storing the
  # capability in one call therefore admits at most one genesis, and no other
  # grant can interleave between the check and the put.
  defp exec_put_local_genesis_authorized(cap, receipt, state) do
    with :ok <- consume_capability_mutation(receipt, :genesis, cap),
         :ok <- admit_local_genesis(state),
         {:ok, signed_cap} <- sign_capability_from_store(cap) do
      case exec_put(signed_cap, state) do
        {:reply, {:ok, :stored}, next} -> {:reply, {:ok, signed_cap}, next}
        {:reply, {:error, _reason} = error, next} -> {:reply, error, next}
        other -> other
      end
    else
      {:error, _reason} = error -> {:reply, error, state}
      _ -> {:reply, {:error, :capability_mutation_unauthorized}, state}
    end
  end

  # Genesis is open only while no stored capability grants
  # `arbor://security/grant/<fresh random probe>`, i.e. no wildcard grant-holder
  # (`arbor://**`, `arbor://security/**`, `arbor://security/grant/*` ...)
  # exists for any principal. Deliberately stricter than "currently valid":
  # a not-yet-valid or unverifiable wildcard grant still closes genesis; only
  # an expired one does not.
  defp admit_local_genesis(state) do
    probe = local_genesis_probe()
    now = DateTime.utc_now()

    if Enum.any?(state.by_id, fn {_id, cap} -> local_genesis_blocker?(cap, probe, now) end),
      do: {:error, :genesis_closed},
      else: :ok
  rescue
    _ -> {:error, :genesis_closed}
  end

  defp local_genesis_probe do
    "arbor://security/grant/genesis_probe_" <>
      Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)
  end

  defp local_genesis_blocker?(%Capability{} = cap, probe, now) do
    not_expired? =
      is_nil(cap.expires_at) or
        not match?(%DateTime{}, cap.expires_at) or
        DateTime.compare(cap.expires_at, now) == :gt

    not_expired? and authorizes_resource?(cap, probe)
  rescue
    _ -> true
  end

  defp local_genesis_blocker?(_entry, _probe, _now), do: true

  if Mix.env() == :test do
    defp exec_revoke_local_genesis_blockers(state) do
      probe = local_genesis_probe()
      now = DateTime.utc_now()

      ids =
        for {id, cap} <- state.by_id, local_genesis_blocker?(cap, probe, now), do: id

      {revoked, failed, next} =
        Enum.reduce(ids, {0, 0, state}, fn id, {revoked, failed, acc} ->
          # A blocker delegated from an earlier blocker went with its parent.
          if Map.has_key?(acc.by_id, id) do
            case exec_revoke(id, acc) do
              {:reply, :ok, next} -> {revoked + 1, failed, next}
              {:reply, _error, next} -> {revoked, failed + 1, next}
            end
          else
            {revoked + 1, failed, acc}
          end
        end)

      if failed == 0,
        do: {:reply, {:ok, revoked}, next},
        else: {:reply, {:error, {:partial_revocation, revoked, failed}}, next}
    end
  end

  defp exec_revoke_authorized(operation, target, receipt, state)

  defp exec_revoke_authorized(operation, fence, receipt, state)
       when operation in [:revoke, :cascade_revoke] do
    with {:ok, capability_id} <- verify_current_revocation_fence(state, fence),
         :ok <- consume_capability_revocation(receipt, operation, fence) do
      case operation do
        :revoke -> exec_revoke(capability_id, state)
        :cascade_revoke -> exec_cascade_revoke(capability_id, state)
      end
    else
      {:error, :not_found} -> {:reply, {:error, :not_found}, state}
      {:error, _reason} = error -> {:reply, error, state}
      _ -> {:reply, {:error, :capability_mutation_unauthorized}, state}
    end
  end

  defp exec_revoke_authorized(:revoke_all, principal_id, receipt, state) do
    with :ok <- validate_revocation_target(principal_id),
         :ok <- consume_capability_revocation(receipt, :revoke_all, principal_id) do
      exec_revoke_all(principal_id, state)
    else
      {:error, _reason} = error -> {:reply, error, state}
      _ -> {:reply, {:error, :capability_mutation_unauthorized}, state}
    end
  end

  defp exec_revoke_authorized(
         :revoke_by_scope,
         {scope_field, scope_value} = target,
         receipt,
         state
       )
       when scope_field in [:session_id, :task_id] do
    with :ok <- validate_revocation_target(scope_value),
         :ok <- consume_capability_revocation(receipt, :revoke_by_scope, target) do
      exec_revoke_by_scope(scope_field, scope_value, state)
    else
      {:error, _reason} = error -> {:reply, error, state}
      _ -> {:reply, {:error, :capability_mutation_unauthorized}, state}
    end
  end

  defp exec_revoke_authorized(_operation, _target, _receipt, state),
    do: {:reply, {:error, :capability_mutation_unauthorized}, state}

  defp verify_current_revocation_fence(state, fence) do
    capability_id = if is_map(fence), do: Map.get(fence, :capability_id)

    with %Capability{} = cap <- Map.get(state.by_id, capability_id),
         :ok <- verify_revocation_fence_for_cap(fence, cap) do
      {:ok, capability_id}
    else
      nil -> {:error, :not_found}
      _ -> {:error, :capability_mutation_unauthorized}
    end
  rescue
    _ -> {:error, :capability_mutation_unauthorized}
  catch
    _, _ -> {:error, :capability_mutation_unauthorized}
  end

  defp verify_revocation_fence_for_cap(fence, %Capability{} = cap) do
    with true <-
           is_map(fence) and map_size(fence) == 3 and
             Enum.sort(Map.keys(fence)) == [:capability_digest, :capability_id, :principal_id],
         capability_id when is_binary(capability_id) <- Map.get(fence, :capability_id),
         principal_id when is_binary(principal_id) <- Map.get(fence, :principal_id),
         digest when is_binary(digest) <- Map.get(fence, :capability_digest),
         :ok <- validate_revocation_target(capability_id),
         :ok <- validate_revocation_target(principal_id),
         true <- byte_size(digest) == 64 and Regex.match?(~r/\A[0-9a-f]{64}\z/, digest),
         true <- cap.id == capability_id and cap.principal_id == principal_id,
         true <- capability_digest(cap) == digest do
      :ok
    else
      _ -> {:error, :capability_mutation_unauthorized}
    end
  rescue
    _ -> {:error, :capability_mutation_unauthorized}
  catch
    _, _ -> {:error, :capability_mutation_unauthorized}
  end

  defp validate_revocation_target(value)
       when is_binary(value) and byte_size(value) in 1..512 do
    if String.valid?(value) and not String.contains?(value, <<0>>),
      do: :ok,
      else: {:error, :capability_mutation_unauthorized}
  end

  defp validate_revocation_target(_value),
    do: {:error, :capability_mutation_unauthorized}

  defp capability_digest(cap) do
    cap
    |> Capability.signing_payload()
    |> then(&:crypto.hash(:sha256, &1))
    |> Base.encode16(case: :lower)
  end

  defp consume_capability_revocation(receipt, operation, target) do
    case SystemAuthority.consume_capability_revocation_attestation(receipt, operation, target) do
      :ok -> :ok
      {:error, _reason} -> {:error, :capability_mutation_unauthorized}
      _ -> {:error, :capability_mutation_unauthorized}
    end
  rescue
    _ -> {:error, :capability_mutation_unauthorized}
  catch
    _, _ -> {:error, :capability_mutation_unauthorized}
  end

  defp exec_revoke(capability_id, state) do
    case Map.get(state.by_id, capability_id) do
      nil ->
        {:reply, {:error, :not_found}, state}

      cap ->
        case revoke_descendants(state, [capability_id]) do
          {:ok, state, _descendants} ->
            case delete_persisted_capability(capability_id) do
              :ok ->
                next =
                  state
                  |> revoke_capability_ids([capability_id])
                  |> update_in([:stats, :total_revoked], &(&1 + 1))

                emit_revocation_signal(
                  next,
                  :capability_revoked,
                  [capability_id],
                  cap.principal_id
                )

                emit_explicit_revocation_signal(next, capability_id)

                {:reply, :ok, next}

              {:error, _} = error ->
                {:reply, error, state}
            end

          {:error, state, revoked, failed} ->
            {:reply, reduction_result(revoked, failed), state}
        end
    end
  end

  # A delegated capability draws its authority from its parent, so it does not
  # outlive an explicit revocation of that parent. Every explicit revocation
  # (single, acknowledged, by principal, by scope) therefore takes the
  # descendants with it, whoever holds them. Replacing or consuming a
  # capability is not a revocation and leaves delegations alone. They go when
  # one of their other ancestors is revoked, see delegation_index/1.
  #
  # Descendants go first, leaves before the capabilities they were delegated
  # from, and a capability is deleted only once everything below it is gone.
  # If a durable delete fails, every ancestor of that capability stays,
  # including the roots, and the caller gets an error. The delegation index
  # then still leads from the root to the survivor, so a retry of the same
  # revocation finds it and finishes the job. Deleting a parent while a child
  # of it survives would strand that child where no later revocation looks.
  #
  # Returns the state with the deleted descendants removed and signalled.
  defp revoke_descendants(state, roots) do
    index = delegation_index(state)

    {status, {deleted, failed}} =
      Enum.reduce(roots, {:ok, {[], []}}, fn root, {status, acc} ->
        merge_subtree_status(status, delete_children(index, root, [], acc))
      end)

    # `deleted` can contain a root: a delegated copy inherits its parent's
    # session and task, so a scope revocation routinely names both. It was
    # deleted durably as a descendant and must leave memory with the rest;
    # callers skip roots that are already gone.
    next =
      state
      |> revoke_capability_ids(deleted)
      |> update_in([:stats, :total_revoked], &(&1 + length(deleted)))
      |> update_in([:stats, :total_cascade_revoked], &(&1 + length(deleted)))

    if deleted != [] do
      emit_revocation_signal(next, :capabilities_cascade_revoked, deleted, nil)
    end

    case status do
      :ok -> {:ok, next, deleted}
      :blocked -> {:error, next, length(deleted), failed}
    end
  end

  # What descends from a capability, by its id, and what a principal has
  # delegated, by `{:delegator, principal_id}`.
  #
  # `by_parent` does not lead to all of it. A capability can leave the store
  # without being revoked: used up, replaced, or not restored after a restart.
  # What was delegated from it stays valid, but is listed only under the id that
  # is gone. The signed chain of a capability names every ancestor, whether it
  # is still there or not. `by_parent` adds what was stored without a chain.
  defp delegation_index(state) do
    for {id, cap} <- state.by_id,
        {ancestor_id, delegator_id} <- ancestors(cap),
        source <- [ancestor_id, {:delegator, delegator_id}],
        reduce: state.by_parent do
      index -> Map.update(index, source, [id], &[id | List.wrap(&1)])
    end
  end

  # The capabilities this one descends from, each with the principal that
  # delegated it. A record that was stored and loaded again has string keys.
  defp ancestors(cap) do
    for record <- List.wrap(cap.delegation_chain), is_map(record) do
      {Map.get(record, :parent_capability_id) || Map.get(record, "parent_capability_id"),
       Map.get(record, :delegator_id) || Map.get(record, "delegator_id")}
    end
  end

  # `path` is the line of capabilities this walk came through. They are deleted
  # after `id`. Whoever delegates chooses the id of the new capability, so the
  # index can lead back into that line.
  defp delete_children(index, id, path, acc) do
    index
    |> Map.get(id)
    |> List.wrap()
    |> Enum.reduce({:ok, acc}, fn child, {status, acc} ->
      merge_subtree_status(status, delete_subtree(index, child, [id | path], acc))
    end)
  end

  # `failed` holds both the capabilities whose delete failed and the ancestors
  # that were therefore not attempted.
  defp delete_subtree(index, id, path, {deleted, failed} = acc) do
    cond do
      id in deleted or id in path ->
        {:ok, acc}

      id in failed ->
        {:blocked, acc}

      true ->
        case delete_children(index, id, path, acc) do
          {:ok, {deleted, failed}} ->
            if delete_persisted_capability(id) == :ok,
              do: {:ok, {[id | deleted], failed}},
              else: {:blocked, {deleted, [id | failed]}}

          {:blocked, {deleted, failed}} ->
            {:blocked, {deleted, [id | failed]}}
        end
    end
  end

  defp merge_subtree_status(:ok, {:ok, acc}), do: {:ok, acc}
  defp merge_subtree_status(_status, {_result, acc}), do: {:blocked, acc}

  # `:capability_revoked` is also what replacement and usage exhaustion emit,
  # and those leave delegations alone, so a peer must not cascade on it. An
  # explicit revocation says so with a second signal of a type that only
  # explicit revocations use; peers follow their own delegation index on that.
  defp emit_explicit_revocation_signal(state, capability_id),
    do: emit_revocation_signal(state, :capabilities_cascade_revoked, [capability_id], nil)

  defp descendant_ids(state, roots) do
    state
    |> delegation_index()
    |> collect_cascade_ids(roots, MapSet.new())
    |> MapSet.difference(MapSet.new(roots))
    |> MapSet.to_list()
  end

  defp exec_revoke_all(principal_id, state) do
    requested_ids = Map.get(state.by_principal, principal_id, [])

    # What this principal delegated goes too, also from a capability it no
    # longer holds.
    case revoke_descendants(state, [{:delegator, principal_id} | requested_ids]) do
      {:ok, state, descendants} ->
        # A descendant held by this same principal was a root too; it is gone.
        remaining = Enum.filter(requested_ids, &Map.has_key?(state.by_id, &1))
        {cap_ids, failed} = delete_capability_ids(remaining)
        count = length(cap_ids) + length(descendants)

        # The shared helper clears every index (by_issuer, by_parent and by_usage
        # included), as single and cascade revocation do. Stale parent entries made
        # a later cascade revisit revoked children; stale usage counts carried over
        # to a capability stored again under the same id.
        state =
          state
          |> revoke_capability_ids(cap_ids)
          |> put_in([:by_principal, principal_id], remaining -- cap_ids)
          |> update_in([:stats, :total_revoked], &(&1 + length(cap_ids)))

        if cap_ids != [] do
          emit_revocation_signal(state, :capabilities_revoked_all, cap_ids, principal_id)
        end

        {:reply, reduction_result(count, failed), state}

      {:error, state, revoked, failed} ->
        {:reply, reduction_result(revoked, failed), state}
    end
  end

  defp exec_revoke_by_scope(scope_field, scope_value, state) do
    matching_ids =
      state.by_id
      |> Enum.filter(fn {_id, cap} -> Map.get(cap, scope_field) == scope_value end)
      |> Enum.map(fn {id, _cap} -> id end)

    case revoke_descendants(state, matching_ids) do
      {:ok, state, descendants} ->
        remaining = Enum.filter(matching_ids, &Map.has_key?(state.by_id, &1))
        {deleted, failed} = delete_capability_ids(remaining)
        count = length(deleted) + length(descendants)

        state =
          state
          |> revoke_capability_ids(deleted)
          |> update_in([:stats, :total_revoked], &(&1 + length(deleted)))

        if deleted != [] do
          emit_revocation_signal(state, :capabilities_scope_revoked, deleted, nil)
        end

        {:reply, reduction_result(count, failed), state}

      {:error, state, revoked, failed} ->
        {:reply, reduction_result(revoked, failed), state}
    end
  end

  defp exec_cascade_revoke(capability_id, state) do
    case Map.get(state.by_id, capability_id) do
      nil ->
        {:reply, {:error, :not_found}, state}

      _cap ->
        # This one and everything delegated from it, leaves first; see
        # revoke_descendants/2 for why a failure keeps the ancestors.
        {_status, {all_ids, failed}} =
          delete_subtree(delegation_index(state), capability_id, [], {[], []})

        count = length(all_ids)

        state =
          state
          |> revoke_capability_ids(all_ids)
          |> update_in([:stats, :total_revoked], &(&1 + count))
          |> update_in([:stats, :total_cascade_revoked], &(&1 + count))

        if all_ids != [] do
          emit_revocation_signal(state, :capabilities_cascade_revoked, all_ids, nil)
        end

        {:reply, reduction_result(count, failed), state}
    end
  end

  defp delete_capability_ids(ids),
    do: Enum.split_with(ids, &(delete_persisted_capability(&1) == :ok))

  defp reduction_result(count, []), do: {:ok, count}
  defp reduction_result(count, failed), do: {:error, {:partial_revocation, count, length(failed)}}

  defp exec_acknowledged_put(signed_cap, state) do
    # Arm a bounded, fail-closed resource intent BEFORE any potentially
    # ambiguous mutation. The intent is threaded as the rescue/catch fallback
    # state so it survives an exit at or after a durable admission (where the
    # only irreversible effect may have already committed). A single funnel
    # (finalize_acknowledged_put_intent/2) clears it on every definitive
    # outcome and retains it on :outcome_unknown.
    case arm_admission_intent(state, signed_cap) do
      {:ok, armed} ->
        try do
          do_acknowledged_put(signed_cap, armed)
        rescue
          _ -> {:reply, {:error, :outcome_unknown}, armed}
        catch
          _, _ -> {:reply, {:error, :outcome_unknown}, armed}
        end
        |> finalize_acknowledged_put_intent(signed_cap.id)

      {:error, :id_conflict} ->
        # A mismatched same-id retry against a retained outcome-unknown intent:
        # return the established :id_conflict result on the ORIGINAL (un-armed)
        # state so the earlier intent is neither mutated nor finalized and keeps
        # blocking its resource until the original retry converges.
        {:reply, {:error, :id_conflict}, state}

      {:error, :at_capacity} ->
        {:reply, {:error, :quota_exceeded}, state}
    end
  end

  defp exec_acknowledged_put_authorized(cap, operation, receipt, state) do
    with :ok <- consume_capability_mutation(receipt, operation, cap),
         :ok <- check_delegation_source(state, operation, cap),
         {:ok, signed_cap} <- sign_capability_from_store(cap) do
      exec_acknowledged_put(signed_cap, state)
    else
      {:error, _reason} = error -> {:reply, error, state}
      _ -> {:reply, {:error, :capability_mutation_unauthorized}, state}
    end
  end

  defp consume_capability_mutation(receipt, operation, cap) do
    case SystemAuthority.consume_capability_mutation_attestation(receipt, operation, cap) do
      :ok -> :ok
      {:error, _reason} -> {:error, :capability_mutation_unauthorized}
      _ -> {:error, :capability_mutation_unauthorized}
    end
  rescue
    _ -> {:error, :capability_mutation_unauthorized}
  catch
    _, _ -> {:error, :capability_mutation_unauthorized}
  end

  defp sign_capability_from_store(cap) do
    case SystemAuthority.sign_capability_from_store(cap) do
      {:ok, %Capability{} = signed_cap} -> {:ok, signed_cap}
      {:error, _reason} -> {:error, :capability_mutation_unauthorized}
      _ -> {:error, :capability_mutation_unauthorized}
    end
  rescue
    _ -> {:error, :capability_mutation_unauthorized}
  catch
    _, _ -> {:error, :capability_mutation_unauthorized}
  end

  defp exec_acknowledged_revoke_authorized(fence, receipt, state) do
    with {:ok, capability_id} <- verify_current_revocation_fence(state, fence),
         {:ok, %Record{} = record} <- acknowledged_authoritative_get(capability_id),
         {:ok, %Capability{} = current} <-
           decode_and_verify_fenced_record(record, capability_id),
         :ok <- verify_revocation_fence_for_cap(fence, current),
         :ok <- consume_capability_revocation(receipt, :revoke, fence) do
      durable_fence = RevocationFence.build_fence(current, record_tokens(record))
      exec_acknowledged_revoke_fenced(capability_id, durable_fence, state)
    else
      {:error, :not_found} -> {:reply, {:error, :not_found}, state}
      {:error, :capability_mutation_unauthorized} = error -> {:reply, error, state}
      _ -> {:reply, {:error, :outcome_unknown}, state}
    end
  rescue
    _ -> {:reply, {:error, :outcome_unknown}, state}
  catch
    _, _ -> {:reply, {:error, :outcome_unknown}, state}
  end

  if Mix.env() == :test do
    defp exec_acknowledged_revoke(capability_id, state) do
      incoming = state

      try do
        do_acknowledged_revoke(capability_id, state)
      rescue
        _ -> {:reply, {:error, :outcome_unknown}, incoming}
      catch
        _, _ -> {:reply, {:error, :outcome_unknown}, incoming}
      end
    end
  end

  defp exec_prepare_acknowledged_revoke(capability_id, state) do
    incoming = state

    try do
      do_prepare_acknowledged_revoke(capability_id, state)
    rescue
      _ -> {:reply, {:error, :outcome_unknown}, incoming}
    catch
      _, _ -> {:reply, {:error, :outcome_unknown}, incoming}
    end
  end

  defp exec_prepare_acknowledged_revoke_expected(expected, state) do
    incoming = state

    try do
      do_prepare_acknowledged_revoke_expected(expected, state)
    rescue
      _ -> {:reply, {:error, :outcome_unknown}, incoming}
    catch
      _, _ -> {:reply, {:error, :outcome_unknown}, incoming}
    end
  end

  defp exec_acknowledged_revoke_fenced(capability_id, fence, state) do
    incoming = state

    try do
      do_acknowledged_revoke_fenced(capability_id, fence, state)
    rescue
      _ -> {:reply, {:error, :outcome_unknown}, incoming}
    catch
      _, _ -> {:reply, {:error, :outcome_unknown}, incoming}
    end
  end

  defp exec_cleanup(state) do
    cleaned = cleanup_expired(state)
    publish_authorization_view_change(state, cleaned)
    schedule_cleanup()
    {:noreply, cleaned}
  end

  defp exec_signal_received(signal, state) do
    updated = handle_distributed_signal(signal, state)
    publish_authorization_view_change(state, updated)
    {:noreply, updated}
  end

  # Private functions

  defp check_expiration(cap) do
    if expired?(cap) do
      {:error, :capability_expired}
    else
      {:ok, cap}
    end
  end

  defp expired?(%{expires_at: nil}), do: false

  defp expired?(%{expires_at: expires_at}) do
    DateTime.compare(DateTime.utc_now(), expires_at) == :gt
  end

  defp maybe_filter_expired(caps, true), do: caps
  defp maybe_filter_expired(caps, false), do: Enum.reject(caps, &expired?/1)

  defp index_by_issuer(state, %{issuer_id: nil}), do: state

  defp index_by_issuer(state, cap) do
    update_in(state, [:by_issuer, cap.issuer_id], fn
      nil -> [cap.id]
      ids -> [cap.id | ids]
    end)
  end

  defp index_by_parent(state, %{parent_capability_id: nil}), do: state

  defp index_by_parent(state, cap) do
    update_in(state, [:by_parent, cap.parent_capability_id], fn
      nil -> [cap.id]
      ids -> [cap.id | ids]
    end)
  end

  defp signature_acceptable?(cap) do
    cond do
      # Signature present — verify it
      Capability.signed?(cap) ->
        case SystemAuthority.verify_capability_signature(cap) do
          :ok -> true
          {:error, _} -> false
        end

      # No signature, but signing is required — reject
      Config.capability_signing_required?() ->
        false

      # No signature, signing not required — backward compat accept
      true ->
        true
    end
  end

  defp authorizes_resource?(cap, resource_uri) do
    Capability.grants_access?(cap, resource_uri)
  end

  # ===========================================================================
  # Shared candidate validation (VP-05D2A0). Cheap checks run over the whole
  # candidate set first. Ordinary signatures are then verified in one batched
  # SystemAuthority call, rather than one nested GenServer call per capability.
  # ===========================================================================

  defp disclosure_namespaced?(%{resource_uri: uri}) do
    CapabilityUri.prefix_match?(@disclosure_uri_prefix, uri)
  end

  defp candidate_cheaply_valid?(cap, principal_id, scope_context, now) do
    cap.principal_id == principal_id and current_at?(cap, now) and
      Capability.scope_matches?(cap, scope_context)
  rescue
    _ -> false
  catch
    _, _ -> false
  end

  defp current_at?(%Capability{} = cap, %DateTime{} = now) do
    expires_ok? =
      is_nil(cap.expires_at) or
        (match?(%DateTime{}, cap.expires_at) and DateTime.compare(cap.expires_at, now) == :gt)

    not_before_ok? =
      is_nil(cap.not_before) or
        (match?(%DateTime{}, cap.not_before) and DateTime.compare(now, cap.not_before) != :lt)

    expires_ok? and not_before_ok? and is_integer(cap.delegation_depth) and
      cap.delegation_depth >= 0
  end

  defp verify_ordinary_candidates(caps) do
    signed = Enum.filter(caps, &Capability.signed?/1)
    valid_signed_ids = valid_signature_ids(signed)
    signing_required? = Config.capability_signing_required?()

    Enum.filter(caps, fn cap ->
      signature_valid? =
        if Capability.signed?(cap) do
          MapSet.member?(valid_signed_ids, cap.id)
        else
          not signing_required?
        end

      signature_valid? and delegation_chain_valid?(cap)
    end)
  end

  defp valid_signature_ids([]), do: MapSet.new()

  defp valid_signature_ids(caps) do
    case SystemAuthority.verify_capability_signatures(caps) do
      {:ok, ids} when is_list(ids) -> MapSet.new(ids)
      _ -> MapSet.new()
    end
  rescue
    _ -> MapSet.new()
  catch
    _, _ -> MapSet.new()
  end

  defp authority_signature_ok?(cap) do
    Capability.signed?(cap) and safe_verify_authority_capability_signature(cap) == :ok
  end

  # Exact-capability mode is an identity check, not a covering-capability
  # lookup. Keep every predicate here so a revoke cannot interleave between
  # selecting the stored id and validating its live authorization shape.
  defp exact_ordinary_capability_valid?(
         %Capability{} = cap,
         capability_id,
         principal_id,
         resource_uri,
         scope_context,
         now
       ) do
    cap.id == capability_id and cap.principal_id == principal_id and
      cap.resource_uri == resource_uri and not disclosure_namespaced?(cap) and
      current_at?(cap, now) and exact_scope_matches?(cap, scope_context) and
      Capability.signed?(cap) and safe_verify_capability_signature(cap) == :ok and
      exact_delegation_chain_valid?(cap)
  rescue
    _ -> false
  catch
    _, _ -> false
  end

  defp exact_scope_matches?(cap, scope_context) when is_list(scope_context) do
    cap.session_id == Keyword.get(scope_context, :session_id) and
      cap.task_id == Keyword.get(scope_context, :task_id) and
      cap.principal_scope == Keyword.get(scope_context, :principal_scope)
  rescue
    _ -> false
  end

  defp exact_scope_matches?(_cap, _scope_context), do: false

  defp selected_ordinary_capability_valid?(
         %Capability{
           parent_capability_id: nil,
           delegation_chain: [],
           session_id: nil,
           task_id: nil,
           principal_scope: nil,
           max_uses: nil,
           constraints: constraints
         } = cap,
         capability_id,
         principal_id,
         resource_uri,
         digest,
         now
       )
       when is_map(constraints) and map_size(constraints) == 0 do
    cap.id == capability_id and cap.principal_id == principal_id and
      not disclosure_namespaced?(cap) and Capability.grants_access?(cap, resource_uri) and
      current_at?(cap, now) and selected_payload_digest(cap) == digest and
      authority_signature_ok?(cap)
  end

  defp selected_ordinary_capability_valid?(_cap, _id, _principal, _uri, _digest, _now),
    do: false

  defp selected_payload_digest(cap) do
    :crypto.hash(:sha256, Capability.signing_payload(cap))
    |> Base.encode16(case: :lower)
  end

  defp exact_delegation_chain_valid?(%{parent_capability_id: nil, delegation_chain: []}), do: true

  defp exact_delegation_chain_valid?(
         %{parent_capability_id: parent_id, delegation_chain: [_ | _]} = cap
       )
       when not is_nil(parent_id) do
    case Signer.verify_delegation_chain(cap, &Arbor.Security.lookup_public_key/1) do
      :ok -> true
      _ -> false
    end
  rescue
    _ -> false
  catch
    _, _ -> false
  end

  defp exact_delegation_chain_valid?(_cap), do: false

  defp safe_verify_capability_signature(cap) do
    SystemAuthority.verify_capability_signature(cap)
  rescue
    _ -> {:error, :verification_unavailable}
  catch
    :exit, _ -> {:error, :verification_unavailable}
    :throw, _ -> {:error, :verification_unavailable}
  end

  defp disclosure_time_candidate?(
         %Capability{granted_at: %DateTime{} = granted_at, expires_at: %DateTime{} = expires_at},
         %DateTime{} = now
       ) do
    max_ttl = Config.disclosure_capability_max_ttl_seconds()
    validity_seconds = DateTime.diff(expires_at, granted_at, :second)
    remaining_seconds = DateTime.diff(expires_at, now, :second)

    DateTime.compare(granted_at, now) != :gt and validity_seconds > 0 and
      validity_seconds <= max_ttl and remaining_seconds <= max_ttl
  end

  defp disclosure_time_candidate?(_cap, _now), do: false

  # Verifier-exit containment: this runs INSIDE the store's own handle_call,
  # so an unreachable/crashing SystemAuthority must not crash CapabilityStore
  # itself (that would take down every in-flight capability operation, not
  # just this one request).
  defp safe_verify_authority_capability_signature(cap) do
    SystemAuthority.verify_authority_capability_signature(cap)
  rescue
    _ -> {:error, :verification_unavailable}
  catch
    :exit, _ -> {:error, :verification_unavailable}
    :throw, _ -> {:error, :verification_unavailable}
  end

  defp delegation_chain_valid?(%{delegation_chain: nil}), do: true
  defp delegation_chain_valid?(%{delegation_chain: []}), do: true

  defp delegation_chain_valid?(cap) do
    if Config.delegation_chain_verification_enabled?() do
      key_lookup = &Arbor.Security.lookup_public_key/1

      case Signer.verify_delegation_chain(cap, key_lookup) do
        :ok -> true
        {:error, _} -> false
      end
    else
      true
    end
  end

  defp cleanup_expired(state) do
    now = DateTime.utc_now()

    {expired_entries, _} =
      Enum.split_with(state.by_id, fn {_id, cap} ->
        cap.expires_at != nil and DateTime.compare(now, cap.expires_at) == :gt
      end)

    expired_ids = Enum.map(expired_entries, fn {id, _} -> id end)

    if expired_ids == [] do
      state
    else
      {expired_ids, _failed} = delete_capability_ids(expired_ids)

      # The shared helper clears every index, see exec_revoke_all/2. No
      # capability outlives its parent, so nothing live is left below these.
      state
      |> revoke_capability_ids(expired_ids)
      |> update_in([:stats, :total_expired], &(&1 + length(expired_ids)))
    end
  end

  if Mix.env() == :test do
    defp increment_usage_reply(capability_id, state) do
      case Map.get(state.by_id, capability_id) do
        nil ->
          {:reply, {:error, :not_found}, state}

        _cap ->
          new_count = Map.get(state.by_usage, capability_id, 0) + 1
          next = put_in(state, [:by_usage, capability_id], new_count)
          {:reply, {:ok, new_count}, next}
      end
    end
  end

  defp consume_usage_reply(%Capability{id: capability_id} = cap, max_uses, state) do
    current_count = Map.get(state.by_usage, capability_id, 0)

    cond do
      current_count >= max_uses ->
        consume_exhausted_capability(state, cap, {:error, :usage_exhausted})

      current_count + 1 < max_uses ->
        next = put_in(state, [:by_usage, capability_id], current_count + 1)
        {:reply, {:ok, :available}, next}

      true ->
        consume_exhausted_capability(state, cap, {:ok, :exhausted})
    end
  end

  defp consume_exhausted_capability(state, cap, success_reply) do
    case delete_persisted_capability(cap.id) do
      :ok ->
        next =
          state
          |> revoke_capability_ids([cap.id])
          |> update_in([:stats, :total_revoked], &(&1 + 1))

        emit_revocation_signal(state, :capability_revoked, [cap.id], cap.principal_id)
        {:reply, success_reply, next}

      {:error, reason} ->
        {:reply, {:error, {:usage_accounting_failed, reason}}, state}
    end
  end

  defp schedule_cleanup do
    Process.send_after(self(), :cleanup, @cleanup_interval_ms)
  end

  # ===========================================================================
  # Cascade Revocation Helpers
  # ===========================================================================

  # Recursively collect all capability IDs that should be revoked
  # (the root + all children in the delegation tree)
  defp collect_cascade_ids(_index, [], seen), do: seen

  defp collect_cascade_ids(index, [cap_id | rest], seen) do
    if MapSet.member?(seen, cap_id) do
      collect_cascade_ids(index, rest, seen)
    else
      children = index |> Map.get(cap_id) |> List.wrap()
      collect_cascade_ids(index, children ++ rest, MapSet.put(seen, cap_id))
    end
  end

  # Revoke multiple capability IDs, cleaning up all indexes
  defp revoke_capability_ids(state, cap_ids) do
    Enum.reduce(cap_ids, state, &revoke_single_capability_if_exists/2)
  end

  defp revoke_single_capability_if_exists(cap_id, state) do
    case Map.get(state.by_id, cap_id) do
      nil -> state
      cap -> remove_capability_from_indexes(state, cap_id, cap)
    end
  end

  defp remove_capability_from_indexes(state, cap_id, cap) do
    state
    |> update_in([:by_id], &Map.delete(&1, cap_id))
    |> update_in([:by_principal, cap.principal_id], &List.delete(&1 || [], cap_id))
    |> deindex_resource(cap)
    |> update_in([:by_usage], &Map.delete(&1, cap_id))
    |> deindex_by_issuer(cap)
    |> deindex_by_parent(cap)
  end

  defp deindex_by_issuer(state, %{issuer_id: nil}), do: state

  defp deindex_by_issuer(state, cap) do
    update_in(state, [:by_issuer, cap.issuer_id], fn
      nil -> nil
      ids -> List.delete(ids, cap.id)
    end)
  end

  # Remove a capability from its parent's children list
  defp deindex_by_parent(state, %{parent_capability_id: nil}), do: state

  defp deindex_by_parent(state, cap) do
    update_in(state, [:by_parent, cap.parent_capability_id], fn
      nil -> nil
      ids -> List.delete(ids, cap.id)
    end)
  end

  # ===========================================================================
  # Quota Enforcement (Phase 7)
  # ===========================================================================

  # If a capability with the same principal_id + resource_uri already exists,
  # remove the old one so re-grants don't cause unbounded growth.
  # Returns {updated_state, replaced_cap_id | nil}.
  defp existing_capability_id(state, cap) do
    cap_ids = Map.get(state.by_principal, cap.principal_id, [])

    Enum.find(cap_ids, fn id ->
      case Map.get(state.by_id, id) do
        %{resource_uri: uri} -> uri == cap.resource_uri
        _ -> false
      end
    end)
  end

  defp maybe_replace_existing(state, cap) do
    existing_id = existing_capability_id(state, cap)

    case existing_id do
      nil ->
        {state, nil}

      id ->
        existing_cap = Map.fetch!(state.by_id, id)
        state = remove_capability_from_indexes(state, id, existing_cap)

        {state, id}
    end
  end

  defp add_capability_to_state(state, cap) do
    state
    |> put_in([:by_id, cap.id], cap)
    |> update_in([:by_principal, cap.principal_id], fn
      nil -> [cap.id]
      ids -> [cap.id | ids]
    end)
    |> index_resource(cap)
    |> index_by_issuer(cap)
    |> index_by_parent(cap)
    |> update_in([:stats, :total_granted], &(&1 + 1))
  end

  defp check_quotas(state, cap) do
    if Config.quota_enforcement_enabled?() do
      with :ok <- check_delegation_depth(cap),
           :ok <- check_per_agent_limit(state, cap) do
        check_global_limit(state)
      end
    else
      :ok
    end
  end

  defp check_delegation_depth(cap) do
    max_depth = Config.max_delegation_depth()
    depth = Map.get(cap, :delegation_depth, 0)

    cond do
      depth < 0 ->
        {:error,
         {:quota_exceeded, :delegation_depth_limit,
          %{depth: depth, limit: max_depth, reason: :negative_depth}}}

      depth > max_depth ->
        {:error, {:quota_exceeded, :delegation_depth_limit, %{depth: depth, limit: max_depth}}}

      true ->
        :ok
    end
  end

  defp check_per_agent_limit(state, cap) do
    max_per_agent = Config.max_capabilities_per_agent()
    agent_cap_ids = Map.get(state.by_principal, cap.principal_id, [])
    current_count = length(agent_cap_ids)

    if current_count >= max_per_agent do
      {:error,
       {:quota_exceeded, :per_agent_capability_limit,
        %{agent_id: cap.principal_id, current: current_count, limit: max_per_agent}}}
    else
      :ok
    end
  end

  defp check_global_limit(state) do
    max_global = Config.max_global_capabilities()
    current_count = map_size(state.by_id)

    if current_count >= max_global do
      {:error,
       {:quota_exceeded, :global_capability_limit, %{current: current_count, limit: max_global}}}
    else
      :ok
    end
  end

  # ===========================================================================
  # Acknowledged mutation helpers (Phase 4C C3A). Redacting persistence wrappers
  # never surface capability ids, metadata, signatures, backend records, or
  # exception terms in logs — only a bounded reason atom / op label. There is no
  # durable audit log in this module (audit is best-effort, observed-applied
  # only — see Arbor.Security.acknowledged_grant/1).
  # ===========================================================================

  defp do_acknowledged_put(signed_cap, state) do
    id = signed_cap.id
    ident = grant_identity(signed_cap)
    live_cap = Map.get(state.by_id, id)

    case acknowledged_authoritative_get(id) do
      {:ok, record} ->
        ack_put_durable_present(state, id, ident, record)

      {:error, :not_found} ->
        ack_put_durable_absent(state, signed_cap, id, ident, live_cap)

      {:error, _reason} ->
        {:reply, {:error, :outcome_unknown}, state}
    end
  end

  defp ack_put_durable_present(state, id, ident, record) do
    case decode_and_verify_capability(record, id) do
      {:ok, stored} ->
        if grant_identity(stored) == ident do
          # exact already-applied => idempotent classification
          ack_classify_exact_replay(state, stored, id)
        else
          # mismatched durable occupant of this id is never overwritten
          # (id conflict).
          {:reply, {:error, :id_conflict}, state}
        end

      {:error, :unverifiable} ->
        # malformed/unverifiable durable occupant; preserve, leave for reobservation
        {:reply, {:error, :outcome_unknown}, state}
    end
  end

  # Classify a durable-present exact (already-applied) grant, or a CAS conflict
  # that reobserved our exact grant: ghost check, same-id live mismatch, else
  # idempotent live projection. Shared by the present-replay and CAS-conflict
  # paths so both converge identically.
  defp ack_classify_exact_replay(state, stored, id) do
    live_cap = Map.get(state.by_id, id)

    case same_resource_occupancy(state, stored) do
      :occupied ->
        {:reply, {:error, :resource_conflict}, state}

      :vacant ->
        if live_cap != nil and grant_identity(live_cap) != grant_identity(stored) do
          # Same-id live identity mismatch; fail closed and never overwrite it
          # (id conflict).
          {:reply, {:error, :id_conflict}, state}
        else
          # Identity-exact live state or no live state: project idempotently.
          case project_capability_idempotent(state, stored) do
            {:ok, state, :added} ->
              # Durable-only convergence that newly projected into live: emit
              # the restricted cluster-sync signal exactly once.
              emit_capability_signal(state, :capability_granted, stored)
              {:reply, {:ok, :idempotent, id}, state}

            {:ok, state, :already_present} ->
              # True replay (live already identity-exact): no duplicate signal.
              {:reply, {:ok, :idempotent, id}, state}

            {:error, :cannot_canonicalize} ->
              {:reply, {:error, :outcome_unknown}, state}
          end
        end
    end
  end

  defp ack_put_durable_absent(state, signed_cap, id, ident, live_cap) do
    cond do
      not is_nil(live_cap) and grant_identity(live_cap) != ident ->
        # mismatched live occupant under our id is never overwritten (id conflict).
        {:reply, {:error, :id_conflict}, state}

      not is_nil(live_cap) and grant_identity(live_cap) == ident ->
        # LIVE-EXACT, durable absent => durable repair via CAS(:not_found)
        ack_put_durable_repair(state, signed_cap, id, ident)

      is_nil(live_cap) ->
        ack_put_fresh_grant(state, signed_cap, id, ident)

      true ->
        {:reply, {:error, :outcome_unknown}, state}
    end
  end

  defp ack_put_durable_repair(state, signed_cap, id, ident) do
    case same_resource_occupancy(state, signed_cap) do
      :occupied -> {:reply, {:error, :resource_conflict}, state}
      :vacant -> ack_admit_via_cas(state, signed_cap, id, ident, :idempotent)
    end
  end

  # Shared CAS admission for both the durable-repair (:idempotent) and fresh
  # (:applied) paths: CAS(:not_found) insert, authoritative reobserve+verify,
  # then idempotent live projection. Side effects (stat + cluster signal) fire
  # only on the :applied status. A CAS conflict is reobserved and classified.
  defp ack_admit_via_cas(state, signed_cap, id, ident, status) do
    case acknowledged_cas_insert(signed_cap) do
      {:ok, _stored} ->
        ack_commit_reobserved(state, id, ident, status)

      {:error, :conflict} ->
        ack_classify_cas_conflict(state, id, ident)

      {:error, _reason} ->
        {:reply, {:error, :outcome_unknown}, state}
    end
  end

  defp ack_commit_reobserved(state, id, ident, status) do
    case acknowledged_reobserve(id, ident) do
      {:ok, verified} ->
        ack_project_committed(state, verified, id, status)

      _ ->
        {:reply, {:error, :outcome_unknown}, state}
    end
  end

  defp ack_project_committed(state, verified, id, status) do
    case project_capability_idempotent(state, verified) do
      {:ok, state, kind} ->
        ack_emit_committed(state, verified, id, status, kind)

      {:error, :cannot_canonicalize} ->
        {:reply, {:error, :outcome_unknown}, state}
    end
  end

  defp ack_emit_committed(state, verified, id, :applied, _kind) do
    state = update_in(state, [:stats, :total_granted], &(&1 + 1))
    emit_capability_signal(state, :capability_granted, verified)
    {:reply, {:ok, :applied, id}, state}
  end

  defp ack_emit_committed(state, verified, id, :idempotent, :added) do
    # Durable-only convergence that newly projected into live: emit the
    # restricted cluster-sync signal exactly once.
    emit_capability_signal(state, :capability_granted, verified)
    {:reply, {:ok, :idempotent, id}, state}
  end

  defp ack_emit_committed(state, _verified, id, :idempotent, :already_present) do
    # True replay (live already identity-exact): no signal, no duplicate.
    {:reply, {:ok, :idempotent, id}, state}
  end

  defp ack_put_fresh_grant(state, signed_cap, id, ident) do
    case same_resource_occupancy(state, signed_cap) do
      :occupied ->
        # Never replace a different same-principal/resource capability
        # (resource conflict).
        {:reply, {:error, :resource_conflict}, state}

      :vacant ->
        case check_quotas(state, signed_cap) do
          {:error, _quota} ->
            {:reply, {:error, :quota_exceeded}, state}

          :ok ->
            ack_fresh_grant_commit(state, signed_cap, id, ident)
        end
    end
  end

  defp ack_fresh_grant_commit(state, signed_cap, id, ident) do
    ack_admit_via_cas(state, signed_cap, id, ident, :applied)
  end

  # A CAS(:not_found) conflict means a concurrent writer admitted a record under
  # this id between the read and the admission. Reobserve and classify: only an
  # exact already-applied state is idempotent; a different occupant is
  # :id_conflict (never overwritten); absence/ambiguous => :outcome_unknown.
  defp ack_classify_cas_conflict(state, id, ident) do
    case acknowledged_authoritative_get(id) do
      {:ok, record} ->
        case decode_and_verify_capability(record, id) do
          {:ok, stored} ->
            if grant_identity(stored) == ident do
              ack_classify_exact_replay(state, stored, id)
            else
              {:reply, {:error, :id_conflict}, state}
            end

          {:error, :unverifiable} ->
            {:reply, {:error, :outcome_unknown}, state}
        end

      {:error, :not_found} ->
        {:reply, {:error, :outcome_unknown}, state}

      {:error, _reason} ->
        {:reply, {:error, :outcome_unknown}, state}
    end
  end

  if Mix.env() == :test do
    defp do_acknowledged_revoke(capability_id, state) do
      case acknowledged_authoritative_get(capability_id) do
        {:error, :not_found} ->
          # authoritative absence = idempotent success
          ack_idempotent_revoke_reply(state, capability_id)

        {:ok, record} ->
          case acknowledged_cas_delete(capability_id, record) do
            :ok ->
              principal_id = ack_revoke_principal(state, capability_id, record)
              state = revoke_capability_ids(state, [capability_id])
              state = update_in(state, [:stats, :total_revoked], &(&1 + 1))
              emit_revocation_signal(state, :capability_revoked, [capability_id], principal_id)
              {:reply, {:ok, :applied, capability_id}, state}

            {:error, :conflict} ->
              # observed record concurrently changed/removed; reobserve + classify
              classify_revoke_conflict(state, capability_id)

            {:error, _reason} ->
              # ambiguous persistence never reported as applied
              {:reply, {:error, :outcome_unknown}, state}
          end

        {:error, _reason} ->
          {:reply, {:error, :outcome_unknown}, state}
      end
    end

    # A CAS delete conflict means the observed record was concurrently changed or
    # removed. Only authoritative absence is idempotent (already revoked); a still
    # present (concurrently changed) record is never deleted => :outcome_unknown.
    defp classify_revoke_conflict(state, capability_id) do
      case acknowledged_authoritative_get(capability_id) do
        {:error, :not_found} ->
          ack_idempotent_revoke_reply(state, capability_id)

        {:ok, _record} ->
          {:reply, {:error, :outcome_unknown}, state}

        {:error, _reason} ->
          {:reply, {:error, :outcome_unknown}, state}
      end
    end
  end

  # ---------------------------------------------------------------------------
  # Expected-Record fenced prepare / revoke (C3B4a / C3B4a2)
  # ---------------------------------------------------------------------------

  defp do_prepare_acknowledged_revoke(capability_id, state) do
    # Canonical id before any owner-mediated read. Unusable prepare inputs are
    # not a fence; map to :outcome_unknown (store surface has no :invalid_request).
    case store_canonical_capability_id?(capability_id) do
      false ->
        {:reply, {:error, :outcome_unknown}, state}

      true ->
        case acknowledged_authoritative_get(capability_id) do
          {:error, :not_found} ->
            {:reply, {:error, :not_found}, state}

          {:ok, %Record{} = record} ->
            reply_prepared_fence(record, capability_id, state)

          {:error, _reason} ->
            {:reply, {:error, :outcome_unknown}, state}
        end
    end
  end

  defp do_prepare_acknowledged_revoke_expected(expected, state) do
    case RevocationFence.admit_expected_identity(expected) do
      {:error, :invalid_request} ->
        {:reply, {:error, :outcome_unknown}, state}

      {:ok, expected} ->
        case acknowledged_authoritative_get(expected.capability_id) do
          {:error, :not_found} ->
            {:reply, {:error, :not_found}, state}

          {:ok, %Record{} = record} ->
            reply_prepared_fence_expected(record, expected, state)

          {:error, _reason} ->
            {:reply, {:error, :outcome_unknown}, state}
        end
    end
  end

  defp reply_prepared_fence(%Record{} = record, capability_id, state) do
    case decode_and_verify_fenced_record(record, capability_id) do
      {:ok, %Capability{} = cap} ->
        reply_built_fence(cap, record, state)

      {:error, :unverifiable} ->
        {:reply, {:error, :outcome_unknown}, state}
    end
  end

  defp reply_prepared_fence_expected(%Record{} = record, expected, state) do
    case decode_and_verify_fenced_record(record, expected.capability_id) do
      {:ok, %Capability{} = current} ->
        case RevocationFence.match_expected(expected, current) do
          false ->
            {:reply, {:error, :identity_conflict}, state}

          true ->
            reply_built_fence(current, record, state)
        end

      {:error, :unverifiable} ->
        {:reply, {:error, :outcome_unknown}, state}
    end
  end

  defp reply_built_fence(%Capability{} = cap, %Record{} = record, state) do
    tokens = record_tokens(record)
    fence = RevocationFence.build_fence(cap, tokens)

    case RevocationFence.admit_fence(cap.id, fence) do
      :ok ->
        {:reply, {:ok, fence}, state}

      {:error, :invalid_request} ->
        {:reply, {:error, :outcome_unknown}, state}
    end
  end

  defp do_acknowledged_revoke_fenced(capability_id, fence, state) do
    case RevocationFence.admit_fence(capability_id, fence) do
      {:error, :invalid_request} ->
        {:reply, {:error, :invalid_request}, state}

      :ok ->
        fenced_revoke_after_admit(capability_id, fence, state)
    end
  end

  defp fenced_revoke_after_admit(capability_id, fence, state) do
    case acknowledged_authoritative_get(capability_id) do
      {:error, :not_found} ->
        ack_idempotent_revoke_reply(state, capability_id)

      {:ok, %Record{} = observed} ->
        fenced_revoke_observed(capability_id, fence, observed, state)

      {:error, _reason} ->
        {:reply, {:error, :outcome_unknown}, state}
    end
  end

  defp fenced_revoke_observed(capability_id, fence, observed, state) do
    case decode_and_verify_fenced_record(observed, capability_id) do
      {:ok, %Capability{} = cap} ->
        fenced_revoke_verified(capability_id, fence, cap, observed, state)

      {:error, :unverifiable} ->
        {:reply, {:error, :outcome_unknown}, state}
    end
  end

  defp fenced_revoke_verified(capability_id, fence, cap, observed, state) do
    tokens = record_tokens(observed)

    case RevocationFence.matches_observed?(fence, cap, tokens) do
      false ->
        {:reply, {:error, :identity_conflict}, state}

      true ->
        fenced_revoke_cas_delete(capability_id, fence, observed, state)
    end
  end

  # Descendants first, as in `exec_revoke/2`: a failure there leaves the fenced
  # record untouched and reports an unknown outcome, so the acknowledged retry
  # finds it and converges.
  defp fenced_revoke_cas_delete(capability_id, fence, observed, state) do
    case revoke_descendants(state, [capability_id]) do
      {:ok, state, _descendants} ->
        case acknowledged_cas_delete(capability_id, observed) do
          :ok ->
            principal_id = ack_revoke_principal(state, capability_id, observed)
            state = revoke_capability_ids(state, [capability_id])
            state = update_in(state, [:stats, :total_revoked], &(&1 + 1))
            emit_revocation_signal(state, :capability_revoked, [capability_id], principal_id)
            emit_explicit_revocation_signal(state, capability_id)
            {:reply, {:ok, :applied, capability_id}, state}

          {:error, :conflict} ->
            classify_fenced_revoke_conflict(state, capability_id, fence)

          {:error, _reason} ->
            {:reply, {:error, :outcome_unknown}, state}
        end

      {:error, state, _revoked, _failed} ->
        {:reply, {:error, :outcome_unknown}, state}
    end
  end

  # Reobserve only to classify. Never delete a newly observed Record; never
  # fall back to occupancy-only revoke.
  defp classify_fenced_revoke_conflict(state, capability_id, fence) do
    case acknowledged_authoritative_get(capability_id) do
      {:error, :not_found} ->
        ack_idempotent_revoke_reply(state, capability_id)

      {:ok, %Record{} = observed} ->
        classify_fenced_reobserve(state, capability_id, fence, observed)

      {:error, _reason} ->
        {:reply, {:error, :outcome_unknown}, state}
    end
  end

  defp classify_fenced_reobserve(state, capability_id, fence, observed) do
    case decode_and_verify_fenced_record(observed, capability_id) do
      {:ok, %Capability{} = cap} ->
        tokens = record_tokens(observed)

        case RevocationFence.matches_observed?(fence, cap, tokens) do
          true ->
            # Exact expected Record still present after CAS conflict — ambiguous.
            {:reply, {:error, :outcome_unknown}, state}

          false ->
            # Present replacement / identity mismatch — preserve it.
            {:reply, {:error, :identity_conflict}, state}
        end

      {:error, :unverifiable} ->
        {:reply, {:error, :outcome_unknown}, state}
    end
  end

  defp decode_and_verify_fenced_record(%Record{} = record, capability_id) do
    with :ok <- require_fenced_record_identity(record, capability_id),
         {:ok, %Capability{} = cap} <- decode_and_verify_capability(record, capability_id) do
      {:ok, cap}
    else
      _ -> {:error, :unverifiable}
    end
  end

  defp require_fenced_record_identity(%Record{} = record, capability_id) do
    cond do
      not (is_binary(capability_id) and capability_id != "") ->
        {:error, :unverifiable}

      not (is_binary(record.key) and record.key == capability_id) ->
        {:error, :unverifiable}

      not (is_binary(record.id) and record.id != "") ->
        {:error, :unverifiable}

      not (is_integer(record.generation) and record.generation >= 1) ->
        {:error, :unverifiable}

      not (is_integer(record.revision) and record.revision >= 1) ->
        {:error, :unverifiable}

      true ->
        :ok
    end
  end

  defp require_fenced_record_identity(_record, _capability_id), do: {:error, :unverifiable}

  defp record_tokens(%Record{} = record) do
    %{
      record_id: record.id,
      generation: record.generation,
      revision: record.revision
    }
  end

  defp store_canonical_capability_id?("cap_" <> suffix) when byte_size(suffix) == 32 do
    Regex.match?(~r/\A[0-9a-f]{32}\z/, suffix)
  end

  defp store_canonical_capability_id?(_), do: false

  # Idempotent revoke (authoritative absence): unconditionally purge the exact
  # id from EVERY projection index so dangling refs cannot survive. Emits the
  # restricted cluster-sync convergence signal ONLY when it newly evicts live
  # state; a true replay (already absent) emits none and updates no stat (the
  # durable layer is authoritative; the applied CAS-delete path keeps stat+
  # signal via revoke_capability_ids/2).
  defp ack_idempotent_revoke_reply(state, capability_id) do
    {state, newly_evicted?, principal_id} = ensure_ack_evicted(state, capability_id)

    if newly_evicted? do
      emit_revocation_signal(state, :capability_revoked, [capability_id], principal_id)
    end

    {:reply, {:ok, :idempotent, capability_id}, state}
  end

  # Purge the exact id from every projection index, returning the updated
  # state, whether live state was newly evicted, and the evicted cap's
  # principal (nil if already absent). The purge is UNCONDITIONAL: even when
  # by_id is already absent, dangling refs in by_principal/by_resource/
  # by_issuer/by_parent/by_usage must not survive.
  defp ensure_ack_evicted(state, capability_id) do
    {principal_id, newly_evicted?} =
      case Map.get(state.by_id, capability_id) do
        %Capability{principal_id: p} when is_binary(p) -> {p, true}
        _ -> {nil, false}
      end

    state =
      state
      |> remove_dangling_refs_for_id(capability_id)
      |> update_in([:by_id], &Map.delete(&1, capability_id))

    {state, newly_evicted?, principal_id}
  end

  defp ack_revoke_principal(state, capability_id, record) do
    case Map.get(state.by_id, capability_id) do
      %Capability{principal_id: principal_id} when is_binary(principal_id) ->
        principal_id

      _ ->
        best_effort_principal_from_record(record)
    end
  end

  defp best_effort_principal_from_record(record) do
    with {:ok, data} <- extract_capability_payload(record),
         {:ok, %Capability{principal_id: principal_id}} <- Serializer.deserialize(data) do
      principal_id
    else
      _ -> nil
    end
  rescue
    _ -> nil
  catch
    _, _ -> nil
  end

  # Identity over ALL signed fields (the canonical authority payload). Two
  # capabilities with equal signing_payload are the exact same grant for a
  # stable authority; deterministic across journal retries.
  defp grant_identity(%Capability{} = cap), do: Capability.signing_payload(cap)

  # ===========================================================================
  # State-shape migration and one-time certification (Phase 4C C3A).
  #
  # A current-v1 state is accepted at an upgrade/reload boundary ONLY after
  # authoritative deep validation; certified steady-state callbacks perform
  # only an O(1) readiness check and never enumerate or rebuild the index.
  # The pure, deterministic, side-effect-free machinery here never reads
  # persistence, emits signals, calls clocks, or performs authorization.
  #
  # migrate_state/1 is the lazy callback gate (init and code_change/3 produce
  # the certificate separately). state_version uses Map.fetch PRESENCE
  # semantics: only an absent key denotes pre-v1 legacy state. An explicit
  # present nil or any unsupported value fails closed with one fixed bounded
  # atom that never embeds observed state data.
  # ===========================================================================
  @legacy_uncertain_identity :legacy_uncertain_identity

  defp migrate_state(state) do
    case fetch_state_version(state) do
      :absent ->
        migrate_legacy(state)

      {:present, @current_state_version} ->
        if certified?(state), do: {:ok, state}, else: deep_validate_and_certify(state)

      {:present, _nil_or_unsupported} ->
        {:error, :unsupported_state_version}
    end
  end

  # Map.fetch presence semantics for state_version: :error is the ONLY legacy
  # signal (key absent). {:ok, nil} is a present-but-nil value that must fail
  # closed, not silently migrate.
  defp fetch_state_version(state) do
    case Map.fetch(state, :state_version) do
      :error -> :absent
      {:ok, value} -> {:present, value}
    end
  end

  # Legacy pre-v1 migration (state_version absent): rebuild by_resource from
  # validated by_id, migrate pending intents (keeping valid three-field
  # entries byte-for-byte, upgrading two-field ones), then deep-validate the
  # FINAL output and certify ONLY that valid output. A malformed entry rejects
  # the whole migration; an uncertainty lock is never dropped to make
  # validation pass -- it dies with the rejected state.
  defp migrate_legacy(state) do
    with {:ok, by_id} <- validate_by_id(state),
         # ALWAYS rebuild by_resource from validated by_id; discard any present
         # (possibly stale/partial) legacy map. Never derive from by_principal.
         {:ok, by_resource} <- {:ok, build_resource_index(by_id)},
         {:ok, pending_intents} <- migrate_pending_intents(state, by_id) do
      migrated =
        state
        |> Map.put(:by_resource, by_resource)
        |> Map.put(:pending_intents, pending_intents)
        |> Map.put(:state_version, @current_state_version)

      deep_validate_and_certify(migrated)
    end
  end

  # A current-version state is certified iff :__c3a_cert__ equals the current
  # live certificate (source epoch + this executable md5 + CapabilityUri md5).
  # Lookup failure never accepts a stale certificate.
  defp certified?(state) do
    case current_live_certificate() do
      {:ok, expected} -> Map.get(state, @cert_field) == expected
      :error -> false
    end
  end

  defp certify(state) do
    case current_live_certificate() do
      {:ok, cert} -> {:ok, Map.put(state, @cert_field, cert)}
      :error -> {:error, :certification_identity_unavailable}
    end
  end

  # Validator identity closure for deep_validate_and_certify/1:
  # validate_by_id/1 and validate_pending_intents/1 are local; by_resource
  # rebuilds via build_resource_index/1 -> resource_key/1 ->
  # canonical_resource/1 -> CapabilityUri.parse/1 and canonical/1.
  # Bind this executable (same source can still yield a different BEAM) and
  # CapabilityUri via the existing alias (only non-OTP runtime that changes
  # rebuilt keys). Capability functions are not called; OTP is covered by
  # code_change/3. module_info/1 may cold-load CapabilityUri (required for
  # empty-store init). O(1): two md5 reads, no file I/O or inventory scan.
  defp current_live_certificate do
    with {:ok, store_md5} <- loaded_module_md5(__MODULE__),
         {:ok, uri_md5} <- loaded_module_md5(CapabilityUri) do
      {:ok, {@cert_epoch, store_md5, uri_md5}}
    else
      _ -> :error
    end
  end

  defp loaded_module_md5(module) when is_atom(module) do
    md5 = module.module_info(:md5)

    if is_binary(md5) and byte_size(md5) == 16 do
      {:ok, md5}
    else
      :error
    end
  rescue
    _ -> :error
  catch
    _, _ -> :error
  end

  # Deep, pure, deterministic validation of a current-version state. Runs ONLY
  # at certification boundaries: a missing or stale certificate seen by
  # migrate_state/1, a successfully constructed legacy migration, and
  # code_change/3 (forced). init certifies state only after restore has already
  # validated and rebuilt its projections. Never called on the certified steady
  # path. Validates by_id identity/field shapes, requires by_resource to equal
  # the canonical MapSet index rebuilt only from validated by_id, and requires
  # every pending intent's id, principal, and resource to be binaries with a
  # binary-or-legacy-sentinel payload.
  defp deep_validate_and_certify(state) do
    with {:ok, by_id} <- validate_by_id(state),
         :ok <- validate_by_resource(state, by_id),
         :ok <- validate_pending_intents(state) do
      certify(state)
    end
  end

  # Every by_id key must equal the capability's id, and id/principal_id/
  # resource_uri must be binaries. Rejects identity mismatch, non-binary
  # fields, and non-Capability values.
  defp validate_by_id(state) do
    by_id = Map.get(state, :by_id)

    valid? =
      is_map(by_id) and
        Enum.all?(by_id, fn
          {key, %Capability{id: id, principal_id: principal_id, resource_uri: resource_uri}} ->
            key == id and is_binary(id) and is_binary(principal_id) and
              is_binary(resource_uri)

          _ ->
            false
        end)

    if valid? do
      {:ok, by_id}
    else
      {:error, :malformed_by_id}
    end
  end

  # by_resource must equal the complete canonical MapSet index rebuilt ONLY
  # from the validated by_id projection. Rejects any incomplete, extra, or
  # malformed resource projection (a stale by_principal cannot hide here).
  defp validate_by_resource(state, by_id) do
    by_resource = Map.get(state, :by_resource)
    expected = build_resource_index(by_id)

    if is_map(by_resource) and by_resource == expected do
      :ok
    else
      {:error, :malformed_by_resource}
    end
  end

  # Every pending intent must be {id, {principal, resource, payload}} with
  # binary id/principal/resource and a payload that is either a binary (the
  # canonical signing payload) or the exact existing opaque legacy sentinel.
  defp validate_pending_intents(state) do
    intents = Map.get(state, :pending_intents)

    valid? =
      is_map(intents) and
        Enum.all?(intents, fn
          {id, {principal, resource, payload}} ->
            is_binary(id) and is_binary(principal) and is_binary(resource) and
              (is_binary(payload) or payload == @legacy_uncertain_identity)

          _ ->
            false
        end)

    if valid? do
      :ok
    else
      {:error, :malformed_pending_intents}
    end
  end

  # Canonical live principal/resource index, rebuilt ONLY from validated live
  # by_id Capability values (mirrors index_resource/2's resource_key/1).
  defp build_resource_index(by_id) do
    Enum.reduce(by_id, %{}, fn {_id, %Capability{} = cap}, acc ->
      Map.update(acc, resource_key(cap), MapSet.new([cap.id]), &MapSet.put(&1, cap.id))
    end)
  end

  defp migrate_pending_intents(state, by_id) do
    case Map.fetch(state, :pending_intents) do
      :error ->
        {:ok, %{}}

      {:ok, intents} when is_map(intents) ->
        migrate_intent_entries(intents, by_id)

      {:ok, _other} ->
        {:error, {:malformed_pending_intents, :not_a_map}}
    end
  end

  defp migrate_intent_entries(intents, by_id) do
    Enum.reduce_while(intents, {:ok, %{}}, fn {id, value}, {:ok, acc} ->
      case migrate_intent_value(id, value, by_id) do
        {:ok, migrated} -> {:cont, {:ok, Map.put(acc, id, migrated)}}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  # A current three-field intent is kept byte-for-byte.
  defp migrate_intent_value(_id, {principal, resource, _payload} = intent, _by_id)
       when is_binary(principal) and is_binary(resource) do
    {:ok, intent}
  end

  # A legacy two-field {principal, resource} intent is upgraded to a three-field
  # lock. Use the exact canonical signing payload ONLY when the same live
  # Capability proves it; otherwise retain an opaque identity sentinel that
  # blocks alternate IDs/resources and rejects same-ID retries (the sentinel
  # atom can never equal a real binary signing payload).
  defp migrate_intent_value(id, {principal, resource}, by_id)
       when is_binary(principal) and is_binary(resource) do
    case Map.get(by_id, id) do
      %Capability{} = cap ->
        if resource_key(cap) == {principal, resource} do
          {:ok, {principal, resource, grant_identity(cap)}}
        else
          {:ok, {principal, resource, @legacy_uncertain_identity}}
        end

      nil ->
        {:ok, {principal, resource, @legacy_uncertain_identity}}
    end
  end

  defp migrate_intent_value(_id, _value, _by_id) do
    {:error, {:malformed_pending_intent, :invalid_shape}}
  end

  # ---------------------------------------------------------------------------
  # Bounded uncertainty ledger (pending_intents).
  #
  # Arm the exact resource intent before any potentially ambiguous mutation.
  # Always fail closed at the configured per-principal and global ceilings —
  # even when ordinary quota_enforcement is disabled — so retained
  # :outcome_unknown intents cannot grow without bound. When ordinary quotas
  # are enabled, live+pending share those ceilings; when disabled, only the
  # pending ledger itself is counted (live ordinary put semantics stay open).
  # Idempotent per cap.id so an exact retry re-arms without growing the ledger.
  # Never walks the full live by_id map for per-principal admission: live
  # counts use the bounded by_principal list + map_size(by_id) only.
  # ---------------------------------------------------------------------------
  defp arm_admission_intent(state, %Capability{} = cap) do
    with :ok <- intent_identity_check(state, cap),
         :ok <- uncertainty_within_bounds?(state, cap) do
      {:ok, put_intent(state, cap)}
    end
  end

  # A pending intent under this id is a retained outcome-unknown admission that
  # may have durably committed. An exact same-id retry (identical canonical
  # signed identity) re-arms without growth; a mismatched same-id retry is a
  # different grant claiming an id already occupied by an uncertain admission,
  # so it is rejected as :id_conflict BEFORE any mutation. The earlier intent
  # is left byte-for-byte intact (never re-armed, never finalized) and keeps
  # blocking its resource until the original retry converges.
  defp intent_identity_check(state, %Capability{} = cap) do
    ident = grant_identity(cap)

    case Map.get(state.pending_intents, cap.id) do
      nil -> :ok
      {_principal, _resource, ^ident} -> :ok
      _mismatched -> {:error, :id_conflict}
    end
  end

  defp put_intent(state, %Capability{} = cap) do
    %{state | pending_intents: Map.put(state.pending_intents, cap.id, intent_value(cap))}
  end

  # Identity-safe intent value: the canonical {principal, resource} occupancy
  # key (same shape resource_key/1 produces) paired with the exact canonical
  # signed grant identity (Capability.signing_payload/1). The payload lets an
  # exact same-id retry re-arm idempotently while a mismatched same-id retry is
  # rejected at arm time without overwriting the retained uncertainty lock.
  defp intent_value(%Capability{} = cap) do
    {principal_id, resource} = resource_key(cap)
    {principal_id, resource, grant_identity(cap)}
  end

  defp uncertainty_within_bounds?(state, %Capability{} = cap) do
    if Config.quota_enforcement_enabled?() do
      case intent_within_per_agent?(state, cap) do
        :ok -> intent_within_global?(state, cap)
        error -> error
      end
    else
      case pending_within_per_agent?(state, cap) do
        :ok -> pending_within_global?(state, cap)
        error -> error
      end
    end
  end

  # Live count via bounded by_principal list (same source ordinary per-agent
  # quota uses) + pending ledger for this principal. Never Enum over by_id.
  # Exclude cap.id so re-arming/replay does not double-count. +1 for self.
  defp intent_within_per_agent?(state, %Capability{principal_id: p, id: cap_id}) do
    live = live_principal_count(state, p, cap_id)
    pending = pending_principal_count(state, p, cap_id)

    if live + pending + 1 > Config.max_capabilities_per_agent(),
      do: {:error, :at_capacity},
      else: :ok
  end

  defp intent_within_global?(state, %Capability{id: cap_id}) do
    live = map_size(state.by_id) - if(Map.has_key?(state.by_id, cap_id), do: 1, else: 0)
    pending = pending_global_count(state, cap_id)

    if live + pending + 1 > Config.max_global_capabilities(),
      do: {:error, :at_capacity},
      else: :ok
  end

  # Ordinary quotas disabled: bound pending uncertainty alone (no live quota).
  defp pending_within_per_agent?(state, %Capability{principal_id: p, id: cap_id}) do
    pending = pending_principal_count(state, p, cap_id)

    if pending + 1 > Config.max_capabilities_per_agent(),
      do: {:error, :at_capacity},
      else: :ok
  end

  defp pending_within_global?(state, %Capability{id: cap_id}) do
    pending = pending_global_count(state, cap_id)

    if pending + 1 > Config.max_global_capabilities(),
      do: {:error, :at_capacity},
      else: :ok
  end

  defp live_principal_count(state, principal_id, exclude_id) do
    ids = Map.get(state.by_principal, principal_id, [])
    n = length(ids)
    if exclude_id in ids, do: n - 1, else: n
  end

  defp pending_principal_count(state, principal_id, exclude_id) do
    Enum.count(state.pending_intents, fn
      {^exclude_id, _} -> false
      {_, {^principal_id, _, _}} -> true
      _ -> false
    end)
  end

  defp pending_global_count(state, exclude_id) do
    map_size(state.pending_intents) -
      if(Map.has_key?(state.pending_intents, exclude_id), do: 1, else: 0)
  end

  defp clear_intent(state, id),
    do: %{state | pending_intents: Map.delete(state.pending_intents, id)}

  # Single funnel: clear the exact-id intent on every DEFINITIVE outcome;
  # retain it on :outcome_unknown (a durable admission may have committed).
  defp finalize_acknowledged_put_intent({:reply, {:error, :outcome_unknown}, state}, _id),
    do: {:reply, {:error, :outcome_unknown}, state}

  defp finalize_acknowledged_put_intent({:reply, result, state}, id),
    do: {:reply, result, clear_intent(state, id)}

  # Decode + verify an authoritative record for an exact id. Reuses the
  # battle-tested restore validators; any failure/exit => :unverifiable.
  defp decode_and_verify_capability(record, expected_id) do
    with {:ok, data} <- extract_capability_payload(record),
         :ok <- validate_capability_source(expected_id, data),
         {:ok, cap} <- deserialize_restore_capability(data),
         :ok <- validate_deserialized_capability(expected_id, cap),
         :ok <- ack_verify_authority_signature(cap) do
      {:ok, cap}
    else
      _ -> {:error, :unverifiable}
    end
  end

  defp ack_verify_authority_signature(%Capability{} = cap) do
    SystemAuthority.verify_authority_capability_signature(cap)
  rescue
    _ -> {:error, :verification_unavailable}
  catch
    :exit, _ -> {:error, :verification_unavailable}
    :throw, _ -> {:error, :verification_unavailable}
  end

  # Same-resource conflict detection:
  #   - Live: O(1) Map.get on the canonical by_resource index (derived only from
  #     live/restored by_id projection; never from by_principal).
  #   - Uncertainty: O(|pending_intents|) scan over the in-memory ledger, which
  #     is itself bounded by the configured per-principal/global ceilings — not
  #     asymptotic O(1). Do not claim pure O(1) for the combined check.
  # Never scans the full live by_id map or the authoritative durable inventory
  # per grant. Post-admission ambiguity (CAS committed while this GenServer
  # retained its incoming live state) is captured by pending_intents instead of
  # a durable scan. by_principal is never an authority source because it may be
  # stale; by_resource is the single live authority and is maintained on every
  # mutation path.
  defp same_resource_occupancy(state, %Capability{} = cap) do
    if resource_occupied_by_other?(state, cap), do: :occupied, else: :vacant
  end

  # The {principal_id, canonical_resource(resource_uri)} key shared by the
  # canonical index and the uncertainty ledger.
  defp resource_key(%Capability{principal_id: principal_id, resource_uri: resource_uri}) do
    {principal_id, canonical_resource(resource_uri)}
  end

  defp index_resource(state, %Capability{} = cap) do
    key = resource_key(cap)

    %{
      state
      | by_resource:
          Map.update(state.by_resource, key, MapSet.new([cap.id]), &MapSet.put(&1, cap.id))
    }
  end

  defp deindex_resource(state, %Capability{} = cap) do
    key = resource_key(cap)
    %{state | by_resource: remove_id_from_resource_index(state.by_resource, key, cap.id)}
  end

  # Bounded sweep removing an id from any by_resource bucket (used only by the
  # dangling-ref purge path where the cap may no longer be in by_id). Bounded by
  # map_size(by_resource) (<= max_global capabilities).
  defp deindex_resource_by_id(by_resource, id) do
    by_resource
    |> Map.new(fn {key, ids} -> {key, MapSet.delete(ids, id)} end)
    |> drop_empty_resource_buckets()
  end

  defp remove_id_from_resource_index(by_resource, key, id) do
    case Map.get(by_resource, key) do
      nil ->
        by_resource

      ids ->
        by_resource |> Map.put(key, MapSet.delete(ids, id)) |> drop_empty_resource_buckets()
    end
  end

  defp drop_empty_resource_buckets(by_resource) do
    Map.reject(by_resource, fn {_key, ids} -> MapSet.size(ids) == 0 end)
  end

  # Occupied iff another id (live or pending) for this principal+resource
  # exists. Live half is O(1) by_resource lookup; pending half is a
  # quota-bounded O(|pending_intents|) scan. The exact cap.id is always
  # excluded so an exact retry reobserves and converges instead of conflicting
  # with itself.
  defp resource_occupied_by_other?(state, %Capability{} = cap) do
    # Destructure the canonical resource key once (council readability nit):
    # replaces the raw elem(key, N) lookups in the pending occupancy scan.
    {principal, resource} = resource_key(cap)
    cap_id = cap.id

    live_other? =
      state.by_resource
      |> Map.get({principal, resource}, MapSet.new())
      |> MapSet.delete(cap_id)
      |> MapSet.size() > 0

    pending_other? =
      Enum.any?(state.pending_intents, fn
        {^cap_id, _} -> false
        {_id, {^principal, ^resource, _payload}} -> true
        _other -> false
      end)

    live_other? or pending_other?
  end

  # Canonicalize a capability resource URI for same-resource comparison so
  # semantically-equal URIs (e.g. differing only in canonical form) compare as
  # the same resource. Falls back to the raw URI if parsing fails.
  defp canonical_resource(uri) when is_binary(uri) do
    case CapabilityUri.parse(uri) do
      {:ok, parsed} -> CapabilityUri.canonical(parsed)
      {:error, _} -> uri
    end
  rescue
    _ -> uri
  end

  # Idempotent live projection for the EXACT id only. Never reuses the
  # non-idempotent add_capability_to_state/2. Never removes/edits a different
  # id (same-resource occupants survive reobservation); never leaves a ghost
  # (dangling or duplicate ref). A same-id mismatch occupant is NOT overwritten
  # (returns :cannot_canonicalize => caller fails closed).
  defp project_capability_idempotent(state, %Capability{} = cap) do
    id = cap.id
    existing = Map.get(state.by_id, id)

    cond do
      existing != nil and grant_identity(existing) == grant_identity(cap) ->
        # Persistence may normalize atom map keys to strings. Grant identity is
        # the signed canonical payload, so replace only an identity-exact live
        # representation with the verified authoritative representation.
        state = put_in(state, [:by_id, id], cap)
        {:ok, canonicalize_index_for_id(state, cap), :already_present}

      is_nil(existing) ->
        state = remove_dangling_refs_for_id(state, id)
        {:ok, clean_add_capability(state, cap), :added}

      true ->
        {:error, :cannot_canonicalize}
    end
  end

  defp canonicalize_index_for_id(state, %Capability{} = cap) do
    id = cap.id

    by_principal =
      prepend_id_once(purge_id_from_index_map(state.by_principal, id), cap.principal_id, id)

    by_issuer =
      if cap.issuer_id do
        prepend_id_once(purge_id_from_index_map(state.by_issuer, id), cap.issuer_id, id)
      else
        purge_id_from_index_map(state.by_issuer, id)
      end

    by_parent =
      if cap.parent_capability_id do
        prepend_id_once(
          purge_id_from_index_map(state.by_parent, id),
          cap.parent_capability_id,
          id
        )
      else
        purge_id_from_index_map(state.by_parent, id)
      end

    %{state | by_principal: by_principal, by_issuer: by_issuer, by_parent: by_parent}
    |> index_resource(cap)
  end

  defp remove_dangling_refs_for_id(state, id) do
    %{
      state
      | by_principal: purge_id_from_index_map(state.by_principal, id),
        by_resource: deindex_resource_by_id(state.by_resource, id),
        by_issuer: purge_id_from_index_map(state.by_issuer, id),
        by_parent: purge_id_from_index_map(state.by_parent, id),
        by_usage: Map.delete(state.by_usage, id)
    }
  end

  defp clean_add_capability(state, %Capability{} = cap) do
    id = cap.id
    state = put_in(state, [:by_id, id], cap)
    by_principal = prepend_id_once(state.by_principal, cap.principal_id, id)

    by_issuer =
      if cap.issuer_id do
        prepend_id_once(state.by_issuer, cap.issuer_id, id)
      else
        state.by_issuer
      end

    by_parent =
      if cap.parent_capability_id do
        prepend_id_once(state.by_parent, cap.parent_capability_id, id)
      else
        state.by_parent
      end

    %{state | by_principal: by_principal, by_issuer: by_issuer, by_parent: by_parent}
    |> index_resource(cap)
  end

  defp prepend_id_once(map, key, id) do
    Map.update(map, key, [id], fn
      nil -> [id]
      ids -> if id in ids, do: ids, else: [id | ids]
    end)
  end

  defp purge_id_from_index_map(map, id) do
    Map.new(map, fn
      {key, ids} when is_list(ids) -> {key, Enum.reject(ids, &(&1 == id))}
      {key, other} -> {key, other}
    end)
  end

  # Redacting authoritative-read wrappers (never surface id/metadata/signature/record).
  defp acknowledged_authoritative_get(capability_id) do
    if Process.whereis(@cap_store) do
      AuthorityStore.authoritative_get(capability_id, name: @cap_store)
    else
      {:error, :acknowledged_read_failed}
    end
  rescue
    _ -> {:error, :acknowledged_read_failed}
  catch
    _, _ -> {:error, :acknowledged_read_failed}
  end

  defp acknowledged_cas_insert(%Capability{} = cap) do
    if Process.whereis(@cap_store) do
      case CapabilityMutationAudit.put(cap, :create) do
        {:ok, _stored} -> {:ok, :inserted}
        {:error, :conflict} -> {:error, :conflict}
        {:error, _reason} -> {:error, :cas_failed}
      end
    else
      {:error, :cas_failed}
    end
  rescue
    _ -> {:error, :cas_failed}
  catch
    _, _ -> {:error, :cas_failed}
  end

  defp acknowledged_cas_delete(capability_id, %Record{} = observed) do
    if Process.whereis(@cap_store) do
      case CapabilityMutationAudit.delete(capability_id, observed) do
        :ok -> :ok
        {:error, :conflict} -> {:error, :conflict}
        {:error, _reason} -> {:error, :cas_delete_failed}
      end
    else
      {:error, :cas_delete_failed}
    end
  rescue
    _ -> {:error, :cas_delete_failed}
  catch
    _, _ -> {:error, :cas_delete_failed}
  end

  defp acknowledged_reobserve(id, ident) do
    case acknowledged_authoritative_get(id) do
      {:ok, record} ->
        case decode_and_verify_capability(record, id) do
          {:ok, %Capability{} = verified} ->
            if grant_identity(verified) == ident,
              do: {:ok, verified},
              else: {:error, :identity_mismatch}

          {:error, _reason} ->
            {:error, :unverifiable}
        end

      {:error, :not_found} ->
        {:error, :reobserve_missing}

      {:error, _reason} ->
        {:error, :reobserve_failed}
    end
  end

  # ===========================================================================
  # Distributed Signal Subscription
  # ===========================================================================

  defp subscribe_to_distributed_signals do
    SignalSync.establish(
      :capability_store,
      @signal_events,
      Config.distributed_signals_enabled?()
    )
  end

  defp handle_distributed_signal(signal, state) do
    # Ignore signals originating from this node (we already have the state)
    origin_node = signal.data[:origin_node] || signal.data["origin_node"]

    cond do
      origin_node in [node(), Atom.to_string(node())] ->
        state

      # Per-type, not wholesale: revocation must apply even without an
      # authenticated transport, or a capability revoked on another node
      # stays live here. Grants remain gated.
      not SignalSync.admit_remote_security_mutation?(state.signal_sync, signal.type) ->
        state

      true ->
        handle_remote_signal(signal.type, signal.data, state)
    end
  catch
    _, reason ->
      Logger.warning("[CapabilityStore] Failed to handle distributed signal: #{inspect(reason)}")
      state
  end

  defp handle_remote_signal(:capability_granted, data, state) do
    cap_id = data[:capability_id] || data["capability_id"]
    sync_remote_capability(cap_id, state)
  end

  defp handle_remote_signal(type, data, state)
       when type in [
              :capability_revoked,
              :capabilities_revoked_all,
              :capabilities_cascade_revoked,
              :capabilities_scope_revoked
            ] do
    cap_ids = data[:capability_ids] || data["capability_ids"] || []

    if cap_ids != [] do
      # For an explicit revocation this node may hold a delegated copy the
      # revoking node never saw, so follow the local delegation index as well
      # as the ids received. Not for `:capability_revoked`: replacement and
      # usage exhaustion emit it too and must leave delegations alone.
      cap_ids =
        if type == :capability_revoked,
          do: cap_ids,
          else: Enum.uniq(cap_ids ++ descendant_ids(state, Enum.filter(cap_ids, &is_binary/1)))

      Logger.debug("[CapabilityStore] Evicting #{length(cap_ids)} remotely revoked capabilities")
      Enum.each(cap_ids, &authoritative_delete_persisted_capability/1)
      revoke_capability_ids(state, cap_ids)
    else
      state
    end
  end

  defp handle_remote_signal(_type, _data, state), do: state

  defp sync_remote_capability(nil, state), do: state

  defp sync_remote_capability(cap_id, state) do
    case load_capability_from_backend(cap_id) do
      {:ok, cap} ->
        Logger.debug("[CapabilityStore] Synced remote capability #{cap_id}")
        add_capability_to_indexes(state, cap)

      {:error, _} ->
        state
    end
  end

  defp add_capability_to_indexes(state, cap) do
    state =
      case Map.get(state.by_id, cap.id) do
        %Capability{} = previous ->
          usage = Map.fetch(state.by_usage, cap.id)
          state = remove_capability_from_indexes(state, cap.id, previous)

          case usage do
            {:ok, count} -> put_in(state, [:by_usage, cap.id], count)
            :error -> state
          end

        nil ->
          state
      end

    principal_ids = Map.get(state.by_principal, cap.principal_id, [])
    updated_ids = if cap.id in principal_ids, do: principal_ids, else: [cap.id | principal_ids]

    state
    |> put_in([:by_id, cap.id], cap)
    |> put_in([:by_principal, cap.principal_id], updated_ids)
    |> index_resource(cap)
    |> index_by_issuer(cap)
    |> index_by_parent(cap)
  end

  defp load_capability_from_backend(cap_id) do
    if Process.whereis(@cap_store) do
      case AuthorityStore.authoritative_get(cap_id, name: @cap_store) do
        {:ok, %Record{data: data}} ->
          Serializer.deserialize(data)

        error ->
          error
      end
    else
      {:error, :store_unavailable}
    end
  catch
    _, reason -> {:error, reason}
  end

  # ===========================================================================
  # Distributed Signal Emission
  # ===========================================================================

  defp emit_capability_signal(state, type, cap) do
    if Config.distributed_signals_requested?() do
      SignalSync.emit(
        Map.get(state, :signal_sync),
        :security,
        type,
        %{
          capability_id: cap.id,
          principal_id: cap.principal_id,
          resource_uri: cap.resource_uri,
          origin_node: node()
        },
        scope: :cluster
      )
    end
  catch
    _, _ -> :ok
  end

  defp emit_revocation_signal(state, type, cap_ids, principal_id) do
    if Config.distributed_signals_requested?() do
      SignalSync.emit(
        Map.get(state, :signal_sync),
        :security,
        type,
        %{
          capability_ids: cap_ids,
          principal_id: principal_id,
          origin_node: node()
        },
        scope: :cluster
      )
    end
  catch
    _, _ -> :ok
  end

  # ===========================================================================
  # Persistence via AuthorityStore
  # ===========================================================================

  @cap_store :arbor_security_capabilities

  defp replace_persisted_capability(existing_cap, replacement_cap) do
    with :ok <- persist_capability(replacement_cap, acknowledged: true),
         :ok <- delete_replaced_persisted_capability(existing_cap.id, replacement_cap.id) do
      :ok
    else
      {:error, reason} -> compensate_replacement(existing_cap, replacement_cap, reason)
      other -> compensate_replacement(existing_cap, replacement_cap, {:invalid_result, other})
    end
  end

  defp compensate_replacement(existing_cap, replacement_cap, original_reason) do
    restore_result = persist_capability(existing_cap, acknowledged: true)

    delete_result =
      if existing_cap.id == replacement_cap.id do
        :ok
      else
        authoritative_delete_persisted_capability(replacement_cap.id)
      end

    case {restore_result, delete_result} do
      {:ok, :ok} ->
        {:error, {:capability_replacement_failed, original_reason}}

      _ ->
        {:error,
         {:capability_replacement_outcome_unknown,
          %{
            original: original_reason,
            restore_existing: restore_result,
            delete_replacement: delete_result
          }}}
    end
  end

  defp delete_replaced_persisted_capability(replaced_id, replacement_id)
       when replaced_id == replacement_id,
       do: :ok

  defp delete_replaced_persisted_capability(replaced_id, _replacement_id) do
    authoritative_delete_persisted_capability(replaced_id)
  end

  defp authoritative_delete_persisted_capability(capability_id) do
    if Process.whereis(@cap_store) do
      case CapabilityMutationAudit.delete(capability_id) do
        :ok ->
          :ok

        {:error, reason} = error ->
          Logger.error(
            "Failed to authoritatively delete capability #{capability_id}: " <>
              "#{inspect(reason)}"
          )

          error

        other ->
          Logger.error(
            "Invalid authoritative delete result for capability #{capability_id}: " <>
              "#{inspect(other)}"
          )

          {:error, :invalid_persistence_result}
      end
    else
      {:error, :capability_store_unavailable}
    end
  catch
    _, reason ->
      Logger.error(
        "Authoritative delete failed for capability #{capability_id}: #{inspect(reason)}"
      )

      {:error, reason}
  end

  defp persist_capability(cap, _opts) do
    if Process.whereis(@cap_store) do
      result = CapabilityMutationAudit.put(cap, :upsert)

      case result do
        :ok ->
          :ok

        {:ok, _stored} ->
          :ok

        {:error, reason} = error ->
          Logger.warning("Failed to persist capability #{cap.id}: #{inspect(reason)}")
          error

        other ->
          Logger.warning("Invalid persistence result for capability #{cap.id}: #{inspect(other)}")
          {:error, :invalid_persistence_result}
      end
    else
      {:error, :capability_store_unavailable}
    end
  catch
    _, reason ->
      Logger.warning("Failed to persist capability #{cap.id}: #{inspect(reason)}")
      {:error, reason}
  end

  defp delete_persisted_capability(cap_id) do
    authoritative_delete_persisted_capability(cap_id)
  end

  defp restore_from_store(state, ownership) do
    # Reconcile journal facts from authoritative storage only. Never replay a
    # prepared grant or invent an outcome while storage is unavailable.
    with :ok <- reconcile_authority_audit(ownership) do
      case Process.whereis(@cap_store) do
        pid when is_pid(pid) ->
          restore_from_available_store(state, ownership)

        # Omitted-store path: :activation_only does not start the named
        # :arbor_security_capabilities AuthorityStore. Keep empty in-memory state.
        nil ->
          {:ok, state}
      end
    end
  end

  defp restore_from_available_store(state, ownership) do
    with {:ok, entries} <- take_restore_entries(ownership),
         {:ok, candidates, counters} <- load_restore_candidates(entries),
         {:ok, winners, counters} <- select_restore_winners(candidates, counters),
         :ok <- enforce_restored_quotas(winners) do
      state = rebuild_restore_indexes(state, winners, counters)
      {:ok, state}
    end
  rescue
    _ ->
      {:error, :restore_error}
  catch
    _, _ ->
      {:error, :restore_error}
  end

  defp take_restore_entries(:runtime) do
    normalize_restore_entries(AuthorityStore.take_hydrated_entries(name: @cap_store))
  end

  defp take_restore_entries({:startup, supervisor}) do
    normalize_restore_entries(
      AuthorityStore.take_hydrated_entries_from_supervisor(supervisor, name: @cap_store)
    )
  end

  defp normalize_restore_entries(result) do
    case result do
      {:ok, entries} when is_list(entries) ->
        {:ok, entries}

      {:error, reason} when is_atom(reason) ->
        {:error, map_hydration_failure_reason(reason)}

      _other ->
        {:error, :hydration_failed}
    end
  end

  defp reconcile_authority_audit(:runtime), do: CapabilityMutationAudit.reconcile()

  defp reconcile_authority_audit({:startup, supervisor}) do
    case AuditJournalOwner.pending_intents_from_supervisor(supervisor) do
      {:ok, pending} when is_list(pending) ->
        Enum.reduce_while(pending, :ok, fn entry, :ok ->
          case reconcile_startup_intent(supervisor, entry) do
            :ok -> {:cont, :ok}
            {:error, _reason} = error -> {:halt, error}
          end
        end)

      _other ->
        {:error, :audit_unavailable}
    end
  end

  defp reconcile_startup_intent(
         supervisor,
         %{"intent" => intent, "status" => "prepared"}
       )
       when is_map(intent) do
    with key when is_binary(key) <- Map.get(intent, "authority_key"),
         {:ok, current} <-
           AuthorityStore.authoritative_entry_from_supervisor(
             supervisor,
             key,
             name: @cap_store
           ) do
      record_startup_observation(supervisor, intent, AuditCore.observation(intent, current))
    else
      _other -> :ok
    end
  end

  defp reconcile_startup_intent(_supervisor, _entry), do: :ok

  # Match the runtime reconciler: an unknown result, or an exact unchanged
  # before-fence, remains pending for a later authoritative retry. Every
  # terminal observation is durably recorded before capability hydration.
  defp record_startup_observation(_supervisor, _intent, :unknown), do: :ok

  defp record_startup_observation(_supervisor, _intent, {:rejected, "before_mismatch"}),
    do: :ok

  defp record_startup_observation(supervisor, intent, observation) do
    case AuditJournalOwner.observe_from_supervisor(
           supervisor,
           intent["operation_id"],
           observation
         ) do
      {:ok, _status} -> :ok
      _other -> {:error, :audit_unavailable}
    end
  end

  defp complete_pending_startup(state, supervisor) do
    case restore_and_certify_startup(state, supervisor) do
      {:ok, certified} ->
        case subscribe_to_distributed_signals() do
          {:ok, signal_sync} ->
            schedule_cleanup()
            {:ok, %{certified | signal_sync: signal_sync, initialization: :ready}}

          {:error, reason} ->
            {:error, {:security_sync_subscription_failed, reason}, certified}
        end

      {:error, reason} when is_atom(reason) ->
        {:error, {:capability_restore_failed, reason}, state}

      {:error, _reason} ->
        {:error, {:capability_restore_failed, :invalid_capability_record}, state}
    end
  end

  defp restore_and_certify_startup(state, supervisor) do
    with {:ok, restored} <- restore_from_store(state, {:startup, supervisor}),
         {:ok, certified} <- certify(restored) do
      {:ok, certified}
    end
  end

  defp startup_supervisor_pid do
    case Process.get(:"$ancestors") do
      [pid | _] when is_pid(pid) -> linked_supervisor(pid)
      [name | _] when is_atom(name) -> name |> Process.whereis() |> linked_supervisor()
      _other -> {:error, :security_supervisor_unavailable}
    end
  end

  defp linked_supervisor(pid) when is_pid(pid) do
    case Process.info(self(), :links) do
      {:links, links} when is_list(links) ->
        if pid in links,
          do: {:ok, pid},
          else: {:error, :security_supervisor_unavailable}

      _other ->
        {:error, :security_supervisor_unavailable}
    end
  end

  defp linked_supervisor(_pid), do: {:error, :security_supervisor_unavailable}

  defp map_hydration_failure_reason(reason)
       when reason in [
              :inventory_limit_exceeded,
              :incomplete_inventory,
              :invalid_backend_response,
              :backend_unavailable,
              :bounded_inventory_unsupported
            ],
       do: reason

  defp map_hydration_failure_reason(:invalid_backend_record), do: :invalid_capability_record
  defp map_hydration_failure_reason(:key_mismatch), do: :invalid_capability_record

  defp map_hydration_failure_reason(:hydration_limit_exceeded),
    do: :inventory_limit_exceeded

  defp map_hydration_failure_reason(:hydration_unavailable), do: :hydration_unavailable

  defp map_hydration_failure_reason(_), do: :hydration_failed

  defp load_restore_candidates(entries) do
    counters = %{
      restore_scanned: 0,
      restore_active: 0,
      restore_expired: 0,
      restore_superseded: 0,
      restore_rejected: 0
    }

    Enum.reduce_while(entries, {:ok, [], counters}, fn entry, {:ok, acc, counters} ->
      case load_restore_candidate(entry) do
        {:ok, cap} ->
          counters = Map.update!(counters, :restore_scanned, &(&1 + 1))
          {:cont, {:ok, [cap | acc], counters}}

        {:error, reason} ->
          {:halt, {:error, reason}}
      end
    end)
  end

  defp load_restore_candidate({key, %Record{} = value}) when is_binary(key) do
    with {:ok, data} <- extract_capability_payload(value),
         :ok <- validate_capability_source(key, data),
         {:ok, cap} <- deserialize_restore_capability(data),
         :ok <- validate_deserialized_capability(key, cap) do
      {:ok, cap}
    else
      {:error, reason} when is_atom(reason) -> {:error, reason}
      {:error, _} -> {:error, :invalid_capability_record}
      _ -> {:error, :invalid_capability_record}
    end
  end

  defp load_restore_candidate(_entry), do: {:error, :invalid_capability_record}

  # Every Serializer failure is a closed invalid record — never surface exception
  # terms or admit lossy defaults (signature nil, empty chain, depth 3, etc.).
  defp deserialize_restore_capability(data) when is_map(data) do
    case Serializer.deserialize(data) do
      {:ok, %Capability{} = cap} -> {:ok, cap}
      {:error, _} -> {:error, :invalid_capability_record}
      _ -> {:error, :invalid_capability_record}
    end
  rescue
    _ -> {:error, :invalid_capability_record}
  catch
    _, _ -> {:error, :invalid_capability_record}
  end

  defp deserialize_restore_capability(_), do: {:error, :invalid_capability_record}

  defp extract_capability_payload(%Record{data: data}) when is_map(data), do: {:ok, data}
  defp extract_capability_payload(data) when is_map(data), do: {:ok, data}
  defp extract_capability_payload(_), do: {:error, :invalid_capability_record}

  defp validate_capability_source(key, data) when is_map(data) do
    id = Map.get(data, "id")
    principal_id = Map.get(data, "principal_id")
    resource_uri = Map.get(data, "resource_uri")
    granted_at = Map.get(data, "granted_at")
    expires_at = Map.get(data, "expires_at")
    not_before = Map.get(data, "not_before")
    signed_at = Map.get(data, "signed_at")
    issuer_signature = Map.get(data, "issuer_signature")
    delegation_chain = Map.get(data, "delegation_chain")
    parent_capability_id = Map.get(data, "parent_capability_id")
    constraints = Map.get(data, "constraints")
    metadata = Map.get(data, "metadata")
    delegation_depth = Map.get(data, "delegation_depth")
    max_uses = Map.get(data, "max_uses")
    allowed_delegatees = Map.get(data, "allowed_delegatees")
    session_id = Map.get(data, "session_id")
    task_id = Map.get(data, "task_id")
    principal_scope = Map.get(data, "principal_scope")
    issuer_id = Map.get(data, "issuer_id")

    issue =
      cond do
        not (is_binary(id) and id != "" and id == key) ->
          :id

        not (is_binary(principal_id) and principal_id != "") ->
          :principal_id

        not (is_binary(resource_uri) and resource_uri != "") ->
          :resource_uri

        not valid_required_datetime_source?(granted_at) ->
          :granted_at

        not valid_optional_datetime_source?(expires_at) ->
          :expires_at

        # Serializer maps malformed optional datetimes to nil; reject bad source
        # not_before/signed_at before deserialize so future-use restrictions and
        # signing timestamps cannot be silently dropped on restore.
        not valid_optional_datetime_source?(not_before) ->
          :not_before

        not valid_optional_datetime_source?(signed_at) ->
          :signed_at

        # Non-nil issuer_signature that is not valid hex would decode to nil and
        # drop a persisted signature — reject before decode.
        not valid_optional_issuer_signature_source?(issuer_signature) ->
          :issuer_signature

        not valid_delegation_chain_source?(delegation_chain, parent_capability_id) ->
          :delegation_chain

        # Serializer defaults non-map constraints/metadata via || %{} or crashes;
        # reject non-map so restore cannot invent empty maps.
        not valid_required_map_source?(constraints) ->
          :constraints

        not valid_required_map_source?(metadata) ->
          :metadata

        # Serializer defaults missing/nil depth to 3; require a concrete non-neg int.
        not valid_delegation_depth_source?(delegation_depth) ->
          :delegation_depth

        not valid_optional_positive_integer_source?(max_uses) ->
          :max_uses

        not valid_optional_binary_list_source?(allowed_delegatees) ->
          :allowed_delegatees

        not valid_optional_binary_source?(session_id) ->
          :session_id

        not valid_optional_binary_source?(task_id) ->
          :task_id

        not valid_optional_binary_source?(principal_scope) ->
          :principal_scope

        not valid_optional_nonempty_binary_source?(issuer_id) ->
          :issuer_id

        true ->
          nil
      end

    case issue do
      nil ->
        :ok

      field ->
        Logger.error("Capability restore rejected persisted record: invalid #{field}")

        {:error, :invalid_capability_record}
    end
  end

  defp validate_capability_source(_key, _data), do: {:error, :invalid_capability_record}

  defp valid_required_datetime_source?(iso) when is_binary(iso) do
    match?({:ok, %DateTime{}, _}, DateTime.from_iso8601(iso))
  end

  defp valid_required_datetime_source?(_), do: false

  defp valid_optional_datetime_source?(nil), do: true

  defp valid_optional_datetime_source?(iso) when is_binary(iso) do
    match?({:ok, %DateTime{}, _}, DateTime.from_iso8601(iso))
  end

  defp valid_optional_datetime_source?(_), do: false

  defp valid_optional_issuer_signature_source?(nil), do: true

  defp valid_optional_issuer_signature_source?(hex) when is_binary(hex) and hex != "" do
    # Reject odd-length / non-hex so decode_optional_binary cannot nil-out a
    # non-nil persisted signature.
    match?({:ok, _}, Base.decode16(hex, case: :mixed))
  end

  defp valid_optional_issuer_signature_source?(_), do: false

  defp valid_required_map_source?(value) when is_map(value), do: true
  defp valid_required_map_source?(_), do: false

  defp valid_optional_positive_integer_source?(nil), do: true

  defp valid_optional_positive_integer_source?(value)
       when is_integer(value) and value > 0,
       do: true

  defp valid_optional_positive_integer_source?(_), do: false

  defp valid_optional_binary_list_source?(nil), do: true

  defp valid_optional_binary_list_source?(values) when is_list(values),
    do: Enum.all?(values, &is_binary/1)

  defp valid_optional_binary_list_source?(_), do: false

  defp valid_optional_binary_source?(nil), do: true
  defp valid_optional_binary_source?(value), do: is_binary(value)

  defp valid_optional_nonempty_binary_source?(nil), do: true

  defp valid_optional_nonempty_binary_source?(value),
    do: is_binary(value) and value != ""

  # Capability.new/1 defines 10 as the hard contract ceiling. A lower runtime
  # quota is enforced separately over restored winners.
  defp valid_delegation_depth_source?(depth)
       when is_integer(depth) and depth >= 0 and depth <= 10,
       do: true

  defp valid_delegation_depth_source?(_), do: false

  # Serializer lossily maps an absent/non-list chain to []; persisted records
  # must carry the concrete list plus parent/chain coherence.
  defp valid_delegation_chain_source?(chain, parent_capability_id) when is_list(chain) do
    records_valid? = Enum.all?(chain, &valid_delegation_record_source?/1)

    parent_ok? =
      is_nil(parent_capability_id) or
        (is_binary(parent_capability_id) and parent_capability_id != "")

    coherent? =
      case {parent_capability_id, chain} do
        {nil, []} -> true
        {nil, [_ | _]} -> false
        {parent, []} when not is_nil(parent) -> false
        {parent, [_ | _]} when is_binary(parent) -> true
        _ -> false
      end

    records_valid? and parent_ok? and coherent?
  end

  defp valid_delegation_chain_source?(_chain, _parent), do: false

  defp valid_delegation_record_source?(record) when is_map(record) do
    delegator_id = Map.get(record, "delegator_id")
    signature = Map.get(record, "delegator_signature")
    constraints = Map.get(record, "constraints")
    delegated_at = Map.get(record, "delegated_at")

    is_binary(delegator_id) and delegator_id != "" and
      valid_required_signature_source?(signature) and is_map(constraints) and
      valid_optional_datetime_source?(delegated_at)
  end

  defp valid_delegation_record_source?(_), do: false

  defp valid_required_signature_source?(hex) when is_binary(hex) and hex != "" do
    match?({:ok, decoded} when byte_size(decoded) > 0, Base.decode16(hex, case: :mixed))
  end

  defp valid_required_signature_source?(_), do: false

  defp validate_deserialized_capability(key, %Capability{} = cap) do
    cond do
      not (is_binary(cap.id) and cap.id != "" and cap.id == key) ->
        {:error, :invalid_capability_record}

      not (is_binary(cap.principal_id) and cap.principal_id != "") ->
        {:error, :invalid_capability_record}

      not (is_binary(cap.resource_uri) and cap.resource_uri != "") ->
        {:error, :invalid_capability_record}

      not match?(%DateTime{}, cap.granted_at) ->
        {:error, :invalid_capability_record}

      not (is_nil(cap.expires_at) or match?(%DateTime{}, cap.expires_at)) ->
        {:error, :invalid_capability_record}

      not (is_nil(cap.not_before) or match?(%DateTime{}, cap.not_before)) ->
        {:error, :invalid_capability_record}

      not (is_nil(cap.signed_at) or match?(%DateTime{}, cap.signed_at)) ->
        {:error, :invalid_capability_record}

      not (is_nil(cap.issuer_signature) or is_binary(cap.issuer_signature)) ->
        {:error, :invalid_capability_record}

      cap.issuer_signature == "" ->
        {:error, :invalid_capability_record}

      not is_list(cap.delegation_chain) ->
        {:error, :invalid_capability_record}

      not Enum.all?(cap.delegation_chain, &valid_deserialized_delegation_record?/1) ->
        {:error, :invalid_capability_record}

      not is_map(cap.constraints) ->
        {:error, :invalid_capability_record}

      not is_map(cap.metadata) ->
        {:error, :invalid_capability_record}

      not (is_integer(cap.delegation_depth) and cap.delegation_depth >= 0 and
               cap.delegation_depth <= 10) ->
        {:error, :invalid_capability_record}

      not (is_nil(cap.max_uses) or (is_integer(cap.max_uses) and cap.max_uses > 0)) ->
        {:error, :invalid_capability_record}

      not valid_deserialized_binary_list?(cap.allowed_delegatees) ->
        {:error, :invalid_capability_record}

      not valid_deserialized_optional_binary?(cap.session_id) ->
        {:error, :invalid_capability_record}

      not valid_deserialized_optional_binary?(cap.task_id) ->
        {:error, :invalid_capability_record}

      not valid_deserialized_optional_binary?(cap.principal_scope) ->
        {:error, :invalid_capability_record}

      not valid_deserialized_optional_nonempty_binary?(cap.issuer_id) ->
        {:error, :invalid_capability_record}

      not valid_deserialized_delegation_coherence?(cap) ->
        {:error, :invalid_capability_record}

      true ->
        :ok
    end
  end

  defp validate_deserialized_capability(_key, _cap), do: {:error, :invalid_capability_record}

  defp valid_deserialized_binary_list?(nil), do: true

  defp valid_deserialized_binary_list?(values) when is_list(values),
    do: Enum.all?(values, &is_binary/1)

  defp valid_deserialized_binary_list?(_), do: false

  defp valid_deserialized_optional_binary?(nil), do: true
  defp valid_deserialized_optional_binary?(value), do: is_binary(value)

  defp valid_deserialized_optional_nonempty_binary?(nil), do: true

  defp valid_deserialized_optional_nonempty_binary?(value),
    do: is_binary(value) and value != ""

  defp valid_deserialized_delegation_record?(
         %{
           delegator_id: delegator_id,
           delegator_signature: signature,
           constraints: constraints
         } = record
       ) do
    delegated_at = Map.get(record, :delegated_at)

    is_binary(delegator_id) and delegator_id != "" and is_binary(signature) and
      byte_size(signature) > 0 and is_map(constraints) and
      valid_deserialized_optional_datetime?(delegated_at)
  end

  defp valid_deserialized_delegation_record?(_), do: false

  defp valid_deserialized_optional_datetime?(nil), do: true
  defp valid_deserialized_optional_datetime?(%DateTime{}), do: true
  defp valid_deserialized_optional_datetime?(_), do: false

  defp valid_deserialized_delegation_coherence?(%Capability{
         parent_capability_id: nil,
         delegation_chain: []
       }),
       do: true

  defp valid_deserialized_delegation_coherence?(%Capability{
         parent_capability_id: parent,
         delegation_chain: [_ | _]
       })
       when is_binary(parent) and parent != "",
       do: true

  defp valid_deserialized_delegation_coherence?(_), do: false

  defp select_restore_winners(candidates, counters) do
    now = DateTime.utc_now()

    grouped =
      Enum.group_by(candidates, fn cap -> {cap.principal_id, cap.resource_uri} end)

    {winners, counters} =
      Enum.reduce(grouped, {[], counters}, fn {_pair, group}, {acc, counters} ->
        sorted = sort_caps_by_recency_desc(group)
        [winner | rest] = sorted
        superseded = length(rest)

        counters = Map.update!(counters, :restore_superseded, &(&1 + superseded))

        cond do
          expired_at?(winner, now) ->
            counters = Map.update!(counters, :restore_expired, &(&1 + 1))
            {acc, counters}

          not is_nil(winner.max_uses) ->
            # Usage counters are intentionally process-local today. Restoring a
            # limited-use grant would reset its consumed budget and expand
            # authority, so omit it until consumption has durable accounting.
            counters = Map.update!(counters, :restore_rejected, &(&1 + 1))
            {acc, counters}

          true ->
            counters = Map.update!(counters, :restore_active, &(&1 + 1))
            {[winner | acc], counters}
        end
      end)

    # Deterministic winner list so index rebuild never depends on map iteration.
    {:ok, sort_caps_by_recency_desc(winners), counters}
  end

  # Live put prepends to by_principal, so the first ID is the newest insertion.
  # Restore mirrors that selection order for find_authorizing/2: granted_at DESC,
  # then capability id DESC as a stable tie-breaker.
  defp sort_caps_by_recency_desc(caps) do
    Enum.sort(caps, &capability_recency_desc?/2)
  end

  defp capability_recency_desc?(a, b) do
    case DateTime.compare(a.granted_at, b.granted_at) do
      :gt -> true
      :lt -> false
      :eq -> a.id >= b.id
    end
  end

  defp expired_at?(%{expires_at: nil}, _now), do: false

  defp expired_at?(%{expires_at: expires_at}, now) do
    DateTime.compare(now, expires_at) == :gt
  end

  defp enforce_restored_quotas(winners) do
    if Config.quota_enforcement_enabled?() do
      with :ok <- enforce_restored_delegation_depth_quota(winners),
           :ok <- enforce_restored_global_quota(winners) do
        enforce_restored_per_principal_quotas(winners)
      end
    else
      :ok
    end
  end

  defp enforce_restored_delegation_depth_quota(winners) do
    max_depth = Config.max_delegation_depth()

    if Enum.any?(winners, &(&1.delegation_depth > max_depth)) do
      {:error, :restored_delegation_depth_exceeded}
    else
      :ok
    end
  end

  defp enforce_restored_global_quota(winners) do
    max_global = Config.max_global_capabilities()

    if length(winners) > max_global do
      {:error, :restored_global_quota_exceeded}
    else
      :ok
    end
  end

  defp enforce_restored_per_principal_quotas(winners) do
    max_per = Config.max_capabilities_per_agent()

    winners
    |> Enum.frequencies_by(& &1.principal_id)
    |> Enum.reduce_while(:ok, fn {_principal, count}, :ok ->
      if count > max_per do
        {:halt, {:error, :restored_per_principal_quota_exceeded}}
      else
        {:cont, :ok}
      end
    end)
  end

  defp rebuild_restore_indexes(state, winners, counters) do
    # winners are already recency-desc sorted; materialize every runtime index
    # from that order so find_authorizing/list order is restart-stable.
    ordered = sort_caps_by_recency_desc(winners)
    by_id = Map.new(ordered, fn cap -> {cap.id, cap} end)
    by_principal = restore_index_by(ordered, & &1.principal_id)

    by_resource = build_restore_resource_index(ordered)

    by_issuer =
      ordered
      |> Enum.reject(fn cap -> is_nil(cap.issuer_id) end)
      |> restore_index_by(& &1.issuer_id)

    by_parent =
      ordered
      |> Enum.reject(fn cap -> is_nil(cap.parent_capability_id) end)
      |> restore_index_by(& &1.parent_capability_id)

    restore_stats = Map.put(counters, :total_granted, counters.restore_active)

    %{
      state
      | by_id: by_id,
        by_principal: by_principal,
        by_resource: by_resource,
        by_issuer: by_issuer,
        by_parent: by_parent,
        stats: Map.merge(state.stats, restore_stats)
    }
  end

  defp restore_index_by(caps, key_fun) do
    caps
    |> Enum.group_by(key_fun)
    |> Map.new(fn {key, group} ->
      ids =
        group
        |> sort_caps_by_recency_desc()
        |> Enum.map(& &1.id)

      {key, ids}
    end)
  end

  # Canonical live principal/resource index, rebuilt from the restored
  # authoritative projection. Derived ONLY from the restored winners (mirrors
  # by_id), never from by_principal, so a stale by_principal cannot hide a
  # same-resource conflict. pending_intents is in-memory only and stays empty
  # after restart (occupancy is rebuilt from the complete restored projection).
  defp build_restore_resource_index(ordered) do
    Enum.reduce(ordered, %{}, fn cap, acc ->
      Map.update(acc, resource_key(cap), MapSet.new([cap.id]), &MapSet.put(&1, cap.id))
    end)
  end
end
