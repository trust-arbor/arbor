defmodule Arbor.Agent.Lifecycle do
  @moduledoc """
  Orchestrates the full agent lifecycle: create, restore, start, stop, destroy.

  This is the primary API for agent management. It coordinates identity,
  security, memory, and execution into a single flow — the trust-arbor
  equivalent of old arbor's `Arbor.Seed.new("id", template: CodeCompanion)`.

  ## Examples

      # From template (first arg is display name, not agent_id)
      {:ok, profile} = Lifecycle.create("Scout", template: "scout")
      profile.agent_id  #=> "agent_a4f2..."  (crypto-derived)
      profile.display_name  #=> "Scout"

      # From options (inline character)
      {:ok, profile} = Lifecycle.create("My Agent",
        character: Character.new(name: "My Agent", values: ["helpfulness"]),
        initial_goals: [%{type: :achieve, description: "Complete the review"}],
        capabilities: [%{resource: "arbor://fs/read/repo"}]
      )

      # Restore from disk
      {:ok, profile} = Lifecycle.restore("scout-1")

      # List all agents
      profiles = Lifecycle.list_agents()
  """

  alias Arbor.Agent.{
    ConfigCore,
    BranchSupervisor,
    Character,
    ExactTemplatePolicy,
    Executor,
    Profile,
    ProfileAuthorityOwner,
    ProfileStore,
    SessionConfig,
    SessionManager,
    TemplateStore
  }

  alias Arbor.Agent.RuntimeAdmission.OrdinaryStart

  alias Arbor.Common.SafePath
  alias Arbor.Contracts.Memory.Goal

  require Logger

  # Tags an exact profile's start-worker failure so start/2 (the caller, which
  # holds the authority) runs the fail-closed cleanup. Internal to this module.
  @exact_start_cleanup :exact_start_cleanup_required

  @session_turn_capability_uris [
    "arbor://orchestrator/execute",
    "arbor://orchestrator/execute/exec",
    "arbor://orchestrator/execute/compute",
    "arbor://orchestrator/execute/transform",
    "arbor://orchestrator/execute/unknown"
  ]

  @doc """
  Create a new agent from a template or options.

  The first argument is the human-readable display name (e.g., "Claude").
  The cryptographic identity generates the actual agent_id ("agent_<hex>").

  ## Steps

  1. Resolve template → character + security opts
  2. Generate cryptographic identity (derives agent_id from public key)
  3. Register identity (public key only)
  4. System authority endorses the identity
  5. Create keychain
  6. Grant initial capabilities
  7. Initialize memory
  8. Set initial goals
  9. Build and persist profile
  10. Emit creation signal

  ## Options of note

  - `:actor_authority` — caller-owned authority for an already registered
    principal that is authorized to enroll the identity and grant every
    requested capability. Creation fails closed when it is absent.
  - `:return_identity` — when `true`, returns `{:ok, profile, identity}` with
    the in-memory `Identity` struct **including the freshly-generated private
    key**. Required for external-agent registration flows where the caller
    (e.g., a dashboard event handler) must hand the private key to the external
    tool exactly once. Defaults to `false`; when omitted, the standard
    `{:ok, profile}` shape is returned and the private key is only stored in
    encrypted at-rest form via SigningKeyStore.
  """
  @spec create(String.t(), keyword()) ::
          {:ok, Profile.t()}
          | {:ok, Profile.t(), Arbor.Contracts.Security.Identity.t()}
          | {:error, term()}
  def create(display_name, opts \\ []) do
    with {:ok, character, opts} <- resolve_template(opts),
         :ok <- require_exact_cleanup_ready(opts),
         {:ok, identity} <- generate_identity(display_name) do
      case run_creation(display_name, character, identity, opts) do
        {:ok, _profile} = success ->
          success

        {:ok, _profile, _identity} = success ->
          success

        {:error, _reason} = error ->
          rollback_failed_creation(identity.agent_id, opts)
          error
      end
    end
  end

  defp require_exact_cleanup_ready(opts) do
    if Keyword.has_key?(opts, :exact_template_policy),
      do: ProfileAuthorityOwner.activation_failure_ready?(),
      else: :ok
  end

  defp run_creation(display_name, character, identity, opts) do
    do_create(display_name, character, identity, opts)
  rescue
    error -> {:error, {:creation_exception, Exception.message(error)}}
  catch
    :exit, reason -> {:error, {:creation_exit, reason}}
    kind, reason -> {:error, {:creation_failure, kind, reason}}
  end

  defp do_create(display_name, character, identity, opts) do
    with {:ok, actor_authority} <- mutation_authority(opts),
         :ok <- register_identity(identity, actor_authority),
         {:ok, endorsement} <- endorse_identity(identity, actor_authority),
         agent_id = identity.agent_id,
         :ok <- persist_signing_key(agent_id, identity, actor_authority),
         :ok <- grant_initial_capabilities(agent_id, opts, actor_authority),
         :ok <- grant_workspace_capabilities(agent_id, opts, actor_authority),
         :ok <- maybe_delegate_from_parent(agent_id, opts, actor_authority),
         {:ok, _pid} <- init_memory(agent_id, opts[:memory_opts] || []),
         :ok <- set_initial_goals(agent_id, opts[:initial_goals] || []),
         :ok <- seed_template_identity(agent_id, character, opts) do
      profile =
        build_profile(agent_id, display_name, identity, endorsement, agent_id, character, opts)

      case ensure_trust_profile(agent_id, opts) do
        :ok ->
          # Trust profile setup can asynchronously synchronize capabilities.
          # Reconcile after it so exact authority is the final creation state.
          persistence_result =
            with :ok <-
                   reconcile_exact_authority_after_trust(agent_id, opts, actor_authority) do
              persist_profile(profile)
            end

          case persistence_result do
            :ok ->
              unless Keyword.has_key?(opts, :exact_template_policy) do
                grant_owner_chat_capability(agent_id, opts, actor_authority)

                grant_owner_disclosure_right(
                  agent_id,
                  extract_principal_id(opts),
                  actor_authority
                )

                grant_self_memory_capabilities(agent_id, actor_authority)
              end

              emit_created_signal(profile)

              if Keyword.get(opts, :return_identity, false) do
                {:ok, profile, identity}
              else
                {:ok, profile}
              end

            {:error, reason} ->
              {:error, {:persist_failed, reason}}
          end

        {:error, reason} ->
          {:error, {:trust_profile_failed, reason}}
      end
    end
  end

  @doc """
  Ensure an agent's identity and capabilities are registered without starting
  any processes. Reads the profile from disk, re-registers the identity in the
  security subsystem, and re-grants capabilities from the template.

  Use this when you need an agent's authorization to be active (e.g., for
  orchestrator pipeline execution) without running a full agent process.

  Returns `{:ok, agent_id}` or `{:error, reason}`.
  """
  @spec ensure_identity(String.t(), keyword()) :: {:ok, String.t()} | {:error, term()}
  def ensure_identity(agent_id, opts \\ []) do
    case restore(agent_id) do
      {:ok, profile} ->
        case prepare_and_activate_authority(profile, opts) do
          {:ok, _prepared_profile, _policy_mode} ->
            {:ok, agent_id}

          {:error, _} = error ->
            handle_authority_failure(profile, error, opts)
        end

      {:error, _} = error ->
        error
    end
  end

  @doc """
  Build a signer function for an agent.

  Loads the agent's signing private key from encrypted storage and returns
  a function that can produce fresh SignedRequests. The orchestrator receives
  this function — never the raw private key.

  ## Example

      {:ok, signer} = Lifecycle.build_signer(agent_id)
      {:ok, signed} = signer.("arbor://fs/read")
  """
  @spec build_signer(String.t()) ::
          {:ok, (binary() -> {:ok, term()} | {:error, term()})} | {:error, term()}
  def build_signer(_agent_id), do: {:error, :raw_signing_key_access_retired}

  @doc "Issue a restartable bootstrap for a non-branch agent consumer."
  @spec issue_signing_authority_bootstrap(String.t(), atom()) ::
          {:ok, Arbor.Contracts.Security.SigningAuthorityBootstrap.t()} | {:error, term()}
  def issue_signing_authority_bootstrap(agent_id, purpose)
      when is_binary(agent_id) and is_atom(purpose) do
    Arbor.Agent.ProfileAuthorityOwner.issue_signing_authority_bootstrap(agent_id, purpose)
  end

  def issue_signing_authority_bootstrap(_agent_id, _purpose),
    do: {:error, :invalid_signing_authority_bootstrap_args}

  @doc false
  @spec transfer_signing_authority_handoff(String.t(), atom(), pid(), map()) ::
          :ok | {:error, term()}
  def transfer_signing_authority_handoff(agent_id, purpose, claimant, context)
      when is_binary(agent_id) and is_atom(purpose) and is_pid(claimant) and is_map(context) do
    Arbor.Agent.ProfileAuthorityOwner.transfer_signing_authority_handoff(
      agent_id,
      purpose,
      claimant,
      context
    )
  end

  def transfer_signing_authority_handoff(_agent_id, _purpose, _claimant, _context),
    do: {:error, :invalid_signing_authority_handoff}

  @doc """
  Restore an agent from a persisted profile.
  """
  @spec restore(String.t()) :: {:ok, Profile.t()} | {:error, :not_found | term()}
  def restore(agent_id) do
    case ProfileStore.load_profile(agent_id) do
      {:ok, profile} ->
        dual_emit_lifecycle(:restored, %{
          agent_id: agent_id,
          version: profile.version
        })

        {:ok, profile}

      {:error, _} = error ->
        error
    end
  end

  @doc """
  Start an agent's execution via a supervised BranchSupervisor.

  Creates a per-agent supervisor (rest_for_one) containing the APIAgent host,
  Executor, and optionally a Session. All sub-processes are supervised — if any
  crashes, dependent processes are restarted too.

  After the supervisor confirms all children are up, registers the agent in
  Agent.Registry with all child PIDs as metadata.

  Requires `:actor_authority`, like `create/2` and `destroy/2`. Start opts are
  validated first (`{:error, :invalid_start_opts}`); then, without an authority,
  the start fails closed with `{:error, :capability_mutation_unauthorized}`
  before anything is activated. The authority is owner-process-bound, so activation
  runs here, in the caller: re-register the identity, ensure the trust profile
  and capabilities, and resume an exact profile's identity. Activation depends
  only on the stored profile, never on start opts, and is idempotent, so
  concurrent callers activate identically.

  The branch start itself is linearized through the runtime-admission intent
  primitive (Phase 4C C3C1a0): no early whereis or direct branch start occurs
  outside that path. Concurrent exact-fingerprint callers join; incompatible
  opts conflict. `:actor_authority` never enters the start fingerprint. The
  admitted worker holds no authority: it only verifies the activated state
  (an active identity, plus an exact profile's exact capabilities) and fails
  closed if it does not match. When an exact profile fails there, this caller
  runs the same fail-closed cleanup as for a failed activation.
  """
  @spec start(String.t(), keyword()) :: {:ok, pid()} | {:error, term()}
  def start(agent_id, opts \\ []) when is_binary(agent_id) and is_list(opts) do
    {authority_opts, start_opts} = Keyword.split(opts, [:actor_authority])

    # Opts first: a start that admission would refuse must not activate anything.
    with :ok <- OrdinaryStart.validate_opts(start_opts),
         {:ok, _actor_authority} <- mutation_authority(authority_opts),
         {:ok, profile} <- ProfileStore.load_profile(agent_id) do
      case prepare_and_activate_authority(profile, authority_opts) do
        {:ok, prepared_profile, _policy_mode} ->
          agent_id
          |> OrdinaryStart.request(start_opts)
          |> settle_start_result(prepared_profile, authority_opts)

        {:error, _} = error ->
          handle_authority_failure(profile, error, authority_opts)
      end
    end
  end

  # The worker cannot clean up an exact profile (it holds no authority), so it
  # hands the failure back tagged; every caller that waited on it runs the
  # (idempotent) cleanup. Admission errors (:conflict, :timeout, ...) are not
  # tagged and never trigger cleanup. Settlement redacts worker reasons to a
  # closed atom set (IntentCore.redact_error_reason/1), so the tag arrives bare
  # and the worker logs the detail.
  defp settle_start_result({:error, tagged}, profile, authority_opts)
       when tagged == @exact_start_cleanup or
              (is_tuple(tagged) and elem(tagged, 0) == @exact_start_cleanup) do
    handle_authority_failure(profile, {:error, :exact_start_failed}, authority_opts)
  end

  defp settle_start_result(result, _profile, _authority_opts), do: result

  # Closed ordinary-start witness keys (atom + string forms for JSON boundary).
  # store_ref / unknown keys are rejected — never silently ignored.
  @ordinary_admission_witness_keys MapSet.new([
                                     :v,
                                     :kind,
                                     :intent_id,
                                     :fingerprint,
                                     "v",
                                     "kind",
                                     "intent_id",
                                     "fingerprint"
                                   ])

  @doc """
  Execute ordinary start effects after TaskStore has bound this caller as worker.

  Fixed internal entry for `OrdinaryStartWorker` only (arity-3, no default).
  Performs no authority mutation: `start/2` activated the profile in the
  calling process, and this only verifies that activation (see
  `start/2`). Before ANY restore, verification, or branch effect, authenticates the
  current process against the fixed production TaskStore's exact bound worker for
  target+intent_id+fingerprint. A map witness alone is not authority — only the
  closed scalar witness contract is accepted for BranchSupervisor registration
  after authentication succeeds. Witness must not carry `store_ref` or unknown keys.
  """
  @spec ordinary_start_effects(String.t(), keyword(), map()) ::
          {:ok, pid()} | {:error, term()}
  def ordinary_start_effects(agent_id, opts, witness)
      when is_binary(agent_id) and is_list(opts) and is_map(witness) do
    authenticate_and_run_ordinary_start_effects(
      agent_id,
      opts,
      witness,
      Arbor.Agent.Orchestration.TaskStore
    )
  end

  # Test-only owned-topology entry: authenticates against an explicit store_ref
  # supplied by OrdinaryStartWorker (launch-time TaskStore state), not from the
  # witness or public Lifecycle.start/2 opts. Absent from dev/prod BEAMs.
  if Mix.env() == :test do
    @doc false
    @spec ordinary_start_effects_for_test_store(
            String.t(),
            keyword(),
            map(),
            atom() | pid() | tuple()
          ) :: {:ok, pid()} | {:error, term()}
    def ordinary_start_effects_for_test_store(agent_id, opts, witness, store_ref)
        when is_binary(agent_id) and is_list(opts) and is_map(witness) and
               (is_atom(store_ref) or is_pid(store_ref) or is_tuple(store_ref)) do
      authenticate_and_run_ordinary_start_effects(agent_id, opts, witness, store_ref)
    end
  end

  defp authenticate_and_run_ordinary_start_effects(agent_id, opts, witness, store_ref) do
    with {:ok, intent_id, fingerprint, branch_witness} <-
           validate_ordinary_admission_witness(witness),
         :ok <-
           Arbor.Agent.Orchestration.TaskStore.authenticate_runtime_admission_worker(
             agent_id,
             intent_id,
             fingerprint,
             name: store_ref
           ) do
      do_ordinary_start_effects(agent_id, opts, branch_witness, store_ref)
    end
  end

  defp validate_ordinary_admission_witness(witness) when is_map(witness) do
    with :ok <- validate_ordinary_admission_witness_keys(witness) do
      intent_id = Map.get(witness, :intent_id) || Map.get(witness, "intent_id")
      fingerprint = Map.get(witness, :fingerprint) || Map.get(witness, "fingerprint")
      kind = Map.get(witness, :kind) || Map.get(witness, "kind")
      v = Map.get(witness, :v) || Map.get(witness, "v")

      cond do
        not is_binary(intent_id) or not is_binary(fingerprint) ->
          {:error, :invalid_ordinary_admission_witness}

        kind not in [:ordinary_start, "ordinary_start"] ->
          {:error, :invalid_ordinary_admission_witness}

        v not in [1, "1"] ->
          {:error, :invalid_ordinary_admission_witness}

        true ->
          # Bounded scalar witness only for BranchSupervisor Registry value.
          branch_witness = %{
            v: 1,
            kind: :ordinary_start,
            intent_id: intent_id,
            fingerprint: fingerprint
          }

          {:ok, intent_id, fingerprint, branch_witness}
      end
    end
  end

  defp validate_ordinary_admission_witness_keys(witness) when is_map(witness) do
    keys = witness |> Map.keys() |> MapSet.new()

    if MapSet.subset?(keys, @ordinary_admission_witness_keys) do
      :ok
    else
      # Rejects :store_ref / "store_ref" and any other unknown keys (closed contract).
      {:error, :invalid_ordinary_admission_witness}
    end
  end

  @doc """
  Execute guarded restore effects after TaskStore has bound this caller as worker.

  Fixed internal entry for `GuardedRestoreWorker` only. Does **not** route through
  `Lifecycle.start/2` or re-run ordinary authority preparation. Success requires
  exact guarded branch witness match; bare/mismatched running branches are not adopted.
  """
  @spec guarded_restore_effects(String.t(), map()) :: {:ok, pid()} | {:error, term()}
  def guarded_restore_effects(agent_id, witness)
      when is_binary(agent_id) and is_map(witness) do
    authenticate_and_run_guarded_restore_effects(
      agent_id,
      witness,
      Arbor.Agent.Orchestration.TaskStore
    )
  end

  if Mix.env() == :test do
    @doc false
    @spec guarded_restore_effects_for_test_store(String.t(), map(), atom() | pid() | tuple()) ::
            {:ok, pid()} | {:error, term()}
    def guarded_restore_effects_for_test_store(agent_id, witness, store_ref)
        when is_binary(agent_id) and is_map(witness) and
               (is_atom(store_ref) or is_pid(store_ref) or is_tuple(store_ref)) do
      authenticate_and_run_guarded_restore_effects(agent_id, witness, store_ref)
    end
  end

  defp authenticate_and_run_guarded_restore_effects(agent_id, witness, store_ref) do
    with {:ok, intent_id, fingerprint, branch_witness} <-
           validate_guarded_restore_witness(witness),
         :ok <-
           Arbor.Agent.Orchestration.TaskStore.authenticate_runtime_admission_worker(
             agent_id,
             intent_id,
             fingerprint,
             name: store_ref
           ) do
      do_guarded_restore_effects(agent_id, branch_witness)
    end
  end

  # Closed exact atom-key schema via shared pure validator (no subset/alias fallback).
  defp validate_guarded_restore_witness(witness) do
    case Arbor.Agent.RuntimeAdmission.AdmissionWitness.admit_guarded(witness) do
      {:ok, branch_witness} ->
        {:ok, branch_witness.intent_id, branch_witness.fingerprint, branch_witness}

      {:error, :invalid_guarded_restore_witness} = err ->
        err
    end
  end

  defp do_guarded_restore_effects(agent_id, branch_witness) do
    # Single atomic observe_admission/1 — never split admission_witness/whereis
    # (TOCTOU: matching branch can die and be replaced by bare/foreign between reads).
    case BranchSupervisor.observe_admission(agent_id) do
      {:running, pid,
       {:ok,
        %{
          kind: :guarded_restore,
          intent_id: intent_id,
          fingerprint: fingerprint,
          operation_id: operation_id,
          token: token
        }}}
      when is_pid(pid) and intent_id == branch_witness.intent_id and
             fingerprint == branch_witness.fingerprint and
             operation_id == branch_witness.operation_id and token == branch_witness.token ->
        ensure_registered(agent_id, pid, [])
        {:ok, pid}

      {:running, _pid, _} ->
        {:error, :witness_mismatch}

      :not_running ->
        case restore(agent_id) do
          {:ok, profile} ->
            # Authority already committed by reconciliation — no prepare/activate.
            do_start(profile, [], branch_witness)

          {:error, _} = error ->
            error
        end
    end
  end

  defp do_ordinary_start_effects(agent_id, opts, branch_witness, store_ref) do
    {opts, temporary_bootstrap} = ensure_worker_mutation_authority(agent_id, opts, store_ref)

    try do
      do_ordinary_start_effects_with_authority(
        agent_id,
        opts,
        branch_witness,
        temporary_bootstrap,
        store_ref
      )
    after
      close_temporary_mutation_bootstrap(temporary_bootstrap)
    end
  end

  # prepare_and_activate runs in the admitted worker, which is not the process
  # that opened a caller-supplied authority. Mutation checks require the caller
  # to own the authority, so the bound worker claims a short-lived slot from
  # the stored agent key and closes it before branch bootstraps are issued.
  defp ensure_worker_mutation_authority(agent_id, opts, store_ref) do
    case mutation_authority(opts) do
      {:ok, _authority} ->
        {opts, nil}

      {:error, :capability_mutation_unauthorized} ->
        claim_worker_mutation_authority(agent_id, opts, store_ref)
    end
  end

  defp claim_worker_mutation_authority(agent_id, opts, store_ref) do
    # Use the slot this start will not keep. start_session: false must not
    # leave a session bootstrap behind; a heartbeat start keeps :session free.
    purpose =
      if session_child_enabled?(Keyword.get(opts, :start_session, true)),
        do: :heartbeat,
        else: :session

    case issue_worker_mutation_bootstrap(agent_id, purpose, store_ref) do
      {:ok, bootstrap} ->
        case Arbor.Security.claim_signing_authority(bootstrap) do
          {:ok, authority} ->
            {Keyword.put(opts, :actor_authority, authority), bootstrap}

          _ ->
            _ = Arbor.Security.close_signing_authority_bootstrap(bootstrap)
            {opts, nil}
        end

      _ ->
        {opts, nil}
    end
  end

  # Production admission always uses the fixed TaskStore, which is what
  # ProfileAuthorityOwner already verifies. Tests bind a private store; the
  # test-only arity checks that same store and is absent from dev/prod BEAMs.
  if Mix.env() == :test do
    defp issue_worker_mutation_bootstrap(agent_id, purpose, store_ref) do
      Arbor.Agent.ProfileAuthorityOwner.issue_runtime_admission_signing_authority_bootstrap(
        agent_id,
        purpose,
        store_ref
      )
    end
  else
    defp issue_worker_mutation_bootstrap(agent_id, purpose, _store_ref) do
      Arbor.Agent.ProfileAuthorityOwner.issue_runtime_admission_signing_authority_bootstrap(
        agent_id,
        purpose
      )
    end
  end

  defp close_temporary_mutation_bootstrap(nil), do: :ok

  defp close_temporary_mutation_bootstrap(bootstrap) do
    _ = Arbor.Security.close_signing_authority_bootstrap(bootstrap)
    :ok
  end

  defp do_ordinary_start_effects_with_authority(
         agent_id,
         opts,
         branch_witness,
         temporary_bootstrap,
         store_ref
       ) do
    case restore(agent_id) do
      {:ok, profile} ->
        case verify_activated_authority(profile) do
          {:ok, prepared_profile, policy_mode} ->
            # Drop the temporary slot before branch bootstraps are issued so a
            # session/heartbeat restart slot is not hidden behind it.
            close_temporary_mutation_bootstrap(temporary_bootstrap)
            result = start_activated_profile(prepared_profile, opts, branch_witness, store_ref)

            case {result, policy_mode} do
              {{:error, reason}, {:exact, _envelope}} ->
                refuse_ordinary_start(agent_id, :exact_start_failed, reason)
                {:error, {@exact_start_cleanup, reason}}

              _ ->
                result
            end

          {:error, reason} = error ->
            refuse_ordinary_start(agent_id, :authority_not_activated, reason)

            if ExactTemplatePolicy.managed_profile?(profile),
              do: {:error, {@exact_start_cleanup, reason}},
              else: error
        end

      {:error, _} = error ->
        error
    end
  end

  defp refuse_ordinary_start(agent_id, kind, reason) do
    Logger.warning("[Lifecycle] ordinary start refused (#{kind}): #{inspect(reason)}",
      agent_id: agent_id
    )
  end

  # Worker side of start/2: the caller activated this profile's authority.
  # Check it without mutating anything, and fail closed on a mismatch. An exact
  # profile must hold exactly its policy's capabilities; legacy grants are
  # additive and best-effort by design, so only the identity is checked there.
  defp verify_activated_authority(%Profile{} = profile) do
    case resolve_activated_exact_policy(profile) do
      {:ok, prepared_profile, envelope} ->
        agent_id = prepared_profile.agent_id
        snapshot = ExactTemplatePolicy.snapshot(envelope)

        with :ok <- verify_identity_active(agent_id),
             {:ok, desired_specs} <- exact_capability_specs(agent_id, snapshot),
             :ok <-
               verify_exact_capabilities(
                 agent_id,
                 desired_specs,
                 ExactTemplatePolicy.digest(envelope)
               ) do
          {:ok, prepared_profile, {:exact, envelope}}
        else
          {:error, reason} -> {:error, {:authority_not_activated, reason}}
        end

      :not_exact ->
        case verify_identity_active(profile.agent_id) do
          :ok -> {:ok, profile, :legacy}
          {:error, reason} -> {:error, {:authority_not_activated, reason}}
        end

      {:error, _} = error ->
        error
    end
  end

  # Like resolve_exact_profile_policy/1, but never migrates (a write): the
  # caller's activation migrated a legacy Pipeline Architect profile already.
  defp resolve_activated_exact_policy(%Profile{} = profile) do
    case ExactTemplatePolicy.from_metadata(profile.metadata || %{}) do
      {:ok, _envelope} ->
        validate_exact_profile_template(profile)

      :not_marked ->
        if ExactTemplatePolicy.migration_candidate?(profile),
          do: {:error, {:authority_not_activated, :exact_policy_not_migrated}},
          else: :not_exact

      {:error, _} = error ->
        error
    end
  end

  defp verify_identity_active(agent_id) do
    case Arbor.Security.identity_status(agent_id) do
      {:ok, :active} -> :ok
      {:ok, status} -> {:error, {:identity_not_active, status}}
      {:error, reason} -> {:error, {:identity_status_failed, reason}}
      other -> {:error, {:unexpected_identity_status, other}}
    end
  end

  defp start_activated_profile(profile, opts, witness, store_ref) do
    agent_id = profile.agent_id

    # Post-admission idempotent observation only (never before TaskStore admit).
    case BranchSupervisor.whereis(agent_id) do
      pid when is_pid(pid) ->
        ensure_registered(agent_id, pid, opts)
        {:ok, pid}

      nil ->
        do_start(profile, opts, witness, store_ref)
    end
  end

  defp do_start(profile, opts, witness, store_ref \\ nil) do
    agent_id = profile.agent_id
    start_session = Keyword.get(opts, :start_session, true)

    # Re-initialize memory + reload persisted goals/intents from Postgres
    init_memory(agent_id, reload_persisted: true)

    session_enabled = session_child_enabled?(start_session)
    heartbeat_enabled = heartbeat_child_enabled?(profile, opts, session_enabled)

    with {:ok, bootstraps} <-
           issue_branch_authority_bootstraps(
             agent_id,
             session_enabled,
             heartbeat_enabled,
             store_ref
           ) do
      # Build child opts for the BranchSupervisor. The private key is scoped to
      # issue_branch_authority_bootstraps/1 and never crosses this boundary.
      host_opts = build_host_opts(agent_id, profile, opts)
      executor_opts = build_closed_executor_opts(agent_id, profile, opts)

      # One authoritative session/heartbeat decision drives both authority
      # bootstrap issuance (above) and branch child opts. start_session: false
      # must suppress Session *and* HeartbeatService even when start_heartbeat
      # is omitted or true — session_opts/heartbeat_opts must both be nil so
      # BranchSupervisor does not start a session-dependent heartbeat without
      # a heartbeat signing-authority restart slot.
      session_opts =
        if session_enabled do
          build_branch_session_opts(agent_id, profile, opts, Map.get(bootstraps, :session))
        else
          nil
        end

      heartbeat_opts =
        if heartbeat_enabled do
          build_heartbeat_opts(
            agent_id,
            profile,
            opts,
            session_opts,
            Map.get(bootstraps, :heartbeat)
          )
        else
          nil
        end

      branch_opts = [
        agent_id: agent_id,
        host_opts: host_opts,
        executor_opts: executor_opts,
        session_opts: session_opts,
        heartbeat_opts: heartbeat_opts,
        authority_bootstraps: bootstraps,
        start_session: session_enabled,
        admission_witness: witness,
        ordinary_admission_witness: witness
      ]

      # Start the branch supervisor under the global DynamicSupervisor
      case start_branch_supervised(agent_id, branch_opts, opts) do
        {:ok, sup_pid} ->
          # Register in Agent.Registry AFTER supervision is confirmed
          register_in_agent_registry(agent_id, sup_pid, profile, opts)
          dual_emit_lifecycle(:started, %{agent_id: agent_id})
          {:ok, sup_pid}

        {:error, {:already_started, sup_pid}} ->
          # Another concurrent start won after this call issued its own restart
          # slots. The running branch owns the winner's slots; close only the
          # losing call's freshly issued slots before returning idempotently.
          close_branch_authority_bootstraps(bootstraps)
          accept_already_started_branch(agent_id, sup_pid, witness)

        {:error, reason} ->
          close_branch_authority_bootstraps(bootstraps)
          {:error, reason}
      end
    end
  end

  # Ordinary: any running branch is acceptable. Guarded: exact witness + PID only.
  # Require one observe_admission result: exact witness AND observed PID equals
  # the supervisor PID returned by start — never return a dead/replaced PID.
  defp accept_already_started_branch(agent_id, sup_pid, %{kind: :guarded_restore} = expected)
       when is_pid(sup_pid) do
    case BranchSupervisor.observe_admission(agent_id) do
      {:running, observed_pid,
       {:ok,
        %{
          kind: :guarded_restore,
          intent_id: intent_id,
          fingerprint: fingerprint,
          operation_id: operation_id,
          token: token
        }}}
      when is_pid(observed_pid) and observed_pid == sup_pid and
             intent_id == expected.intent_id and fingerprint == expected.fingerprint and
             operation_id == expected.operation_id and token == expected.token ->
        {:ok, observed_pid}

      {:running, _other_pid, _} ->
        # Replacement or mismatched witness under same agent key — fail closed.
        {:error, :witness_mismatch}

      :not_running ->
        {:error, :branch_missing_after_witness}

      _ ->
        {:error, :witness_mismatch}
    end
  end

  defp accept_already_started_branch(_agent_id, sup_pid, _witness) when is_pid(sup_pid),
    do: {:ok, sup_pid}

  defp accept_already_started_branch(_agent_id, _sup_pid, _witness),
    do: {:error, :branch_missing_after_witness}

  # Lifecycle is the only production caller that handles a decrypted signing
  # key. It converts that short-lived possession into two independent opaque
  # restart slots before any branch child starts.
  defp issue_branch_authority_bootstraps(_agent_id, false, false, _store_ref), do: {:ok, %{}}

  defp issue_branch_authority_bootstraps(agent_id, session_enabled, heartbeat_enabled, store_ref) do
    with {:ok, session} <-
           issue_optional_authority_bootstrap(agent_id, :session, session_enabled, store_ref) do
      case issue_optional_authority_bootstrap(
             agent_id,
             :heartbeat,
             heartbeat_enabled,
             store_ref
           ) do
        {:ok, heartbeat} ->
          {:ok, compact_bootstraps(%{session: session, heartbeat: heartbeat})}

        {:error, _reason} = error ->
          if session, do: close_branch_authority_bootstraps(%{session: session})
          error
      end
    end
  end

  defp issue_optional_authority_bootstrap(_agent_id, _purpose, false, _store_ref),
    do: {:ok, nil}

  defp issue_optional_authority_bootstrap(agent_id, purpose, true, store_ref),
    do: issue_authority_bootstrap(agent_id, purpose, store_ref)

  defp compact_bootstraps(bootstraps),
    do: Enum.reject(bootstraps, fn {_purpose, bootstrap} -> is_nil(bootstrap) end) |> Map.new()

  defp session_child_enabled?(start_session) do
    start_session and
      Application.get_env(:arbor_agent, :session_execution_mode, :session) in [:session, :graph]
  end

  defp heartbeat_child_enabled?(profile, opts, session_enabled) do
    session_enabled and Keyword.get(opts, :start_heartbeat, true) and
      Map.get(extract_heartbeat_config(profile, opts), :enabled, true)
  end

  # The admitted worker is the only caller allowed to open these slots.
  # Production verifies that worker against the fixed TaskStore. A test store
  # is the same check against the store that authenticated this worker.
  if Mix.env() == :test do
    defp issue_authority_bootstrap(agent_id, purpose, store_ref)
         when is_atom(store_ref) or is_pid(store_ref) do
      Arbor.Agent.ProfileAuthorityOwner.issue_runtime_admission_signing_authority_bootstrap(
        agent_id,
        purpose,
        store_ref
      )
    end
  end

  defp issue_authority_bootstrap(agent_id, purpose, _store_ref) do
    Arbor.Agent.ProfileAuthorityOwner.issue_runtime_admission_signing_authority_bootstrap(
      agent_id,
      purpose
    )
  end

  defp close_branch_authority_bootstraps(bootstraps) do
    Enum.each(bootstraps, fn {_purpose, bootstrap} ->
      _ = Arbor.Security.close_signing_authority_bootstrap(bootstrap)
    end)
  end

  # Start the BranchSupervisor under the appropriate DynamicSupervisor
  # (UserSupervisor for multi-user, global Supervisor otherwise).
  defp start_branch_supervised(agent_id, branch_opts, opts) do
    child_spec = %{
      id: {:branch, agent_id},
      start: {BranchSupervisor, :start_link, [branch_opts]},
      restart: :transient,
      type: :supervisor
    }

    principal_id = extract_principal_id(opts)

    result =
      if principal_id && user_supervisor_available?() do
        try do
          apply(Arbor.Agent.UserSupervisor, :start_child_spec, [principal_id, child_spec])
        rescue
          _ -> :fallback
        catch
          :exit, _ -> :fallback
        end
      else
        :fallback
      end

    case result do
      :fallback -> DynamicSupervisor.start_child(Arbor.Agent.Supervisor, child_spec)
      other -> other
    end
  end

  defp extract_principal_id(opts) do
    Keyword.get(opts, :principal_id) ||
      case Keyword.get(opts, :tenant_context) do
        %{principal_id: pid} when is_binary(pid) -> pid
        _ -> nil
      end
  end

  defp user_supervisor_available? do
    Process.whereis(Arbor.Agent.UserSupervisor) != nil
  end

  # Ensure an already-running agent is in the Registry (idempotent path).
  # Handles the case where supervision survived but Registry entry was lost
  # (e.g., hot code reload cleared ETS, or initial registration failed).
  defp ensure_registered(agent_id, sup_pid, opts) do
    case Arbor.Agent.Registry.lookup(agent_id) do
      {:ok, _} ->
        :ok

      {:error, :not_found} ->
        Logger.info("[Lifecycle] Re-registering already-running agent #{agent_id}")

        case restore(agent_id) do
          {:ok, profile} -> register_in_agent_registry(agent_id, sup_pid, profile, opts)
          _ -> :ok
        end
    end
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  # Register the agent and all its child PIDs in the discovery registry.
  # This happens AFTER supervision is confirmed — no zombie entries.
  defp register_in_agent_registry(agent_id, sup_pid, profile, opts) do
    child_pids = BranchSupervisor.child_pids(agent_id)

    metadata = %{
      host_pid: child_pids.host,
      executor_pid: child_pids.executor,
      session_pid: child_pids.session,
      supervisor_pid: sup_pid,
      display_name: profile.display_name,
      model_config: extract_model_config(profile, opts),
      runtime: resolve_agent_runtime(profile, opts),
      started_at: System.system_time(:millisecond)
    }

    metadata =
      case Map.get(profile.metadata || %{}, :created_by) do
        nil -> metadata
        created_by -> Map.put(metadata, :created_by, created_by)
      end

    Arbor.Agent.Registry.register(agent_id, sup_pid, metadata)
  rescue
    e ->
      Logger.warning(
        "[Lifecycle] Registry registration failed for #{agent_id}: #{Exception.message(e)}"
      )
  catch
    :exit, reason ->
      Logger.warning("[Lifecycle] Registry registration exit for #{agent_id}: #{inspect(reason)}")
  end

  defp extract_model_config(profile, opts) do
    meta = profile.metadata || %{}

    # Reloaded-from-JSON profiles string-key this (it's not a known-atom key).
    Keyword.get(opts, :model_config) ||
      Map.get(meta, :last_model_config) ||
      Map.get(meta, "last_model_config") ||
      %{}
  end

  @doc false
  # Per-agent runtime resolution for the heartbeat + chat paths. Mirrors
  # the resolution order used by `Manager.dispatch_query/4` so the value
  # stored in Agent.Registry metadata matches what the chat-time reader
  # would pick if it had to re-resolve.
  #
  # Order (first non-nil wins):
  #   1. Explicit `opts[:runtime]` from the caller
  #   2. `opts[:model_config][:runtime]` — the bundled-config shape
  #      that Manager.{query_agent,resume_agent} use
  #   3. Persisted `profile.metadata[:last_model_config][:runtime]`
  #      for restored/resumed agents
  #   4. Default `:arbor`
  #
  # Exposed under @doc false so unit tests can pin the resolution chain
  # without spinning up a full BranchSupervisor.
  @spec resolve_agent_runtime(map(), keyword()) :: atom()
  def resolve_agent_runtime(profile, opts) do
    metadata = Map.get(profile, :metadata) || %{}
    template_meta = extract_template_metadata(profile)
    template_runtime = normalize_template_runtime(metadata_value(template_meta, :runtime))

    if exact_template_policy?(template_meta, :runtime_policy) do
      template_runtime || :arbor
    else
      Keyword.get(opts, :runtime) ||
        get_in(opts, [:model_config, :runtime]) ||
        get_in(metadata, [:last_model_config, :runtime]) ||
        get_in(metadata, ["last_model_config", "runtime"]) ||
        template_runtime ||
        :arbor
    end
  end

  @doc false
  @spec resolve_agent_tools(map(), keyword()) :: list() | nil
  def resolve_agent_tools(profile, opts) do
    template_meta = extract_template_metadata(profile)
    template_tools = normalize_template_tools(metadata_value(template_meta, :tools))

    if exact_template_policy?(template_meta, :tool_policy) do
      template_tools || []
    else
      Keyword.get(opts, :tools) || template_tools
    end
  end

  @doc false
  @spec resolve_agent_sandbox_level(map(), keyword()) ::
          Arbor.Contracts.Security.SandboxLevel.t()
  def resolve_agent_sandbox_level(profile, opts) do
    template_meta = extract_template_metadata(profile)
    template_level = extract_template_sandbox_level(profile)

    level =
      if exact_template_policy?(template_meta, :sandbox_policy) do
        template_level || Map.get(profile, :sandbox_level)
      else
        Keyword.get(opts, :sandbox_level) || Map.get(profile, :sandbox_level) || template_level
      end

    Arbor.Contracts.Security.SandboxLevel.coerce(level)
  end

  @doc false
  # Per-agent fallback chain resolution — same pattern as
  # `resolve_agent_runtime/2`. The chain is an ordered list of override
  # maps consumed by `Arbor.AI.Runtime.Dispatch.dispatch/2` when the
  # primary call fails with a fallback-eligible error (Phase 4+ commit
  # c12bf750). Each entry can override :runtime, :provider, and/or
  # :model; omitted fields inherit from the original request/policy.
  #
  # Persisted entries arrive with string keys when loaded from Postgres
  # (`%{"runtime" => "acp"}`); this helper normalizes them to atom keys
  # so Dispatch sees the typed shape regardless of storage origin.
  # String values for known fields (:runtime, :provider) are atomized via
  # `String.to_existing_atom/1` so a malicious / typo'd value can't
  # create arbitrary atoms.
  @spec resolve_fallback_chain(map(), keyword()) :: [map()]
  def resolve_fallback_chain(profile, opts) do
    metadata = Map.get(profile, :metadata) || %{}
    template_meta = extract_template_metadata(profile)

    raw =
      if exact_template_policy?(template_meta, :runtime_policy) do
        metadata_value(template_meta, :fallback_chain) || []
      else
        Keyword.get(opts, :fallback_chain) ||
          get_in(opts, [:model_config, :fallback_chain]) ||
          get_in(metadata, [:last_model_config, :fallback_chain]) ||
          get_in(metadata, ["last_model_config", "fallback_chain"]) ||
          []
      end

    normalize_fallback_chain(raw)
  end

  defp normalize_fallback_chain(chain) when is_list(chain) do
    chain
    |> Enum.map(&normalize_fallback_entry/1)
    |> Enum.reject(&(&1 == %{}))
  end

  defp normalize_fallback_chain(_), do: []

  defp normalize_fallback_entry(entry) when is_map(entry) do
    %{}
    |> maybe_put_atom(entry, :runtime)
    |> maybe_put_atom(entry, :provider)
    |> maybe_put_string(entry, :model)
  end

  defp normalize_fallback_entry(_), do: %{}

  defp maybe_put_atom(acc, source, key) do
    case Map.get(source, key) || Map.get(source, to_string(key)) do
      nil -> acc
      atom when is_atom(atom) -> Map.put(acc, key, atom)
      str when is_binary(str) -> safe_put_atom(acc, key, str)
      _ -> acc
    end
  end

  defp safe_put_atom(acc, key, str) do
    Map.put(acc, key, String.to_existing_atom(str))
  rescue
    ArgumentError -> acc
  end

  defp maybe_put_string(acc, source, key) do
    case Map.get(source, key) || Map.get(source, to_string(key)) do
      nil -> acc
      str when is_binary(str) -> Map.put(acc, key, str)
      _ -> acc
    end
  end

  # Build opts for the APIAgent host child
  defp build_host_opts(agent_id, profile, opts) do
    template_meta = extract_template_metadata(profile)

    [
      id: agent_id,
      display_name: profile.display_name || agent_id,
      model:
        exact_template_value(template_meta, :model) ||
          Keyword.get_lazy(opts, :model, fn -> Arbor.Agent.LLMDefaults.default_model() end),
      provider:
        exact_template_value(template_meta, :provider) ||
          Keyword.get_lazy(opts, :provider, fn -> Arbor.Agent.LLMDefaults.default_provider() end)
    ]
  end

  # Closed Executor keyword for ordinary runtime admission — no open Keyword.merge.
  defp build_closed_executor_opts(agent_id, profile, opts) do
    [
      agent_id: agent_id,
      sandbox_level: resolve_agent_sandbox_level(profile, opts)
    ]
    |> maybe_put_closed(:model, Keyword.get(opts, :model))
    |> maybe_put_closed(:provider, Keyword.get(opts, :provider))
    |> maybe_put_closed(:runtime, Keyword.get(opts, :runtime))
    |> maybe_put_closed(:tools, Keyword.get(opts, :tools))
    |> maybe_put_closed(:tenant_context, Keyword.get(opts, :tenant_context))
    |> maybe_put_closed(:principal_id, Keyword.get(opts, :principal_id))
  end

  defp maybe_put_closed(kw, _key, nil), do: kw
  defp maybe_put_closed(kw, key, value), do: Keyword.put(kw, key, value)

  # Build session opts for the BranchSupervisor (or nil to skip session).
  defp build_branch_session_opts(agent_id, profile, opts, session_bootstrap) do
    mode = Application.get_env(:arbor_agent, :session_execution_mode, :session)

    if mode in [:session, :graph] do
      tools = resolve_agent_tools(profile, opts)

      system_prompt =
        Keyword.get_lazy(opts, :system_prompt, fn ->
          build_session_system_prompt(agent_id, profile, opts)
        end)

      template_meta = extract_template_metadata(profile)

      session_opts =
        opts
        |> Keyword.delete(:signer)
        |> Keyword.delete(:signing_authority)
        |> Keyword.merge(
          tools: tools,
          system_prompt: system_prompt,
          start_heartbeat: Keyword.get(opts, :start_heartbeat, true),
          # Per-agent runtime flows to SessionConfig → state.config →
          # ContextBuilder → "session.llm_runtime" → LlmHandler. Without
          # this, heartbeats default to :arbor even for agents configured
          # with :acp at create/resume time.
          runtime: resolve_agent_runtime(profile, opts),
          # Per-agent fallback chain flows the same path: SessionConfig →
          # state.config → ContextBuilder → "session.llm_fallback_chain"
          # → LlmHandler → policy.fallback_chain on Dispatcher.dispatch.
          # See `Arbor.AI.Runtime.Dispatch`'s fallback eligibility docs.
          fallback_chain: resolve_fallback_chain(profile, opts)
        )

      session_opts = merge_template_opts(session_opts, template_meta, opts)

      # Single shared builder for session init opts
      SessionConfig.build(agent_id, session_opts)
      |> Keyword.put(:signing_authority_bootstrap, session_bootstrap)
    else
      nil
    end
  end

  # Build opts for the HeartbeatService child (optional).
  # Returns nil if heartbeats are disabled or session_opts is nil.
  defp build_heartbeat_opts(_agent_id, _profile, _opts, nil, _heartbeat_bootstrap), do: nil

  defp build_heartbeat_opts(agent_id, profile, opts, session_opts, heartbeat_bootstrap)
       when is_list(session_opts) do
    # Check if heartbeats should start (default: true, same as Session's start_heartbeat)
    start_heartbeat = Keyword.get(opts, :start_heartbeat, true)

    if start_heartbeat do
      # Extract heartbeat config from template if available
      heartbeat_config = extract_heartbeat_config(profile, opts)

      if Map.get(heartbeat_config, :enabled, true) do
        [
          agent_id: agent_id,
          signing_authority_bootstrap: heartbeat_bootstrap,
          heartbeat_config: heartbeat_config,
          defer_first_heartbeat: Keyword.get(opts, :defer_first_heartbeat, false),
          heartbeat_dot: Keyword.get(session_opts, :heartbeat_dot),
          config: Keyword.get(session_opts, :config, %{}),
          tenant_context: Keyword.get(session_opts, :tenant_context)
        ]
      else
        nil
      end
    else
      nil
    end
  end

  defp extract_heartbeat_config(profile, _opts) do
    # Try to get heartbeat config from the template module
    metadata = profile.metadata || %{}
    template_mod = Map.get(metadata, :template_module) || Map.get(metadata, "template_module")

    if template_mod && is_atom(template_mod) &&
         Code.ensure_loaded?(template_mod) &&
         function_exported?(template_mod, :heartbeat, 0) do
      try do
        template_mod.heartbeat()
      rescue
        _ -> %{enabled: true, interval: 60_000, graph: "heartbeat.dot"}
      end
    else
      # Default heartbeat config when template doesn't define one
      %{enabled: true, interval: 60_000, graph: "heartbeat.dot"}
    end
  end

  @doc """
  Stop an agent cleanly.

  If a BranchSupervisor is running, stops the entire supervised tree.
  Falls back to stopping individual processes for backward compatibility.
  """
  @spec stop(String.t()) :: :ok | {:error, term()}
  def stop(agent_id) do
    # Try stopping via BranchSupervisor first (new path)
    case BranchSupervisor.whereis(agent_id) do
      sup_pid when is_pid(sup_pid) ->
        # Unregister from Agent.Registry before stopping
        Arbor.Agent.Registry.unregister(agent_id)

        # Stop the supervisor — this terminates all children (host, executor, session)
        try do
          Supervisor.stop(sup_pid, :normal, 10_000)
        catch
          :exit, _ -> :ok
        end

      nil ->
        # Fallback: stop individual processes (legacy path)
        stop_individual_processes(agent_id)
    end

    dual_emit_lifecycle(:stopped, %{agent_id: agent_id, reason: :normal})
    :ok
  end

  defp stop_individual_processes(agent_id) do
    try do
      SessionManager.stop_session(agent_id)
    catch
      :exit, _ -> :ok
    end

    try do
      case Registry.lookup(Arbor.Agent.ExecutorRegistry, {:host, agent_id}) do
        [{pid, _}] -> GenServer.stop(pid, :normal, 5_000)
        [] -> :ok
      end
    catch
      :exit, _ -> :ok
    end

    Executor.stop(agent_id)
  end

  @doc """
  Get the APIAgent host pid for an agent, if running.
  """
  @spec get_host(String.t()) :: {:ok, pid()} | {:error, :no_host}
  def get_host(agent_id) do
    case Registry.lookup(Arbor.Agent.ExecutorRegistry, {:host, agent_id}) do
      [{pid, _}] -> {:ok, pid}
      [] -> {:error, :no_host}
    end
  end

  @doc """
  List all known agent profiles.
  """
  @spec list_agents() :: [Profile.t()]
  def list_agents do
    ProfileStore.list_profiles()
  end

  @doc """
  Rename an agent's display name.

  Loads the profile from disk, updates only the `display_name` field, and
  persists it back. The cryptographic identity (`agent_id`, public key,
  endorsement, signing key) is unchanged — display name is purely for
  human-readable presentation in dashboards and listings.

  Returns the updated profile.
  """
  @spec rename(String.t(), String.t()) :: {:ok, Profile.t()} | {:error, term()}
  def rename(agent_id, new_display_name)
      when is_binary(agent_id) and is_binary(new_display_name) do
    trimmed = String.trim(new_display_name)

    cond do
      trimmed == "" ->
        {:error, :empty_display_name}

      String.length(trimmed) > 200 ->
        {:error, :display_name_too_long}

      true ->
        with {:ok, profile} <- restore(agent_id),
             updated = %{profile | display_name: trimmed},
             :ok <- persist_profile(updated) do
          dual_emit_lifecycle(:renamed, %{
            agent_id: agent_id,
            display_name: trimmed
          })

          {:ok, updated}
        end
    end
  end

  @doc """
  Delete an agent and all its data.
  """
  @spec destroy(String.t()) :: {:error, :capability_mutation_unauthorized}
  def destroy(_agent_id), do: {:error, :capability_mutation_unauthorized}

  @spec destroy(String.t(), keyword()) :: :ok | {:error, term()}
  def destroy(agent_id, opts) when is_list(opts) do
    with {:ok, _actor_authority} <- mutation_authority(opts) do
      do_destroy(agent_id, opts)
    end
  end

  defp do_destroy(agent_id, opts) do
    # Terminate the whole supervision tree FIRST. stop/1 shuts down the BranchSupervisor and ALL its
    # children — host, executor, session, AND HeartbeatService. Previously destroy only stopped the
    # Executor and left the BranchSupervisor running, so the HeartbeatService kept beating on the
    # identity that deregister_identity (below) then removed → orphaned {:unauthorized,
    # :unknown_identity} heartbeats flooding the orchestrator (2026-07-04 node crash). Ordering is
    # load-bearing: kill the heartbeat BEFORE removing its authority, else it beats identity-less.
    stop(agent_id)

    cleanup_results = [
      cleanup_agent_authority(agent_id, opts),
      safe_cleanup(fn -> Arbor.Memory.cleanup_for_agent(agent_id) end),
      safe_cleanup(fn -> Arbor.Security.deregister_identity(agent_id, opts) end),
      safe_cleanup(fn ->
        ProfileAuthorityOwner.delete_signing_key(agent_id, Keyword.get(opts, :actor_authority))
      end),
      safe_cleanup(fn -> ProfileStore.delete_profile(agent_id) end)
    ]

    errors = Enum.reject(cleanup_results, &(&1 == :ok))

    if errors != [] do
      Logger.error("[Lifecycle] destroy cleanup was incomplete",
        agent_id: agent_id,
        cleanup_errors: inspect(errors)
      )
    end

    dual_emit_lifecycle(:destroyed, %{agent_id: agent_id})
    :ok
  end

  # -- Private helpers --

  # Build a system prompt for Session LLM calls via Arbor.AI runtime bridge.
  # Falls back to template/character-based prompt if Arbor.AI is unavailable.
  defp build_session_system_prompt(agent_id, profile, opts) do
    # Thread the template's prompt toggles (project context = AGENTS.md /
    # CLAUDE.md) so the DOT-session path honours them like the APIAgent path.
    metadata = extract_template_metadata(profile)

    prompt_opts = [
      state: %{id: agent_id},
      model: Keyword.get(opts, :model),
      provider: Keyword.get(opts, :provider),
      project_context: ConfigCore.prompt_toggle(metadata_field(metadata, :project_context)),
      skills: ConfigCore.prompt_toggle(metadata_field(metadata, :skills))
    ]

    Arbor.AI.build_stable_system_prompt(agent_id, prompt_opts)
  rescue
    _ -> fallback_system_prompt(profile)
  catch
    :exit, _ -> fallback_system_prompt(profile)
  end

  defp fallback_system_prompt(profile) do
    name = profile.display_name || profile.character.name || "Agent"
    desc = profile.character.description || ""
    "You are #{name}. #{desc}"
  end

  # Extract metadata from the template module (if available).
  # Template metadata may include :context_management, :model, :provider.
  defp metadata_field(metadata, key) when is_map(metadata),
    do: Map.get(metadata, key) || Map.get(metadata, to_string(key))

  defp metadata_field(_metadata, _key), do: nil

  defp extract_template_metadata(profile) do
    case exact_policy_snapshot(profile) do
      {:ok, snapshot} ->
        snapshot
        |> ExactTemplatePolicy.template_metadata()
        |> atomize_known_template_metadata()

      {:error, _reason} ->
        fail_closed_exact_metadata()

      :not_marked ->
        load_template_metadata(Map.get(profile, :template))
    end
  end

  defp extract_template_sandbox_level(profile) do
    case exact_policy_snapshot(profile) do
      {:ok, snapshot} -> ExactTemplatePolicy.sandbox_level(snapshot)
      {:error, _reason} -> :strict
      :not_marked -> load_template_sandbox_level(Map.get(profile, :template))
    end
  end

  defp exact_policy_snapshot(profile) do
    case ExactTemplatePolicy.from_metadata(Map.get(profile, :metadata) || %{}) do
      {:ok, envelope} -> {:ok, ExactTemplatePolicy.snapshot(envelope)}
      :not_marked -> :not_marked
      {:error, _} = error -> error
    end
  end

  defp fail_closed_exact_metadata do
    %{
      capability_policy: :exact,
      runtime_policy: :exact,
      runtime: :arbor,
      sandbox_policy: :exact,
      tool_policy: :exact,
      tools: [],
      trust_preset_policy: :exact
    }
  end

  defp load_template_metadata(nil), do: %{}

  defp load_template_metadata(name) when is_binary(name) do
    case TemplateStore.get(name) do
      {:ok, data} -> atomize_known_template_metadata(data["metadata"] || %{})
      {:error, _} -> %{}
    end
  end

  defp load_template_metadata(module) when is_atom(module) do
    if Code.ensure_loaded?(module) and function_exported?(module, :metadata, 0) do
      try do
        module.metadata()
      rescue
        _ -> %{}
      end
    else
      %{}
    end
  end

  defp atomize_known_template_metadata(metadata) do
    Map.new(metadata, fn
      {key, value} when is_binary(key) ->
        case Arbor.Common.SafeAtom.to_existing(key) do
          {:ok, atom} -> {atom, value}
          {:error, _} -> {key, value}
        end

      pair ->
        pair
    end)
  end

  defp load_template_sandbox_level(name) when is_binary(name) do
    case TemplateStore.get(name) do
      {:ok, data} -> data["sandbox_level"]
      {:error, _} -> nil
    end
  end

  defp load_template_sandbox_level(_template), do: nil

  defp exact_template_policy?(metadata, key) do
    metadata_value(metadata, key) in [:exact, "exact"]
  end

  defp metadata_value(metadata, key) when is_map(metadata) do
    Map.get(metadata, key) || Map.get(metadata, Atom.to_string(key))
  end

  defp template_metadata_from_opts(opts) do
    case Keyword.get(opts, :template_data) do
      data when is_map(data) -> Map.get(data, "metadata") || Map.get(data, :metadata) || %{}
      _ -> %{}
    end
  end

  defp normalize_template_runtime(runtime) when runtime in [:arbor, "arbor"], do: :arbor
  defp normalize_template_runtime(runtime) when runtime in [:acp, "acp"], do: :acp
  defp normalize_template_runtime(_runtime), do: nil

  defp normalize_template_tools(tools) when is_list(tools) do
    if Enum.all?(tools, &is_binary/1), do: tools, else: nil
  end

  defp normalize_template_tools(_tools), do: nil

  # Merge template-derived options into session opts. Exact policy values are
  # persisted authority, so they intentionally override caller-provided values.
  defp merge_template_opts(session_opts, template_meta, caller_opts) do
    template_keys = [
      {:context_management, :context_management},
      {:model, :model},
      {:provider, :provider}
    ]

    exact_runtime? = exact_template_policy?(template_meta, :runtime_policy)

    Enum.reduce(template_keys, session_opts, fn {meta_key, opt_key}, acc ->
      case metadata_value(template_meta, meta_key) do
        nil ->
          acc

        value ->
          cond do
            exact_runtime? -> Keyword.put(acc, opt_key, value)
            not Keyword.has_key?(caller_opts, opt_key) -> Keyword.put_new(acc, opt_key, value)
            true -> acc
          end
      end
    end)
  end

  defp exact_template_value(template_meta, key) do
    if exact_template_policy?(template_meta, :runtime_policy) do
      metadata_value(template_meta, key)
    end
  end

  defp resolve_template(opts) do
    case Keyword.get(opts, :template) do
      nil ->
        case Keyword.fetch(opts, :character) do
          {:ok, %Character{} = char} ->
            {:ok, char, opts}

          :error ->
            {:error, :missing_character_or_template}
        end

      template_name when is_binary(template_name) ->
        case TemplateStore.resolve(template_name) do
          {:ok, data} ->
            kw = TemplateStore.to_keyword(data)
            character = kw[:character]

            opts =
              opts
              |> Keyword.put_new(:initial_goals, kw[:initial_goals])
              |> put_template_capabilities(data, kw[:required_capabilities])
              |> put_template_trust_preset(data, kw[:trust_preset])
              |> put_template_sandbox_level(data, kw[:sandbox_level])
              |> Keyword.put(:template, template_name)
              |> Keyword.put(:template_data, data)
              |> put_template_source(data)

            with {:ok, opts} <- put_exact_template_policy(opts, template_name, data) do
              {:ok, character, opts}
            end

          {:error, _} = error ->
            error
        end

      template_mod when is_atom(template_mod) ->
        # Try TemplateStore first (file-backed), fall back to direct module call
        name = TemplateStore.module_to_name(template_mod)

        case TemplateStore.resolve(template_mod) do
          {:ok, data} ->
            kw = TemplateStore.to_keyword(data)
            character = kw[:character]

            opts =
              opts
              |> Keyword.put_new(:initial_goals, kw[:initial_goals])
              |> put_template_capabilities(data, kw[:required_capabilities])
              |> put_template_trust_preset(data, kw[:trust_preset])
              |> put_template_sandbox_level(data, kw[:sandbox_level])
              |> Keyword.put(:template, name)
              |> Keyword.put(:template_data, data)
              |> Keyword.put_new(:template_module, template_mod)
              |> put_template_source(data)

            with {:ok, opts} <- put_exact_template_policy(opts, name, data) do
              {:ok, character, opts}
            end

          {:error, :not_found} ->
            # Direct module fallback for backward compatibility
            if Code.ensure_loaded?(template_mod) and
                 function_exported?(template_mod, :character, 0) do
              character = template_mod.character()

              opts =
                opts
                |> Keyword.put_new(:initial_goals, template_mod.initial_goals())
                |> Keyword.put_new(:capabilities, template_mod.required_capabilities())
                |> Keyword.put(:template, name)
                |> Keyword.put_new(:template_module, template_mod)

              {:ok, character, opts}
            else
              {:error, :not_found}
            end
        end
    end
  end

  defp put_exact_template_policy(opts, template_name, data) do
    if ExactTemplatePolicy.exact?(data) do
      with {:ok, repo_root} <- exact_repo_root_for_capabilities() do
        case ExactTemplatePolicy.build(template_name, data, repo_root: repo_root) do
          {:ok, envelope} -> {:ok, Keyword.put(opts, :exact_template_policy, envelope)}
          :not_exact -> {:ok, opts}
          {:error, _} = error -> error
        end
      end
    else
      {:ok, opts}
    end
  end

  defp put_template_sandbox_level(opts, data, sandbox_level) do
    metadata = data["metadata"] || %{}

    if exact_template_policy?(metadata, :sandbox_policy) do
      Keyword.put(
        opts,
        :sandbox_level,
        Arbor.Contracts.Security.SandboxLevel.coerce(sandbox_level)
      )
    else
      Keyword.put_new(opts, :sandbox_level, sandbox_level)
    end
  end

  defp put_template_capabilities(opts, data, capabilities) do
    metadata = data["metadata"] || %{}

    if exact_template_policy?(metadata, :capability_policy) do
      Keyword.put(opts, :capabilities, capabilities)
    else
      Keyword.put_new(opts, :capabilities, capabilities)
    end
  end

  defp put_template_trust_preset(opts, data, trust_preset) do
    metadata = data["metadata"] || %{}

    if exact_template_policy?(metadata, :trust_preset_policy) do
      Keyword.put(opts, :trust_preset, trust_preset)
    else
      Keyword.put_new(opts, :trust_preset, trust_preset)
    end
  end

  # Carry template provenance (set by TemplateStore.resolve/1) through opts so
  # build_profile_metadata/1 can persist it onto profile.metadata.
  defp put_template_source(opts, %{"template_source" => %{} = source}) do
    Keyword.put(opts, :template_source, source)
  end

  defp put_template_source(opts, _data), do: opts

  defp generate_identity(display_name) do
    Arbor.Security.generate_identity(name: display_name)
  end

  defp register_identity(identity, actor_authority) do
    Arbor.Security.register_identity(identity, actor_authority)
  end

  defp endorse_identity(identity, actor_authority) do
    Arbor.Security.endorse_agent(identity, actor_authority)
  end

  # Persist the identity's signing and X25519 private keys atomically through
  # the fixed profile authority owner. Channel crypto must never regenerate a
  # disconnected keychain after Lifecycle drops its local Identity struct.
  defp persist_signing_key(agent_id, identity, actor_authority) do
    case {identity.private_key, identity.encryption_private_key} do
      {signing, encryption} when is_binary(signing) and is_binary(encryption) ->
        case ProfileAuthorityOwner.store_signing_identity(identity, actor_authority) do
          :ok ->
            :ok

          {:error, reason} ->
            Logger.warning("Failed to persist identity keypair: #{inspect(reason)}",
              agent_id: agent_id
            )

            {:error, {:signing_key_persistence_failed, reason}}
        end

      _ ->
        Logger.warning("Identity keypair is incomplete for agent #{agent_id}")
        {:error, :signing_key_missing}
    end
  end

  # Owner-scoped chat: the human who created this agent may chat with it
  # (`arbor://chat/agent/<agent_id>`), gating the Gateway chat API at attach. The
  # cap is scoped to THIS agent, so it's multi-user-safe (you chat with your own
  # agents, not everyone's). Best-effort — never fails agent creation; an
  # auto/system-spawned agent with no creator principal gets no chat grant.
  defp grant_owner_chat_capability(agent_id, opts, actor_authority) do
    case extract_principal_id(opts) do
      creator when is_binary(creator) ->
        case Arbor.Security.grant(
               principal: creator,
               resource: "arbor://chat/agent/#{agent_id}",
               actor_authority: actor_authority
             ) do
          {:ok, _} ->
            :ok

          {:error, reason} ->
            Logger.warning(
              "[Lifecycle] owner chat grant failed for #{agent_id}: #{inspect(reason)}"
            )

            :ok
        end

      _ ->
        :ok
    end
  rescue
    e ->
      Logger.warning("[Lifecycle] owner chat grant raised: #{Exception.message(e)}")
      :ok
  catch
    :exit, _ -> :ok
  end

  # Owner disclosure: the agent may mint the one-turn disclosure capability
  # (`Arbor.Security.issue_disclosure_capability/1`) that lets its creator's own
  # authenticated chat turn reach an external provider route. Without it, the
  # Session cannot mint that capability and every such turn is refused before
  # the LLM call (`:turn_preparation_refused`, found 2026-11-13 on a fresh
  # install). The right is narrow on purpose: `arbor://security/disclose/
  # <agent_id>/<creator>` admits only that disclosure grant, never the general
  # `arbor://security/grant/<agent_id>`. Best-effort, like the owner chat grant.
  defp grant_owner_disclosure_right(agent_id, creator, actor_authority)
       when is_binary(creator) do
    with {:ok, resource} <- Arbor.Security.disclosure_issue_right_uri(agent_id, creator),
         {:ok, _} <-
           Arbor.Security.grant(
             principal: agent_id,
             resource: resource,
             actor_authority: actor_authority
           ) do
      :ok
    else
      {:error, reason} ->
        Logger.warning(
          "[Lifecycle] owner disclosure grant failed for #{agent_id}: #{inspect(reason)}"
        )

        :ok
    end
  rescue
    e ->
      Logger.warning("[Lifecycle] owner disclosure grant raised: #{Exception.message(e)}")
      :ok
  catch
    :exit, _ -> :ok
  end

  defp grant_owner_disclosure_right(_agent_id, _creator, _actor_authority), do: :ok

  # Self-scoped memory: an agent owns its own memory. `Arbor.Memory`'s facade
  # gates every operation on `arbor://memory/<op>/<agent_id>`, which is the
  # boundary between reading MY memory and reading ANOTHER agent's — so it has
  # to stay scoped. But the action-layer URIs templates declare
  # (`arbor://memory/recall`, `.../write`) are a DIFFERENT, coarser gate: an
  # agent could clear the action gate, run Memory.Recall, and then be denied by
  # the facade gate inside it. That is how a fresh agent ended up unable to
  # search its own memory while `memory_reflect` worked
  # (`{:unauthorized, :unauthorized}`, found 2026-08-25 on the onboarding path).
  #
  # Grant the self-scoped baseline at creation so owning your own memory is not
  # something each template has to remember to opt into. Best-effort, and
  # suppressed under an exact template policy, where declared authority is the
  # whole contract.
  @self_memory_operations ~w[read write search]

  defp grant_self_memory_capabilities(agent_id, actor_authority) do
    Enum.each(@self_memory_operations, fn operation ->
      resource = "arbor://memory/#{operation}/#{agent_id}"

      case Arbor.Security.grant(
             principal: agent_id,
             resource: resource,
             actor_authority: actor_authority
           ) do
        {:ok, _} ->
          :ok

        {:error, reason} ->
          Logger.warning(
            "[Lifecycle] self memory grant failed for #{agent_id} (#{resource}): #{inspect(reason)}"
          )
      end
    end)

    :ok
  rescue
    e ->
      Logger.warning("[Lifecycle] self memory grant raised: #{Exception.message(e)}")
      :ok
  catch
    :exit, _ -> :ok
  end

  defp grant_initial_capabilities(agent_id, opts, actor_authority) do
    case Keyword.get(opts, :exact_template_policy) do
      %{} = envelope ->
        reconcile_exact_capabilities(agent_id, envelope, actor_authority)

      _other ->
        grant_capabilities(
          agent_id,
          opts[:capabilities] || [],
          template_metadata_from_opts(opts),
          actor_authority
        )
    end
  end

  defp reconcile_exact_authority_after_trust(agent_id, opts, actor_authority) do
    case Keyword.get(opts, :exact_template_policy) do
      %{} = envelope -> reconcile_exact_capabilities(agent_id, envelope, actor_authority)
      _ -> :ok
    end
  end

  defp grant_capabilities(_agent_id, [], _template_metadata, _actor_authority), do: :ok

  defp grant_capabilities(agent_id, capabilities, template_metadata, actor_authority) do
    # Check which capabilities the agent already has to avoid duplicates
    existing_uris =
      case Arbor.Security.list_capabilities(agent_id) do
        {:ok, caps} -> MapSet.new(caps, & &1.resource_uri)
        _ -> MapSet.new()
      end

    {results, _existing_uris} =
      Enum.reduce(capabilities, {[], existing_uris}, fn cap, {results, existing_uris} ->
        # Self-scoped (`/self/`) URIs resolve to the agent's id, and constraint
        # keys are atomized — so a template can declare a constrained self-cap
        # (e.g. `code/write/self/sandbox/*` with `rate_limit: 10`) and it grants
        # identically to how the trust system grants the baseline.
        resources =
          (cap[:resource] || cap["resource"])
          |> resolve_self_uri(agent_id)
          |> expand_runtime_capability_uris(template_metadata)

        constraints = normalize_capability_constraints(cap[:constraints] || cap["constraints"])

        Enum.reduce(resources, {results, existing_uris}, fn resource, {results, existing_uris} ->
          cond do
            is_nil(resource) ->
              {[:skipped | results], existing_uris}

            MapSet.member?(existing_uris, resource) ->
              {[:skipped | results], existing_uris}

            true ->
              case Arbor.Security.grant(
                     principal: agent_id,
                     resource: resource,
                     constraints: constraints,
                     actor_authority: actor_authority
                   ) do
                {:ok, _cap} ->
                  {[:ok | results], MapSet.put(existing_uris, resource)}

                {:error, reason} ->
                  Logger.warning("Failed to grant capability #{resource}: #{inspect(reason)}",
                    agent_id: agent_id
                  )

                  {[{:error, reason} | results], existing_uris}
              end
          end
        end)
      end)

    granted = Enum.count(results, &(&1 == :ok))
    skipped = Enum.count(results, &(&1 == :skipped))

    if granted > 0 do
      Logger.info("Granted #{granted} capabilities (#{skipped} already existed)",
        agent_id: agent_id
      )
    end

    :ok
  end

  defp reconcile_exact_capabilities(agent_id, envelope, actor_authority) do
    snapshot = ExactTemplatePolicy.snapshot(envelope)
    digest = ExactTemplatePolicy.digest(envelope)

    with {:ok, desired_specs} <- exact_capability_specs(agent_id, snapshot),
         {:ok, current_caps} <- Arbor.Security.list_capabilities(agent_id),
         {:ok, retained_keys} <-
           revoke_stale_exact_capabilities(
             current_caps,
             desired_specs,
             digest,
             actor_authority
           ),
         :ok <-
           grant_missing_exact_capabilities(
             agent_id,
             desired_specs,
             retained_keys,
             digest,
             actor_authority
           ),
         :ok <- verify_exact_capabilities(agent_id, desired_specs, digest) do
      :ok
    else
      {:error, reason} -> {:error, {:exact_capability_reconcile_failed, reason}}
      other -> {:error, {:exact_capability_reconcile_failed, {:unexpected_result, other}}}
    end
  end

  defp exact_capability_specs(agent_id, snapshot) do
    specs =
      snapshot
      |> ExactTemplatePolicy.capabilities()
      |> Enum.map(fn capability ->
        resource = capability["resource"] |> resolve_self_uri(agent_id)
        constraints = normalize_capability_constraints(capability["constraints"])

        %{resource: resource, constraints: constraints}
      end)
      |> Enum.uniq_by(&exact_capability_key/1)

    if Enum.all?(specs, &(is_binary(&1.resource) and &1.resource != "")) do
      {:ok, specs}
    else
      {:error, :invalid_desired_capability}
    end
  end

  defp revoke_stale_exact_capabilities(
         current_caps,
         desired_specs,
         digest,
         actor_authority
       ) do
    desired_by_key = Map.new(desired_specs, &{exact_capability_key(&1), &1})

    {retained, stale} =
      Enum.reduce(current_caps, {MapSet.new(), []}, fn cap, {retained, stale} ->
        key = exact_capability_key(cap)
        desired = Map.get(desired_by_key, key)

        if desired && not MapSet.member?(retained, key) &&
             exact_capability_matches?(cap, desired, digest) do
          {MapSet.put(retained, key), stale}
        else
          {retained, [cap | stale]}
        end
      end)

    case revoke_capabilities(stale, actor_authority) do
      :ok -> {:ok, retained}
      {:error, _} = error -> error
    end
  end

  defp grant_missing_exact_capabilities(
         agent_id,
         desired_specs,
         retained_keys,
         digest,
         actor_authority
       ) do
    desired_specs
    |> Enum.reject(&MapSet.member?(retained_keys, exact_capability_key(&1)))
    |> Enum.reduce_while(:ok, fn spec, :ok ->
      case Arbor.Security.grant(
             principal: agent_id,
             resource: spec.resource,
             constraints: spec.constraints,
             metadata: %{
               source: :exact_template_policy,
               template_digest: digest
             },
             actor_authority: actor_authority
           ) do
        {:ok, _capability} -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, {:grant_failed, spec.resource, reason}}}
      end
    end)
  end

  defp verify_exact_capabilities(agent_id, desired_specs, digest) do
    with {:ok, caps} <- Arbor.Security.list_capabilities(agent_id) do
      desired_by_key = Map.new(desired_specs, &{exact_capability_key(&1), &1})

      valid? =
        length(caps) == length(desired_specs) and
          Enum.all?(caps, fn cap ->
            case Map.get(desired_by_key, exact_capability_key(cap)) do
              nil -> false
              desired -> exact_capability_matches?(cap, desired, digest)
            end
          end)

      if valid?, do: :ok, else: {:error, :post_reconcile_verification_failed}
    end
  end

  defp exact_capability_matches?(cap, desired, digest) do
    cap.resource_uri == desired.resource and
      cap.constraints == desired.constraints and
      is_nil(cap.expires_at) and
      is_nil(cap.not_before) and
      is_nil(cap.parent_capability_id) and
      is_nil(cap.max_uses) and
      is_nil(cap.session_id) and
      is_nil(cap.task_id) and
      is_nil(cap.principal_scope) and
      exact_capability_metadata?(cap.metadata, digest)
  end

  defp exact_capability_metadata?(metadata, digest) when is_map(metadata) do
    source = Map.get(metadata, :source) || Map.get(metadata, "source")
    stored_digest = Map.get(metadata, :template_digest) || Map.get(metadata, "template_digest")

    source in [:exact_template_policy, "exact_template_policy"] and stored_digest == digest
  end

  defp exact_capability_metadata?(_metadata, _digest), do: false

  defp exact_capability_key(%{resource: resource, constraints: constraints}),
    do: {resource, constraints}

  defp exact_capability_key(%{resource_uri: resource, constraints: constraints}),
    do: {resource, constraints}

  defp revoke_capabilities(capabilities, actor_authority) do
    Enum.reduce_while(capabilities, :ok, fn cap, :ok ->
      case Arbor.Security.revoke(cap.id, actor_authority: actor_authority) do
        :ok -> {:cont, :ok}
        {:error, :not_found} -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, {:revoke_failed, cap.id, reason}}}
      end
    end)
  end

  # Expand self-scoped capability URIs to the agent's id. Mirrors the trust
  # system's `resolve_uri/2` so template-declared `/self/` caps grant to the same
  # concrete resource the baseline grant would.
  defp resolve_self_uri(nil, _agent_id), do: nil

  defp resolve_self_uri(uri, agent_id) when is_binary(uri) do
    uri
    |> String.replace("/self/", "/#{agent_id}/")
    |> String.replace(~r"/self$", "/#{agent_id}")
  end

  defp expand_runtime_capability_uris(nil, _template_metadata), do: []

  # Template authors declare the coarse orchestrator execution gate. Runtime
  # middleware checks per-node resources under that gate. Exact templates get
  # only the built-in Session turn node resources; other templates retain the
  # historical subtree expansion needed by arbitrary pipelines.
  defp expand_runtime_capability_uris("arbor://orchestrator/execute", template_metadata) do
    if exact_template_policy?(template_metadata, :capability_policy) do
      @session_turn_capability_uris
    else
      ["arbor://orchestrator/execute/**"]
    end
  end

  # Repo file tools need two resources: the bare action URI for tool exposure /
  # signing, and an absolute repo-root path scope for FileGuard. Preserve
  # explicit `/**` grants as literal broad capability wildcards; `repo` is the
  # least-privilege template shorthand.
  defp expand_runtime_capability_uris(uri, _template_metadata)
       when uri in ["arbor://fs/read", "arbor://fs/read/repo"],
       do: repo_scoped_fs_uris(:read)

  defp expand_runtime_capability_uris(uri, _template_metadata)
       when uri in ["arbor://fs/list", "arbor://fs/list/repo"],
       do: repo_scoped_fs_uris(:list)

  defp expand_runtime_capability_uris(uri, _template_metadata)
       when uri in ["arbor://fs/write", "arbor://fs/write/repo"],
       do: repo_scoped_fs_uris(:write)

  defp expand_runtime_capability_uris(uri, _template_metadata), do: [uri]

  defp repo_scoped_fs_uris(operation) when operation in [:read, :list, :write] do
    op = Atom.to_string(operation)

    repo_root =
      repo_root_for_capabilities()
      |> String.trim_leading("/")

    ["arbor://fs/#{op}", "arbor://fs/#{op}/#{repo_root}/**"]
  end

  defp repo_root_for_capabilities do
    cwd = File.cwd!() |> Path.expand()

    root =
      cwd
      |> ancestor_paths()
      |> Enum.find(&umbrella_root?/1)

    (root || cwd)
    |> String.trim_trailing("/")
  end

  defp exact_repo_root_for_capabilities do
    root = repo_root_for_capabilities()

    case SafePath.resolve_real(root) do
      {:ok, real_root} ->
        if umbrella_root?(real_root) do
          {:ok, String.trim_trailing(real_root, "/")}
        else
          {:error, {:exact_template_policy, {:repo_root_unavailable, root}}}
        end

      _ ->
        {:error, {:exact_template_policy, {:repo_root_unavailable, root}}}
    end
  end

  defp umbrella_root?(path) do
    File.exists?(Path.join(path, "mix.exs")) and File.dir?(Path.join(path, "apps"))
  end

  defp ancestor_paths(path), do: ancestor_paths(path, [])

  defp ancestor_paths(path, acc) do
    parent = Path.dirname(path)

    if parent == path do
      Enum.reverse([path | acc])
    else
      ancestor_paths(parent, [path | acc])
    end
  end

  # Atomize the known capability constraint keys (`rate_limit`,
  # `requires_approval`) so constraints declared as strings in template
  # frontmatter enforce identically to atom-keyed constraints. Unknown keys are
  # dropped rather than passed through as un-enforceable string keys.
  defp normalize_capability_constraints(nil), do: %{}

  defp normalize_capability_constraints(constraints) when is_map(constraints) do
    Enum.reduce(constraints, %{}, fn
      {k, v}, acc when k in [:rate_limit, :requires_approval] -> Map.put(acc, k, v)
      {"rate_limit", v}, acc -> Map.put(acc, :rate_limit, v)
      {"requires_approval", v}, acc -> Map.put(acc, :requires_approval, v)
      _other, acc -> acc
    end)
  end

  # Grant workspace-scoped fs capabilities when tenant_context provides a workspace root.
  # This ensures agents can access their user's workspace directory.
  defp grant_workspace_capabilities(agent_id, opts, actor_authority) do
    if exact_template_policy?(template_metadata_from_opts(opts), :capability_policy) do
      :ok
    else
      do_grant_workspace_capabilities(agent_id, opts, actor_authority)
    end
  end

  defp do_grant_workspace_capabilities(agent_id, opts, actor_authority) do
    tenant_context = Keyword.get(opts, :tenant_context)

    workspace_root =
      if tenant_context do
        Arbor.Contracts.TenantContext.effective_workspace_root(tenant_context)
      end

    if workspace_root do
      principal_id =
        Arbor.Contracts.TenantContext.principal_id(tenant_context)

      for op <- workspace_fs_operations(opts) do
        # `/**` so the workspace grant covers files WITHIN the workspace root,
        # not just the root URI itself. Required as of the C8 fix (concrete
        # URIs no longer implicitly grant their subtree).
        resource = "arbor://fs/#{op}/#{String.trim_leading(workspace_root, "/")}/**"

        case Arbor.Security.grant(
               principal: agent_id,
               resource: resource,
               principal_scope: principal_id,
               actor_authority: actor_authority
             ) do
          {:ok, _cap} ->
            :ok

          {:error, reason} ->
            Logger.warning(
              "Failed to grant workspace capability #{resource}: #{inspect(reason)}",
              agent_id: agent_id
            )
        end
      end

      :ok
    else
      :ok
    end
  end

  defp workspace_fs_operations(opts) do
    declared_ops =
      (opts[:capabilities] || [])
      |> Enum.flat_map(&capability_fs_operations/1)
      |> MapSet.new()

    if MapSet.size(declared_ops) == 0 do
      [:read, :write, :list]
    else
      Enum.filter([:read, :write, :list], &MapSet.member?(declared_ops, &1))
    end
  end

  defp capability_fs_operations(capability) when is_map(capability) do
    case capability[:resource] || capability["resource"] do
      "arbor://fs/**" -> [:read, :write, :list]
      "arbor://fs/read" <> _ -> [:read]
      "arbor://fs/write" <> _ -> [:write]
      "arbor://fs/list" <> _ -> [:list]
      _ -> []
    end
  end

  defp capability_fs_operations(_capability), do: []

  # Delegate capabilities from a parent (human or agent) to the newly created agent.
  # Non-fatal: logs warnings on failure, always returns :ok for backwards compat.
  defp maybe_delegate_from_parent(agent_id, opts, actor_authority) do
    if Keyword.has_key?(opts, :exact_template_policy) do
      :ok
    else
      do_maybe_delegate_from_parent(agent_id, opts, actor_authority)
    end
  end

  defp do_maybe_delegate_from_parent(agent_id, opts, actor_authority) do
    delegator_id = Keyword.get(opts, :delegator_id)

    if delegator_id do
      resources =
        (opts[:capabilities] || [])
        |> Enum.map(fn cap -> cap[:resource] || cap["resource"] end)
        |> Enum.reject(&is_nil/1)

      case Arbor.Security.delegate_to_agent(delegator_id, agent_id,
             actor_authority: actor_authority,
             resources: resources
           ) do
        {:ok, caps} ->
          Logger.info(
            "[Lifecycle] Delegated #{length(caps)} capabilities from #{delegator_id} to #{agent_id}"
          )

          :ok

        {:error, _} = error ->
          error
      end
    else
      :ok
    end
  end

  defp mutation_authority(opts) when is_list(opts) do
    case Keyword.fetch(opts, :actor_authority) do
      {:ok, authority} when not is_nil(authority) -> {:ok, authority}
      _ -> {:error, :capability_mutation_unauthorized}
    end
  end

  defp mutation_authority(_opts), do: {:error, :capability_mutation_unauthorized}

  defp init_memory(agent_id, opts) do
    if Process.whereis(Arbor.Memory.Registry) do
      Arbor.Memory.init_for_agent(agent_id, opts)
    else
      {:ok, :memory_not_available}
    end
  rescue
    e ->
      Logger.warning("Memory init failed for #{agent_id}: #{Exception.message(e)}")
      {:ok, :memory_init_failed}
  catch
    :exit, reason ->
      Logger.warning("Memory init exit for #{agent_id}: #{inspect(reason)}")
      {:ok, :memory_init_failed}
  end

  defp set_initial_goals(_agent_id, []), do: :ok

  defp set_initial_goals(agent_id, goals) do
    # Fetch existing goals to avoid duplicates on restart/re-create
    existing_descriptions =
      agent_id
      |> Arbor.Memory.GoalStore.get_active_goals()
      |> Enum.map(& &1.description)
      |> MapSet.new()

    Enum.each(goals, fn goal_map ->
      description = goal_map[:description] || goal_map["description"] || "Unnamed goal"

      unless MapSet.member?(existing_descriptions, description) do
        type = goal_map[:type] || goal_map["type"] || :achieve

        # Goal types now arrive as strings from data-first template `.md` files
        # (the per-persona modules that used to supply atom literals were removed
        # in the template migration). Convert safely: a string that isn't an
        # existing atom must NOT crash (and must not mint atoms — DoS risk), so
        # fall back to the contract default `:achieve`.
        type_atom =
          case type do
            t when is_atom(t) ->
              t

            t when is_binary(t) ->
              case Arbor.Common.SafeAtom.to_existing(t) do
                {:ok, atom} -> atom
                {:error, _} -> :achieve
              end
          end

        goal = Goal.new(description, type: type_atom)
        Arbor.Memory.add_goal(agent_id, goal)
      end
    end)

    :ok
  end

  @doc """
  Seed template identity data (values, traits, knowledge, thoughts) into memory.

  Idempotent — skips if SelfKnowledge already has values seeded.
  Called automatically during `create/2`, but can also be called manually
  to backfill existing agents created before template seeding was added.
  """
  @spec seed_template_identity(String.t(), Character.t(), keyword()) :: :ok
  def seed_template_identity(agent_id, character, opts) do
    template_mod = Keyword.get(opts, :template_module)
    template_data = Keyword.get(opts, :template_data)

    # Knowledge graph is ETS-only (transient) — always re-seed on startup
    seed_knowledge_graph(agent_id, character)

    # Identity data (values, traits, thoughts) is durably persisted —
    # only seed once (skip if SelfKnowledge already has values)
    sk = Arbor.Memory.get_self_knowledge(agent_id)

    unless sk && sk.values != [] do
      seed_durable_identity(agent_id, character, template_mod, template_data)
    end

    :ok
  rescue
    e ->
      Logger.warning("[Lifecycle] seed_template_identity failed: #{Exception.message(e)}")
      :ok
  catch
    :exit, reason ->
      Logger.warning("[Lifecycle] seed_template_identity exit: #{inspect(reason)}")
      :ok
  end

  defp seed_knowledge_graph(agent_id, character) do
    for item <- character.knowledge || [] do
      content = item[:content] || item["content"] || to_string(item)
      category = item[:category] || item["category"] || "general"

      Arbor.Memory.add_knowledge(agent_id, %{
        type: :fact,
        content: content,
        relevance: 0.8,
        metadata: %{category: category, source: :template}
      })
    end
  end

  defp seed_durable_identity(agent_id, character, template_mod, template_data) do
    # Seed values — prefer template data, then module callback, then character
    values =
      cond do
        template_data && is_list(template_data["values"]) ->
          template_data["values"]

        template_mod && Code.ensure_loaded?(template_mod) &&
            function_exported?(template_mod, :values, 0) ->
          template_mod.values()

        true ->
          character.values || []
      end

    for value <- values do
      Arbor.Memory.add_insight(agent_id, to_string(value), :value, confidence: 0.8)
    end

    # Seed personality traits from character
    for trait <- character.traits || [] do
      name = trait[:name] || trait["name"] || to_string(trait)
      intensity = trait[:intensity] || trait["intensity"] || 0.7
      Arbor.Memory.add_insight(agent_id, name, :trait, confidence: intensity)
    end

    # Seed initial thoughts — prefer template data, then module callback
    thoughts =
      cond do
        template_data && is_list(template_data["initial_thoughts"]) ->
          template_data["initial_thoughts"]

        template_mod && Code.ensure_loaded?(template_mod) &&
            function_exported?(template_mod, :initial_thoughts, 0) ->
          template_mod.initial_thoughts()

        true ->
          []
      end

    for thought <- thoughts do
      Arbor.Memory.record_thinking(agent_id, thought)
    end

    # Final sync persist to ensure the complete state reaches Postgres.
    # Each add_insight above fires persist_async, which races — the last
    # Task to finish wins. This sync write guarantees the full ETS state
    # (with all values + traits) is what ends up in Postgres.
    flush_self_knowledge(agent_id)
  end

  defp flush_self_knowledge(agent_id) do
    sk = Arbor.Memory.get_self_knowledge(agent_id)

    if sk do
      Arbor.Memory.MemoryStore.persist(
        "self_knowledge",
        agent_id,
        Arbor.Memory.SelfKnowledge.serialize(sk)
      )
    end
  end

  defp build_profile(
         agent_id,
         display_name,
         identity,
         endorsement,
         keychain_ref,
         character,
         opts
       ) do
    # Store template as string name (not module atom)
    template =
      case Keyword.get(opts, :template) do
        mod when is_atom(mod) and not is_nil(mod) -> TemplateStore.module_to_name(mod)
        other -> other
      end

    %Profile{
      agent_id: agent_id,
      display_name: display_name,
      character: character,
      sandbox_level:
        Arbor.Contracts.Security.SandboxLevel.coerce(Keyword.get(opts, :sandbox_level)),
      template: template,
      initial_goals: Keyword.get(opts, :initial_goals, []),
      initial_capabilities: Keyword.get(opts, :capabilities, []),
      identity: %{
        agent_id: identity.agent_id,
        public_key: Base.encode16(identity.public_key, case: :lower),
        encryption_public_key: Base.encode16(identity.encryption_public_key, case: :lower),
        endorsement: endorsement
      },
      keychain_ref: keychain_ref,
      metadata: build_profile_metadata(opts),
      created_at: DateTime.utc_now(),
      version: 1
    }
  end

  defp build_profile_metadata(opts) do
    base =
      opts
      |> Keyword.get(:metadata, %{})
      |> maybe_put_template_source(Keyword.get(opts, :template_source))
      |> maybe_put_model_config(Keyword.get(opts, :model_config))
      |> maybe_put_exact_template_policy(Keyword.get(opts, :exact_template_policy))

    # Inject created_by from tenant_context if present
    case Keyword.get(opts, :tenant_context) do
      nil ->
        base

      ctx ->
        principal_id = Arbor.Contracts.TenantContext.principal_id(ctx)

        if principal_id, do: Map.put(base, :created_by, principal_id), else: base
    end
  end

  # Record where the agent's template came from (user/shipped/legacy_json/module
  # + abs path). Stored string-keyed so it round-trips through JSON profile
  # persistence unchanged.
  # Persist the model_config the agent was created with as `:last_model_config`,
  # so the model is recoverable for display (mix arbor.agent summary/list/status)
  # and for re-registration on a later start. (JSON round-trip string-keys it on
  # reload; readers use Arbor.Agent.model_id_from_metadata/1, which is tolerant.)
  defp maybe_put_model_config(metadata, %{} = mc) when map_size(mc) > 0,
    do: Map.put(metadata, :last_model_config, mc)

  defp maybe_put_model_config(metadata, _), do: metadata

  defp maybe_put_template_source(metadata, %{} = source) when map_size(source) > 0 do
    Map.put(metadata, "template_source", source)
  end

  defp maybe_put_template_source(metadata, _), do: metadata

  defp maybe_put_exact_template_policy(metadata, %{} = envelope) do
    ExactTemplatePolicy.put_metadata(metadata, envelope)
  end

  defp maybe_put_exact_template_policy(metadata, _envelope), do: metadata

  defp prepare_and_activate_authority(%Profile{} = profile, opts) do
    with {:ok, actor_authority} <- mutation_authority(opts) do
      do_prepare_and_activate_authority(profile, actor_authority)
    end
  end

  defp do_prepare_and_activate_authority(%Profile{} = profile, actor_authority) do
    case resolve_exact_profile_policy(profile) do
      {:ok, prepared_profile, envelope} ->
        snapshot = ExactTemplatePolicy.snapshot(envelope)

        with :ok <- ProfileAuthorityOwner.activation_failure_ready?(),
             :ok <- register_profile_identity(prepared_profile, :strict, actor_authority),
             :ok <- ensure_exact_trust_profile(prepared_profile.agent_id, snapshot),
             :ok <-
               reconcile_exact_capabilities(
                 prepared_profile.agent_id,
                 envelope,
                 actor_authority
               ),
             :ok <- ensure_exact_identity_active(prepared_profile.agent_id, actor_authority) do
          {:ok, prepared_profile, {:exact, envelope}}
        end

      :not_exact ->
        with :ok <- ensure_identity_and_capabilities(profile, actor_authority) do
          {:ok, profile, :legacy}
        end

      {:error, _} = error ->
        error
    end
  end

  defp resolve_exact_profile_policy(%Profile{} = profile) do
    metadata = profile.metadata || %{}

    case ExactTemplatePolicy.from_metadata(metadata) do
      {:ok, _envelope} ->
        validate_exact_profile_template(profile)

      :not_marked ->
        if ExactTemplatePolicy.migration_candidate?(profile) do
          migrate_pipeline_architect_policy(profile)
        else
          :not_exact
        end

      {:error, _} = error ->
        error
    end
  end

  defp validate_exact_profile_template(%Profile{template: template} = profile)
       when is_binary(template) do
    with {:ok, stored} <- ExactTemplatePolicy.from_metadata(profile.metadata || %{}),
         repo_root = stored |> ExactTemplatePolicy.snapshot() |> ExactTemplatePolicy.repo_root(),
         :ok <- validate_exact_repo_root(repo_root),
         {:ok, data} <- reload_exact_template(template),
         {:ok, envelope} <-
           ExactTemplatePolicy.validate(template, profile.metadata || %{}, data,
             repo_root: repo_root
           ) do
      {:ok, profile, envelope}
    end
  end

  defp validate_exact_profile_template(_profile) do
    {:error, {:exact_template_policy, :template_reference_missing_or_invalid}}
  end

  defp migrate_pipeline_architect_policy(%Profile{template: template} = profile) do
    with {:ok, data} <- reload_exact_template(template),
         {:ok, repo_root} <- exact_repo_root_for_capabilities(),
         {:ok, envelope} <-
           require_exact_policy(ExactTemplatePolicy.build(template, data, repo_root: repo_root)),
         snapshot = ExactTemplatePolicy.snapshot(envelope),
         migrated = %{
           profile
           | metadata: ExactTemplatePolicy.put_metadata(profile.metadata || %{}, envelope),
             initial_capabilities: ExactTemplatePolicy.capabilities(snapshot),
             sandbox_level: ExactTemplatePolicy.sandbox_level(snapshot)
         },
         :ok <- persist_profile(migrated) do
      Logger.info("[Lifecycle] migrated Pipeline Architect exact policy snapshot",
        agent_id: profile.agent_id,
        template_digest: ExactTemplatePolicy.digest(envelope)
      )

      {:ok, migrated, envelope}
    else
      {:error, reason} -> {:error, {:exact_policy_migration_failed, reason}}
      other -> {:error, {:exact_policy_migration_failed, {:unexpected_result, other}}}
    end
  end

  defp reload_exact_template(template) do
    case TemplateStore.reload(template) do
      {:ok, data} -> {:ok, data}
      {:error, reason} -> {:error, {:exact_template_unavailable, reason}}
    end
  rescue
    error -> {:error, {:exact_template_unreadable, Exception.message(error)}}
  catch
    :exit, reason -> {:error, {:exact_template_unreadable, {:exit, reason}}}
    kind, reason -> {:error, {:exact_template_unreadable, {kind, reason}}}
  end

  defp require_exact_policy({:ok, envelope}), do: {:ok, envelope}

  defp require_exact_policy(:not_exact),
    do: {:error, {:exact_template_policy, :template_exact_metadata_missing}}

  defp require_exact_policy({:error, _} = error), do: error

  defp validate_exact_repo_root(nil), do: :ok

  defp validate_exact_repo_root(repo_root) when is_binary(repo_root) do
    case SafePath.resolve_real(repo_root) do
      {:ok, ^repo_root} ->
        if Path.type(repo_root) == :absolute and umbrella_root?(repo_root),
          do: :ok,
          else: {:error, {:exact_template_policy, {:repo_root_unavailable, repo_root}}}

      _ ->
        {:error, {:exact_template_policy, {:repo_root_unavailable, repo_root}}}
    end
  end

  defp validate_exact_repo_root(repo_root),
    do: {:error, {:exact_template_policy, {:repo_root_invalid, repo_root}}}

  defp ensure_exact_trust_profile(agent_id, snapshot) do
    %{baseline: baseline, rules: rules} =
      snapshot
      |> ExactTemplatePolicy.trust_preset()
      |> normalize_trust_preset()

    case Arbor.Trust.ensure_trust_profile(agent_id,
           baseline: baseline,
           rules: rules,
           recover_deleted: true
         ) do
      {:ok, _profile} -> :ok
      {:error, reason} -> {:error, {:exact_trust_profile_failed, reason}}
    end
  end

  # Re-register identity and capabilities on resume.
  # ETS-based stores lose state on restart, so we re-grant from the profile.
  defp ensure_identity_and_capabilities(%Profile{} = profile, actor_authority) do
    agent_id = profile.agent_id

    _result = register_profile_identity(profile, :best_effort, actor_authority)

    # Re-grant capabilities from template or stored list
    # Filter out retired plural action grants; action execution now authorizes
    # against facade/resource URIs or singular arbor://action/* URIs.
    capabilities =
      resolve_capabilities_for_regrant(profile)
      |> Enum.reject(fn cap ->
        resource = cap[:resource] || cap["resource"] || ""
        String.starts_with?(resource, "arbor://actions/execute/")
      end)

    grant_capabilities(
      agent_id,
      capabilities,
      extract_template_metadata(profile),
      actor_authority
    )
  end

  defp register_profile_identity(%Profile{} = profile, mode, actor_authority) do
    agent_id = profile.agent_id

    # Re-register identity from stored public key
    case profile.identity do
      %{public_key: pub_hex} = stored_identity when is_binary(pub_hex) ->
        with {:ok, pub_key} <- Base.decode16(pub_hex, case: :mixed),
             {:ok, encryption_public_key} <-
               decode_profile_encryption_public_key(stored_identity) do
          identity = %Arbor.Contracts.Security.Identity{
            agent_id: agent_id,
            public_key: pub_key,
            encryption_public_key: encryption_public_key,
            name: profile.display_name,
            status: :active,
            created_at: profile.created_at || DateTime.utc_now()
          }

          # An already-active identity with the same keys is not a mutation.
          # A missing, revoked, or different key still requires an authorized
          # registration and keeps the caller's failure mode.
          if active_identity_matches?(agent_id, pub_key, encryption_public_key) do
            :ok
          else
            register_decoded_profile_identity(identity, mode, actor_authority)
          end
        else
          _ ->
            identity_registration_failure(mode, agent_id, :invalid_public_key)
        end

      _ ->
        identity_registration_failure(mode, agent_id, :identity_metadata_missing)
    end
  end

  defp register_decoded_profile_identity(identity, mode, actor_authority) do
    agent_id = identity.agent_id

    registration_result =
      with {:ok, possession_proof} <-
             ProfileAuthorityOwner.build_stored_identity_registration_proof(
               identity,
               actor_authority
             ) do
        Arbor.Security.register_stored_identity(
          identity,
          actor_authority,
          possession_proof
        )
      end

    case registration_result do
      :ok ->
        :ok

      {:error, :already_registered} ->
        :ok

      {:error, {:already_registered, _agent_id}} ->
        :ok

      {:error, reason} ->
        identity_registration_failure(mode, agent_id, reason)
    end
  end

  defp active_identity_matches?(agent_id, pub_key, encryption_public_key) do
    Arbor.Security.lookup_public_key(agent_id) == {:ok, pub_key} and
      encryption_key_matches?(agent_id, encryption_public_key) and
      Arbor.Security.identity_status(agent_id) == {:ok, :active}
  end

  defp encryption_key_matches?(_agent_id, nil), do: true

  defp encryption_key_matches?(agent_id, encryption_public_key) do
    Arbor.Security.lookup_encryption_key(agent_id) == {:ok, encryption_public_key}
  end

  defp identity_registration_failure(:strict, _agent_id, reason),
    do: {:error, {:identity_registration_failed, reason}}

  defp identity_registration_failure(:best_effort, agent_id, reason) do
    Logger.warning("Failed to re-register identity: #{inspect(reason)}", agent_id: agent_id)
    :ok
  end

  defp decode_profile_encryption_public_key(identity) when is_map(identity) do
    case Map.get(identity, :encryption_public_key) || Map.get(identity, "encryption_public_key") do
      value when is_binary(value) -> Base.decode16(value, case: :mixed)
      nil -> {:ok, nil}
      _ -> :error
    end
  end

  defp ensure_exact_identity_active(agent_id, actor_authority) do
    case Arbor.Security.identity_status(agent_id) do
      {:ok, :active} ->
        :ok

      {:ok, :suspended} ->
        Arbor.Security.resume_identity(agent_id, actor_authority: actor_authority)

      {:ok, status} ->
        {:error, {:identity_not_activatable, status}}

      {:error, reason} ->
        {:error, {:identity_status_failed, reason}}

      other ->
        {:error, {:unexpected_identity_status, other}}
    end
  end

  defp resolve_capabilities_for_regrant(%Profile{} = profile) do
    # Prefer template's current capabilities (may have been updated)
    case profile.template do
      nil ->
        profile.initial_capabilities || []

      name when is_binary(name) ->
        case TemplateStore.get(name) do
          {:ok, data} -> data["required_capabilities"] || profile.initial_capabilities || []
          {:error, _} -> profile.initial_capabilities || []
        end

      template_mod when is_atom(template_mod) ->
        if Code.ensure_loaded?(template_mod) and
             function_exported?(template_mod, :required_capabilities, 0) do
          template_mod.required_capabilities()
        else
          profile.initial_capabilities || []
        end
    end
  end

  defp persist_profile(%Profile{} = profile) do
    ProfileStore.store_profile(profile)
  end

  defp handle_authority_failure(
         %Profile{} = profile,
         {:error, reason} = error,
         opts,
         store_ref \\ nil
       ) do
    if ExactTemplatePolicy.managed_profile?(profile) do
      _ = stop(profile.agent_id)

      results = [
        suspend_exact_identity(profile.agent_id, opts, store_ref),
        cleanup_agent_authority(profile.agent_id, opts, store_ref)
      ]

      case Enum.reject(results, &(&1 == :ok)) do
        [] ->
          error

        cleanup_errors ->
          {:error, {:exact_authority_activation_failed, reason, cleanup_errors}}
      end
    else
      error
    end
  end

  defp suspend_exact_identity(agent_id, opts, store_ref) do
    case Arbor.Security.identity_status(agent_id) do
      {:ok, :active} ->
        case safe_cleanup(fn ->
               Arbor.Security.suspend_identity(agent_id,
                 reason: :exact_policy_activation_failed,
                 actor_authority: Keyword.get(opts, :actor_authority)
               )
             end) do
          :ok -> :ok
          {:error, _reason} = error -> suspend_admitted_identity(agent_id, store_ref, error)
        end

      {:ok, :suspended} ->
        :ok

      {:ok, :revoked} ->
        :ok

      {:error, :not_found} ->
        :ok

      {:error, reason} ->
        {:error, {:identity_status_failed, reason}}

      other ->
        {:error, {:unexpected_identity_status, other}}
    end
  rescue
    error -> {:error, {:identity_suspension_exception, Exception.message(error)}}
  catch
    :exit, reason -> {:error, {:identity_suspension_exit, reason}}
    kind, reason -> {:error, {:identity_suspension_failure, kind, reason}}
  end

  defp rollback_failed_creation(agent_id, opts) do
    cleanup_results = [
      cleanup_agent_authority(agent_id, opts),
      safe_cleanup(fn -> Arbor.Security.deregister_identity(agent_id, opts) end),
      maybe_delete_signing_key(agent_id, opts),
      safe_cleanup(fn -> ProfileStore.delete_profile(agent_id) end),
      safe_cleanup(fn -> Arbor.Memory.cleanup_for_agent(agent_id) end)
    ]

    errors = Enum.reject(cleanup_results, &(&1 == :ok))

    if errors != [] do
      Logger.error("[Lifecycle] failed creation cleanup was incomplete",
        agent_id: agent_id,
        cleanup_errors: inspect(errors)
      )
    end

    :ok
  end

  defp maybe_delete_signing_key(agent_id, opts) do
    case Keyword.get(opts, :actor_authority) do
      nil ->
        :ok

      actor_authority ->
        safe_cleanup(fn ->
          ProfileAuthorityOwner.delete_signing_key(agent_id, actor_authority)
        end)
    end
  end

  defp suspend_admitted_identity(_agent_id, nil, error), do: error

  defp suspend_admitted_identity(agent_id, store_ref, _error) do
    case Arbor.Agent.ProfileAuthorityOwner.suspend_admitted_identity(
           agent_id,
           :exact_policy_activation_failed,
           store_ref
         ) do
      :ok -> :ok
      {:error, reason} -> {:error, {:identity_suspension_failed, reason}}
    end
  end

  defp cleanup_agent_authority(agent_id, opts, store_ref \\ nil) do
    results = [
      revoke_all_agent_capabilities(agent_id, opts, store_ref),
      safe_cleanup(fn -> Arbor.Trust.delete_trust_profile(agent_id) end)
    ]

    case Enum.reject(results, &(&1 == :ok)) do
      [] -> :ok
      errors -> {:error, errors}
    end
  end

  defp revoke_all_agent_capabilities(agent_id, opts, store_ref) do
    with {:ok, actor_authority} <- mutation_authority(opts) do
      case Arbor.Security.revoke_all(agent_id, actor_authority: actor_authority) do
        {:ok, _count} -> :ok
        {:error, :not_found} -> :ok
        {:error, reason} -> revoke_admitted_capabilities(agent_id, store_ref, reason)
        other -> {:error, {:unexpected_capability_revoke_result, other}}
      end
    end
  rescue
    error -> {:error, {:capability_cleanup_exception, Exception.message(error)}}
  catch
    :exit, reason -> {:error, {:capability_cleanup_exit, reason}}
    kind, reason -> {:error, {:capability_cleanup_failure, kind, reason}}
  end

  defp revoke_admitted_capabilities(_agent_id, nil, reason),
    do: {:error, {:capability_revoke_failed, reason}}

  defp revoke_admitted_capabilities(agent_id, store_ref, _reason) do
    case Arbor.Agent.ProfileAuthorityOwner.revoke_admitted_capabilities(agent_id, store_ref) do
      :ok -> :ok
      {:ok, _count} -> :ok
      {:error, reason} -> {:error, {:capability_revoke_failed, reason}}
    end
  end

  defp safe_cleanup(cleanup) when is_function(cleanup, 0) do
    case cleanup.() do
      :ok -> :ok
      {:ok, _value} -> :ok
      {:error, :not_found} -> :ok
      {:error, _} = error -> error
      other -> {:error, {:unexpected_cleanup_result, other}}
    end
  rescue
    error -> {:error, {:cleanup_exception, Exception.message(error)}}
  catch
    :exit, reason -> {:error, {:cleanup_exit, reason}}
    kind, reason -> {:error, {:cleanup_failure, kind, reason}}
  end

  # Create a trust profile and apply any template preset. A declared preset is a
  # security invariant: creation must fail if the trust subsystem cannot store it.
  # Templates without a preset retain the historical best-effort behavior.
  defp ensure_trust_profile(agent_id, opts) do
    preset_required? = not is_nil(resolve_trust_preset(opts))

    result =
      try do
        do_ensure_trust_profile(agent_id, opts)
      rescue
        error -> {:error, {:exception, Exception.message(error)}}
      catch
        :exit, reason -> {:error, {:exit, reason}}
        kind, reason -> {:error, {kind, reason}}
      end

    case result do
      :ok ->
        :ok

      {:error, reason} when preset_required? ->
        Logger.error(
          "[Lifecycle] required template trust preset could not be stored for #{agent_id}: " <>
            inspect(reason)
        )

        {:error, reason}

      {:error, reason} ->
        Logger.warning(
          "[Lifecycle] trust profile setup failed for #{agent_id}; no template preset was " <>
            "declared: #{inspect(reason)}"
        )

        :ok
    end
  end

  defp do_ensure_trust_profile(agent_id, opts) do
    case resolve_trust_preset(opts) do
      nil ->
        case Arbor.Trust.ensure_trust_profile(agent_id) do
          {:ok, _profile} -> :ok
          {:error, _} = error -> error
          other -> {:error, {:unexpected_trust_setup_result, other}}
        end

      %{} = preset ->
        baseline = Map.get(preset, :baseline, :block)
        rules = Map.get(preset, :rules, %{})

        case Arbor.Trust.ensure_trust_profile(agent_id, baseline: baseline, rules: rules) do
          {:ok, %{baseline: ^baseline, rules: ^rules}} ->
            :ok

          {:ok, profile} ->
            {:error, {:trust_preset_mismatch, profile}}

          {:error, reason} ->
            {:error, {:trust_preset_store_failed, reason}}

          other ->
            {:error, {:unexpected_trust_preset_store_result, other}}
        end
    end
  end

  # Resolve a normalized `%{baseline: atom, rules: %{uri => atom}}` preset, or nil.
  # Data-first frontmatter wins over the legacy module callback.
  defp resolve_trust_preset(opts) do
    frontmatter = Keyword.get(opts, :trust_preset)
    mod = Keyword.get(opts, :template_module)

    cond do
      is_map(frontmatter) and map_size(frontmatter) > 0 ->
        normalize_trust_preset(frontmatter)

      mod && Code.ensure_loaded?(mod) && function_exported?(mod, :trust_preset, 0) ->
        mod.trust_preset()

      true ->
        nil
    end
  end

  # Normalize a frontmatter trust_preset (string keys/values from YAML) →
  # `%{baseline: atom, rules: %{uri => atom}}`. Unknown modes default to :block
  # (deny) — fail-closed, since a mis-typed preset must not silently widen trust.
  defp normalize_trust_preset(%{} = preset) do
    baseline = preset |> Map.get("baseline", "block") |> parse_trust_mode()

    rules =
      (preset["rules"] || %{})
      |> Enum.into(%{}, fn {uri, mode} ->
        {normalize_trust_rule_uri(to_string(uri)), parse_trust_mode(mode)}
      end)

    %{baseline: baseline, rules: rules}
  end

  # Trust rules match by URI PREFIX, not glob — a trailing /** is a dead literal that
  # silently never fires (Arbor.Contracts.Security.TrustRule). Warn loudly + canonicalize
  # to the bare prefix so a template's glob rule works instead of vanishing to baseline.
  defp normalize_trust_rule_uri(uri) do
    if Arbor.Contracts.Security.TrustRule.glob?(uri) do
      Logger.warning(
        "[Lifecycle] trust_preset rule #{inspect(uri)} contains a glob (/** or /*); trust rules " <>
          "match by PREFIX not glob, so the glob form never fires. Canonicalizing to the bare " <>
          "prefix — fix the template to use the bare URI."
      )

      Arbor.Contracts.Security.TrustRule.canonicalize(uri)
    else
      uri
    end
  end

  defp parse_trust_mode(mode) when is_atom(mode), do: mode
  defp parse_trust_mode("block"), do: :block
  defp parse_trust_mode("ask"), do: :ask
  defp parse_trust_mode("allow"), do: :allow
  defp parse_trust_mode("auto"), do: :auto
  defp parse_trust_mode(_), do: :block

  defp emit_created_signal(%Profile{} = profile) do
    dual_emit_lifecycle(:created, %{
      agent_id: profile.agent_id,
      name: profile.character.name,
      template: profile.template
    })
  end

  # Emit durable lifecycle signal via centralized Signals.durable_emit/4.
  # This handles: signal bus emit + EventLog ETS write + async Postgres write.
  @lifecycle_stream_id "agent:lifecycle"

  defp dual_emit_lifecycle(event_type, data) do
    Arbor.Signals.durable_emit(:agent, event_type, data, stream_id: @lifecycle_stream_id)
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end
end
