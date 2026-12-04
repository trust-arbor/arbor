defmodule Arbor.Trust do
  @moduledoc """
  Public API facade for the Arbor Trust system.

  This module implements the `Arbor.Contracts.API.Trust` behaviour,
  providing a unified entry point for all trust operations:

  - **Trust Profiles** - Create and manage agent trust profiles
  - **Trust Events** - Record trust-affecting events
  - **Trust Freezing** - Freeze/unfreeze trust progression
  - **Trust Policy** - Resolve effective modes from baseline + rules

  Authorization runs on the granular `baseline` + `rules` + capability checks.
  There is no trust-tier band.

  ## Quick Start

      # Start the trust system (usually via Application supervisor)
      {:ok, _} = Arbor.Trust.start_link()

      # Create a trust profile for an agent
      {:ok, profile} = Arbor.Trust.create_trust_profile("agent_001")

      # Record trust events
      :ok = Arbor.Trust.record_trust_event("agent_001", :action_success, %{action: "sort"})

      # Freeze trust on security incident
      :ok = Arbor.Trust.freeze_trust("agent_001", :security_violation)

  ## Architecture

  This facade delegates to specialized modules:
  - `Arbor.Trust.Manager` - Trust profiles and lifecycle
  - `Arbor.Trust.Store` - In-memory trust profile storage
  - `Arbor.Trust.EventStore` - Process-local event cache with optional append logging
  - `Arbor.Trust.Config` - Configuration and capability baseline
  """

  use Boundary,
    top_level?: true,
    deps: [
      Arbor.Contracts.Security,
      Arbor.Contracts.API.Trust,
      Arbor.Contracts.Security.CapabilityProfile,
      Arbor.Contracts.Security.TrustRule,
      Arbor.Contracts.Trust,
      {Mix, :compile},
      Arbor.Contracts,
      Arbor.Security,
      Arbor.Common.SafeAtom,
      Arbor.Common.Pagination.Cursor,
      Arbor.Persistence.Event,
      Jason,
      Logger,
      Phoenix.PubSub
    ],
    exports: [
      Authority,
      CapabilityGrantOwner,
      Config,
      Contracts.ApprovalEvidenceProvider,
      Contracts.EventLog,
      Contracts.Observation,
      Contracts.ProfileBuffer,
      Contracts.ProfileSync,
      Contracts.RuntimeHost,
      Manager,
      Policy,
      Store,
      Supervisor
    ]

  @behaviour Arbor.Contracts.API.Trust

  alias Arbor.Contracts.Security.CapabilityUri
  alias Arbor.Contracts.Security.TrustRule

  alias Arbor.Trust.{
    ApprovalGuard,
    Authority,
    CapabilityEnforcementMatrix,
    CapabilityGrantOwner,
    CapabilityGrantRequest,
    Config,
    ConfirmationTracker,
    Manager,
    PolicyEnforcer,
    ProfileExitAudit,
    Store
  }

  # ===========================================================================
  # Lifecycle
  # ===========================================================================

  @doc """
  Start the trust system supervisor.

  This is typically called by the application supervisor, but can be called
  directly for testing or manual startup.

  ## Options

  - `:circuit_breaker_enabled` - Enable circuit breaker (default: true)
  - `:decay_enabled` - Enable automatic trust decay (default: true)
  - `:event_store_enabled` - Enable Manager recording to EventStore (default: true;
    the cache process starts either way)
  """
  @impl true
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    with {:ok, profile} <- lifecycle_start_profile(),
         {:ok, host} <- ensure_policy_host(profile) do
      case profile do
        :activation_only ->
          {:ok, host}

        :full ->
          Arbor.Trust.Supervisor.start_link(opts)
      end
    end
  end

  if Mix.env() == :test do
    @type runtime_fixture_error ::
            {:application_start_failed, term()}
            | :application_supervisor_unavailable
            | {:child_start_failed, module(), term()}
            | {:child_ownership_mismatch, module()}

    @doc false
    @spec restore_runtime_fixture() :: :ok | {:error, runtime_fixture_error()}
    def restore_runtime_fixture do
      with {:ok, _started} <- ensure_runtime_fixture_application(),
           {:ok, application_supervisor} <- runtime_fixture_application_supervisor(),
           {:ok, trust_supervisor} <-
             ensure_runtime_fixture_child(
               application_supervisor,
               {Arbor.Trust.Supervisor, enabled: false},
               Arbor.Trust.Supervisor
             ),
           {:ok, _store} <-
             ensure_runtime_fixture_child(
               trust_supervisor,
               {Arbor.Trust.Store, []},
               Arbor.Trust.Store
             ),
           {:ok, _manager} <-
             ensure_runtime_fixture_child(
               trust_supervisor,
               {Arbor.Trust.Manager, circuit_breaker: false, decay: false, event_store: false},
               Arbor.Trust.Manager
             ),
           {:ok, _grant_owner} <-
             ensure_runtime_fixture_child(
               trust_supervisor,
               {Arbor.Trust.CapabilityGrantOwner, []},
               Arbor.Trust.CapabilityGrantOwner
             ) do
        :ok
      end
    end

    defp ensure_runtime_fixture_application do
      case Application.ensure_all_started(:arbor_trust) do
        {:ok, started} -> {:ok, started}
        {:error, reason} -> {:error, {:application_start_failed, reason}}
      end
    end

    defp runtime_fixture_application_supervisor do
      case Process.whereis(Arbor.Trust.ApplicationSupervisor) do
        supervisor when is_pid(supervisor) -> {:ok, supervisor}
        nil -> {:error, :application_supervisor_unavailable}
      end
    end

    defp ensure_runtime_fixture_child(supervisor, child, child_id) do
      spec = Supervisor.child_spec(child, id: child_id)

      result =
        case Supervisor.start_child(supervisor, spec) do
          {:error, :already_present} -> Supervisor.restart_child(supervisor, child_id)
          other -> other
        end

      case result do
        {:ok, _pid} -> verify_runtime_fixture_child(supervisor, child_id)
        {:ok, _pid, _info} -> verify_runtime_fixture_child(supervisor, child_id)
        {:error, {:already_started, _pid}} -> verify_runtime_fixture_child(supervisor, child_id)
        {:error, :running} -> verify_runtime_fixture_child(supervisor, child_id)
        {:error, reason} -> {:error, {:child_start_failed, child_id, reason}}
      end
    catch
      :exit, reason -> {:error, {:child_start_failed, child_id, reason}}
    end

    defp verify_runtime_fixture_child(supervisor, child_id) do
      owned_pid =
        Enum.find_value(Supervisor.which_children(supervisor), fn
          {^child_id, pid, _type, _modules} when is_pid(pid) -> pid
          _other -> nil
        end)

      case {owned_pid, Process.whereis(child_id)} do
        {pid, pid} when is_pid(pid) ->
          if Process.alive?(pid),
            do: {:ok, pid},
            else: {:error, {:child_ownership_mismatch, child_id}}

        _other ->
          {:error, {:child_ownership_mismatch, child_id}}
      end
    catch
      :exit, _reason -> {:error, {:child_ownership_mismatch, child_id}}
    end
  end

  @doc """
  Check if the trust system is running and healthy.

  Requires a live PolicyHost snapshot. Activation-only is healthy without
  the durable manager; full profile also requires the manager.
  """
  @impl true
  @spec healthy?() :: boolean()
  def healthy? do
    case Arbor.Trust.PolicyHost.snapshot() do
      {:ok, %{start_profile: :activation_only}} -> true
      {:ok, %{start_profile: :full}} -> Process.whereis(Manager) != nil
      _ -> false
    end
  end

  defp lifecycle_start_profile do
    case Arbor.Trust.PolicyHost.snapshot() do
      {:ok, %{start_profile: profile}} when profile in [:full, :activation_only] ->
        {:ok, profile}

      _ ->
        Arbor.Trust.Application.closed_start_profile()
    end
  end

  defp ensure_policy_host(profile) do
    case Arbor.Trust.PolicyHost.start_link(start_profile: profile) do
      {:ok, pid} -> {:ok, pid}
      {:error, {:already_started, pid}} -> {:ok, pid}
      {:error, _} = error -> error
    end
  end

  # ===========================================================================
  # Public API — short, human-friendly names
  # ===========================================================================

  @doc """
  Create a trust profile for a new agent.

  ## Examples

      {:ok, profile} = Arbor.Trust.create_trust_profile("agent_001")
  """
  @spec create_trust_profile(String.t()) ::
          {:ok, Arbor.Contracts.Trust.Profile.t()} | {:error, term()}
  defdelegate create_trust_profile(agent_id), to: Manager

  @doc """
  Get the trust profile for an agent.

  ## Examples

      {:ok, profile} = Arbor.Trust.get_trust_profile("agent_001")
  """
  @spec get_trust_profile(String.t()) ::
          {:ok, Arbor.Contracts.Trust.Profile.t()} | {:error, :not_found | term()}
  defdelegate get_trust_profile(agent_id), to: Manager

  @doc "Capture effective owner policy for execution qualification, excluding activity counters."
  def execution_policy_snapshot(agent_id) do
    with {:ok, host} <- Arbor.Trust.PolicyHost.snapshot(),
         {:ok, profile} <- Manager.get_trust_profile(agent_id) do
      modules = Application.spec(:arbor_trust, :modules) || []
      policy_module = Config.policy_module()

      implementations =
        Enum.map(Enum.sort(Enum.uniq([policy_module | modules])), fn module ->
          Code.ensure_loaded!(module)
          {Atom.to_string(module), Base.encode16(module.module_info(:md5), case: :lower)}
        end)

      {:ok,
       %{
         host: host,
         policy_module: Atom.to_string(policy_module),
         policy_enforcer_enabled: Config.policy_enforcer_enabled?(),
         approval_guard_enabled: Config.approval_guard_enabled?(),
         profile:
           Map.take(profile, [:baseline, :rules, :model_constraints, :egress_modes, :frozen]),
         implementations: implementations
       }}
    else
      _ -> {:error, :trust_policy_unavailable}
    end
  end

  @doc """
  Ensure a trust profile exists and durably apply an optional exact policy.

  Unlike the event-oriented Manager creation path, this function acknowledges
  success only after the Store acknowledges the write. Callers may provide both
  `:baseline` and `:rules` to replace the policy atomically.
  """
  @spec ensure_trust_profile(String.t(), keyword()) ::
          {:ok, Arbor.Contracts.Trust.Profile.t()} | {:error, term()}
  def ensure_trust_profile(agent_id, opts \\ []) when is_binary(agent_id) do
    with {:ok, profile} <- get_or_build_trust_profile(agent_id),
         desired <- apply_profile_policy(profile, opts),
         {:ok, stored} <- persist_trust_profile(profile, desired) do
      {:ok, stored}
    end
  rescue
    error -> {:error, {:trust_store_exception, Exception.message(error)}}
  catch
    :exit, reason -> {:error, {:trust_store_exit, reason}}
    kind, reason -> {:error, {:trust_store_failure, kind, reason}}
  end

  @doc "Delete a trust profile, returning persistence failures to the caller."
  @spec delete_trust_profile(String.t()) :: :ok | {:error, term()}
  def delete_trust_profile(agent_id) when is_binary(agent_id) do
    case Store.get_profile(agent_id) do
      {:ok, _profile} -> Store.delete_profile(agent_id)
      {:error, :not_found} -> :ok
      {:error, _} = error -> error
    end
  rescue
    error -> {:error, {:trust_store_exception, Exception.message(error)}}
  catch
    :exit, reason -> {:error, {:trust_store_exit, reason}}
    kind, reason -> {:error, {:trust_store_failure, kind, reason}}
  end

  @doc """
  Record a trust-affecting event.

  ## Examples

      :ok = Arbor.Trust.record_trust_event("agent_001", :action_success, %{action: "sort"})
  """
  @spec record_trust_event(String.t(), atom(), map()) :: :ok
  def record_trust_event(agent_id, event_type, metadata \\ %{}),
    do: Manager.record_trust_event(agent_id, event_type, metadata)

  @doc "Freeze an agent's trust progression."
  @spec freeze_trust(String.t(), atom()) :: :ok | {:error, term()}
  defdelegate freeze_trust(agent_id, reason), to: Manager

  @doc "Unfreeze an agent's trust progression."
  @spec unfreeze_trust(String.t()) :: :ok | {:error, term()}
  defdelegate unfreeze_trust(agent_id), to: Manager

  # ===========================================================================
  # Contract implementations — verbose names delegated to Manager
  # ===========================================================================

  @impl true
  defdelegate create_trust_profile_for_principal(agent_id), to: Manager, as: :create_trust_profile

  @impl true
  defdelegate get_trust_profile_for_principal(agent_id), to: Manager, as: :get_trust_profile

  @impl true
  def record_trust_event_for_principal_with_metadata(agent_id, event_type, metadata),
    do: Manager.record_trust_event(agent_id, event_type, metadata)

  @impl true
  defdelegate freeze_trust_progression_for_principal_with_reason(agent_id, reason),
    to: Manager,
    as: :freeze_trust

  @impl true
  defdelegate unfreeze_trust_progression_for_principal(agent_id), to: Manager, as: :unfreeze_trust

  # ===========================================================================
  # Administration
  # ===========================================================================

  @doc """
  List all trust profiles.

  ## Options

  - `:limit` - Maximum number of profiles to return

  The retired `:tier` filter returns `{:error, :unsupported_tier_filter}`.

  ## Examples

      {:ok, profiles} = Arbor.Trust.list_profiles()
  """
  @spec list_profiles(keyword()) ::
          {:ok, [Arbor.Contracts.Trust.Profile.t()]} | {:error, :unsupported_tier_filter}
  def list_profiles(opts \\ []) do
    Manager.list_profiles(opts)
  end

  @doc """
  Audit trust profiles for the Ring A authorization exit gate.

  Finds legacy permissive baselines (`:auto`/`:allow`) and auto/allow rules
  whose equivalent explicit capability bundle is not currently held.
  """
  @spec audit_profile_exit_gate(keyword()) ::
          {:ok, ProfileExitAudit.audit_result()} | {:error, term()}
  defdelegate audit_profile_exit_gate(opts \\ []), to: ProfileExitAudit, as: :audit

  @doc """
  Migrate trust profiles for the Ring A authorization exit gate.

  Normalizes legacy permissive baselines to `:ask` by default. Pass
  `grant_missing: true` to also grant explicit capabilities for auto/allow
  rules that do not have an equivalent held cap.
  """
  @spec migrate_profile_exit_gate(keyword()) :: {:ok, map()} | {:error, term()}
  defdelegate migrate_profile_exit_gate(opts \\ []), to: ProfileExitAudit, as: :migrate

  @doc """
  Get recent trust events for an agent.

  ## Options

  - `:limit` - Maximum number of events to return (default: 50)

  ## Examples

      {:ok, events} = Arbor.Trust.get_events("agent_001")
      {:ok, events} = Arbor.Trust.get_events("agent_001", limit: 10)
  """
  @spec get_events(String.t(), keyword()) :: {:ok, [Arbor.Contracts.Trust.Event.t()]}
  def get_events(agent_id, opts \\ []) do
    Manager.get_events(agent_id, opts)
  end

  @doc """
  Trigger trust decay check for all profiles.

  Should be called periodically (e.g., daily) to apply inactivity decay.
  Trust decays 1 point per day after 7 days of inactivity, with a floor of 10.

  ## Examples

      :ok = Arbor.Trust.run_decay_check()
  """
  @spec run_decay_check() :: :ok
  def run_decay_check do
    Manager.run_decay_check()
  end

  # ===========================================================================
  # Policy — Trust ↔ Capability Bridge
  # ===========================================================================

  @doc "Build the canonical short-lived payload a session must sign for one JIT grant."
  @spec build_capability_grant_request(String.t(), String.t(), String.t(), keyword()) ::
          {:ok, binary()} | {:error, atom()}
  def build_capability_grant_request(agent_id, resource_uri, session_id, opts \\ []) do
    with {:ok, _request, payload} <-
           CapabilityGrantRequest.build(agent_id, resource_uri, session_id, opts) do
      {:ok, payload}
    end
  end

  @doc "Return public provisioning status for the supervised JIT grant owner."
  @spec capability_grant_owner_status() :: CapabilityGrantOwner.status()
  def capability_grant_owner_status, do: CapabilityGrantOwner.status()

  if Mix.env() == :test do
    @doc false
    @spec restart_capability_grant_owner_fixture() ::
            CapabilityGrantOwner.status() | {:error, term()}
    def restart_capability_grant_owner_fixture do
      case Process.whereis(Arbor.Trust.Supervisor) do
        supervisor when is_pid(supervisor) ->
          with :ok <- Supervisor.terminate_child(supervisor, CapabilityGrantOwner),
               {:ok, _pid} <- Supervisor.restart_child(supervisor, CapabilityGrantOwner) do
            capability_grant_owner_status()
          end

        _ ->
          {:error, :trust_supervisor_unavailable}
      end
    end
  end

  @doc "Get the effective trust mode for an agent and resource URI."
  @spec effective_mode(String.t(), String.t(), keyword()) :: :block | :ask | :allow | :auto
  defdelegate effective_mode(agent_id, resource_uri, opts \\ []), to: Arbor.Trust.Policy

  @doc """
  Explain the trust resolution chain for debugging.

  The returned map includes:

  - `:effective_mode` — `:block | :ask | :allow | :auto`
  - `:user_match` — `nil` if no profile rule matched, else `{prefix, mode}`

  When the policy host is unavailable the map includes `:error` and
  `effective_mode: :block` and may omit `:user_match`.
  """
  @spec explain(String.t(), String.t(), keyword()) :: map()
  defdelegate explain(agent_id, resource_uri, opts \\ []), to: Arbor.Trust.Policy

  @doc "Check if agent's trust profile allows a resource URI."
  @spec policy_allowed?(String.t(), String.t()) :: boolean()
  defdelegate policy_allowed?(agent_id, resource_uri), to: Arbor.Trust.Policy, as: :allowed?

  @doc "Get confirmation mode for a resource at agent's current trust level."
  @spec confirmation_mode(String.t(), String.t(), keyword()) :: :auto | :gated | :deny
  defdelegate confirmation_mode(agent_id, resource_uri, opts \\ []), to: Arbor.Trust.Policy

  @doc "Get the agent's egress standing for a resolved egress tier."
  @spec egress_mode(String.t(), atom()) :: :block | :ask | :allow | :auto
  defdelegate egress_mode(agent_id, tier), to: Arbor.Trust.Policy

  @doc """
  Authorize standalone egress through the trust-policy layer.

  This wraps `Arbor.Security.authorize_egress/3` with the agent's resolved
  profile egress standing. The security kernel remains responsible for taint,
  tier semantics, and capability refinement; trust owns the profile lookup.
  """
  @spec authorize_egress(String.t(), atom(), keyword()) ::
          :allow
          | {:requires_approval, :egress}
          | {:error, {:egress_blocked, atom(), atom()}}
  def authorize_egress(agent_id, tier, opts \\ []) do
    case Arbor.Trust.Policy.tighten_public_opts(agent_id, put_egress_tier(opts, tier)) do
      {:ok, tightened} ->
        Arbor.Security.authorize_egress(agent_id, tier, tightened)

      {:error, :malformed_policy_opts} ->
        {:error, {:egress_blocked, tier, :malformed_policy_opts}}
    end
  end

  @doc """
  Enumerate held and profile-mintable authority for a finite URI surface.

  Returns a read-only snapshot combining currently held capabilities with
  candidate URIs the trust profile would JIT-mint. This is the safe
  self-inspection/tool-exposure API: it does not call `authorize/4`, grant
  capabilities, or submit approval proposals.
  """
  @spec enumerate_authority(String.t(), [String.t()], keyword()) ::
          {:ok, Arbor.Trust.AuthorityEnumeration.snapshot()} | {:error, term()}
  defdelegate enumerate_authority(agent_id, candidate_uris, opts \\ []),
    to: Arbor.Trust.AuthorityEnumeration,
    as: :enumerate

  @doc "Return true when an authority snapshot entry is usable through trust-layer authorization."
  @spec effective_authority_entry?(map()) :: boolean()
  defdelegate effective_authority_entry?(entry),
    to: Arbor.Trust.AuthorityEnumeration,
    as: :effective_entry?

  @doc """
  Return the declared soft/hard enforcement rows for high-risk capabilities.

  This is a read-only audit surface for the K5 defense-in-depth table. It does
  not authorize, mint, or revoke capabilities.
  """
  @spec capability_enforcement_rows() :: [CapabilityEnforcementMatrix.row()]
  defdelegate capability_enforcement_rows(), to: CapabilityEnforcementMatrix, as: :rows

  @doc "Resolve the declared K5 enforcement row for a high-risk capability profile or URI."
  @spec capability_enforcement_for(Arbor.Contracts.Security.CapabilityProfile.t() | String.t()) ::
          {:ok, CapabilityEnforcementMatrix.row()} | {:error, term()}
  defdelegate capability_enforcement_for(profile_or_uri),
    to: CapabilityEnforcementMatrix,
    as: :row_for

  @doc "Read current notice approval policy without minting, authorizing, emitting or escalating."
  def check_notice_publication_policy(capability, principal_id, resource_uri),
    do: ApprovalGuard.check_notice_publication(capability, principal_id, resource_uri)

  @doc """
  Authorize an operation through the policy layer.

  This is the A1 boundary-move entry point for callers that want trust profiles
  to modulate capability use. It may mint explicit policy-derived reach before
  delegating to the security kernel, then applies approval policy to the held
  capability.

  Call `Arbor.Security.authorize/4` directly when the caller wants a pure
  capability check with no trust-policy minting.
  """
  @spec authorize(String.t(), String.t(), atom(), keyword()) ::
          {:ok, :authorized}
          | {:ok, :pending_approval, String.t()}
          | {:error, term()}
  def authorize(agent_id, resource_uri, action \\ nil, opts \\ []) do
    with {:ok, opts} <- Arbor.Trust.Policy.tighten_public_opts(agent_id, opts),
         {:ok, effective_uri} <-
           Arbor.Security.normalize_authorization_resource_uri(resource_uri, opts),
         {:ok, cap} <- PolicyEnforcer.ensure_capability(agent_id, effective_uri, opts),
         {:ok, authorized_result} <- security_authorize(agent_id, resource_uri, action, opts) do
      case ApprovalGuard.check(cap, agent_id, effective_uri, opts) do
        :ok -> authorized_result
        {:ok, :pending_approval, proposal_id} -> {:ok, :pending_approval, proposal_id}
        {:error, reason} -> {:error, reason}
      end
    else
      {:error, reason} -> {:error, reason}
    end
  end

  defp put_egress_tier(opts, tier) do
    if Keyword.keyword?(opts) do
      Keyword.put(opts, :egress_tier, tier)
    else
      opts
    end
  end

  defp security_authorize(agent_id, resource_uri, action, opts) do
    case Arbor.Security.authorize(agent_id, resource_uri, action, opts) do
      {:ok, :authorized} = result -> {:ok, result}
      {:ok, :pending_approval, proposal_id} -> {:error, {:pending_approval, proposal_id}}
      {:error, reason} -> {:error, reason}
      other -> {:error, {:unexpected_auth_result, other}}
    end
  end

  # -- ConfirmationTracker (confirm-then-automate) --

  @doc """
  Record one committed approval answer, re-reading its source authority.

  `expected` must contain exactly `:agent_id`, `:principal_id`, `:resource_uri`
  and `:decision`. These are comparisons, not authority. No responder class,
  actor, human flag or token is accepted. Legacy answers are unknown-responder
  evidence and do not satisfy the human graduation threshold.
  """
  @spec record_approval_answer(:interaction | :consensus, String.t(), map()) ::
          {:ok, :recorded | :duplicate} | {:error, atom()}
  defdelegate record_approval_answer(source, request_id, expected),
    to: Arbor.Trust.ConfirmationTracker

  @doc false
  @spec issue_approval_receipt(:interaction | :consensus, String.t(), map(), term()) ::
          {:ok, map()} | {:error, atom()}
  defdelegate issue_approval_receipt(source, request_id, expected, arguments),
    to: Arbor.Trust.ConfirmationTracker

  @doc "Read advisory confirmation counters for an exact tracking prefix."
  @spec confirmation_status(String.t(), String.t()) :: map()
  defdelegate confirmation_status(agent_id, uri_prefix),
    to: Arbor.Trust.ConfirmationTracker,
    as: :status

  @doc "Record a successful approval for an agent's capability use."
  @spec record_approval(String.t(), String.t()) :: :ok
  defdelegate record_approval(agent_id, resource_uri), to: Arbor.Trust.ConfirmationTracker

  @doc "Record a rejection for an agent's capability use."
  @spec record_rejection(String.t(), String.t()) :: :ok
  defdelegate record_rejection(agent_id, resource_uri), to: Arbor.Trust.ConfirmationTracker

  @doc """
  Whether a graduation suggestion has been emitted for an agent's URI prefix
  (the approval streak reached the threshold).

  ADVISORY ONLY — this does NOT grant authorization. Earned autonomy is
  suggestion-only (TRUST-6, 2026-06-14): a human must accept a suggestion via
  `accept_graduation/3`, which records it as a persisted profile rule.
  Authorization reads the profile (`Policy.effective_mode/3`), never this flag.
  """
  @spec graduated?(String.t(), String.t()) :: boolean()
  defdelegate graduated?(agent_id, resource_uri), to: Arbor.Trust.ConfirmationTracker

  @doc """
  Retired unverified acceptance API. Always refuses without changing a profile.
  Use `accept_graduation/3` with current human proof and the exact pending suggestion.
  """
  @spec accept_graduation(String.t(), String.t()) :: {:ok, term()} | {:error, term()}
  def accept_graduation(_agent_id, _uri_prefix), do: {:error, :human_acceptance_required}

  @doc "Read tracked graduation evidence with current scoped human read authority."
  defdelegate list_graduations(agent_id, opts), to: Arbor.Trust.ConfirmationTracker

  @doc "Read current eligibility and the exact pending suggestion without changing its revision."
  defdelegate graduation_status(agent_id, uri_prefix, opts), to: Arbor.Trust.ConfirmationTracker

  @doc """
  Accept an exact current suggestion with caller_id, session_token and suggestion_id.

  Current human authority, profile, eligibility and ceilings are checked again
  at the serialized write boundary. Only an acknowledged Store update consumes
  the suggestion. A Store call exit reports `:graduation_store_outcome_unknown`;
  it does not imply that a dispatched backend write was rolled back.
  """
  def accept_graduation(agent_id, uri_prefix, opts),
    do: ConfirmationTracker.decide_graduation(agent_id, uri_prefix, :accept, opts)

  @doc "Decline an exact current suggestion and lock further suggestions for its prefix."
  def decline_graduation(agent_id, uri_prefix, opts),
    do: ConfirmationTracker.decide_graduation(agent_id, uri_prefix, :decline, opts)

  @doc """
  Install an exact-prefix trust rule on an existing principal profile.

  The prefix must parse as an Arbor capability URI with no wildcard, no glob,
  no `..`/`**` segments, and at least two path segments. Unsafe prefixes
  return `{:error, {:unsafe_prefix, reason}}` without touching the store.

  Does not create a profile. Missing principals return `{:error, :not_found}`.
  """
  @spec set_rule(String.t(), String.t(), :block | :ask | :allow | :auto) ::
          {:ok, Arbor.Contracts.Trust.Profile.t()} | {:error, term()}
  def set_rule(agent_id, uri_prefix, mode)
      when is_binary(agent_id) and is_binary(uri_prefix) and
             mode in [:block, :ask, :allow, :auto] do
    with :ok <- reject_unsafe_prefix(uri_prefix) do
      Store.update_profile(agent_id, fn profile ->
        Authority.set_rule(profile, uri_prefix, mode)
      end)
    end
  rescue
    error -> {:error, {:trust_store_exception, Exception.message(error)}}
  catch
    :exit, reason -> {:error, {:trust_store_exit, reason}}
    kind, reason -> {:error, {:trust_store_failure, kind, reason}}
  end

  def set_rule(_agent_id, _uri_prefix, _mode), do: {:error, :invalid_rule}

  @doc """
  Revoke an accepted graduation: remove the auto rule for a URI prefix (reverting
  to the profile baseline / gated). Use for demotion or expiry.
  """
  @spec revoke_graduation(String.t(), String.t()) :: {:ok, term()} | {:error, term()}
  def revoke_graduation(agent_id, uri_prefix)
      when is_binary(agent_id) and is_binary(uri_prefix) do
    Arbor.Trust.Store.update_profile(agent_id, fn profile ->
      %{profile | rules: Map.delete(profile.rules || %{}, uri_prefix)}
    end)
  end

  defp get_or_build_trust_profile(agent_id) do
    case Store.get_profile(agent_id) do
      {:ok, profile} -> {:ok, profile}
      {:error, :not_found} -> {:ok, Authority.new_profile(agent_id)}
      {:error, _} = error -> error
    end
  end

  defp apply_profile_policy(profile, opts) do
    profile = maybe_recover_deleted_profile(profile, opts)

    case {Keyword.fetch(opts, :baseline), Keyword.fetch(opts, :rules)} do
      {{:ok, baseline}, {:ok, rules}} -> %{profile | baseline: baseline, rules: rules}
      {:error, :error} -> profile
      _partial -> raise ArgumentError, "baseline and rules must be supplied together"
    end
  end

  # A failed delete leaves a local deny-all tombstone. Only the exact-policy
  # recovery path may replace that sentinel; never thaw an unrelated freeze.
  defp maybe_recover_deleted_profile(profile, opts) do
    if Keyword.get(opts, :recover_deleted, false) and profile_deleted?(profile) do
      Authority.new_profile(profile.agent_id)
    else
      profile
    end
  end

  defp profile_deleted?(%{frozen: true, frozen_reason: reason})
       when reason in [:profile_deleted, "profile_deleted"],
       do: true

  defp profile_deleted?(_profile), do: false

  defp reject_unsafe_prefix(prefix) do
    case CapabilityUri.parse(prefix) do
      {:error, reason} ->
        {:error, {:unsafe_prefix, {:unparseable, reason}}}

      {:ok, parsed} ->
        cond do
          parsed.wildcard != :none ->
            {:error, {:unsafe_prefix, :wildcard}}

          TrustRule.glob?(prefix) ->
            {:error, {:unsafe_prefix, :glob}}

          ".." in parsed.segments or "**" in parsed.segments ->
            {:error, {:unsafe_prefix, :unsafe_segment}}

          length(parsed.segments) < 2 ->
            {:error, {:unsafe_prefix, :bare_namespace}}

          true ->
            :ok
        end
    end
  end

  defp persist_trust_profile(original, desired) do
    cond do
      original == desired and Store.profile_exists?(original.agent_id) ->
        {:ok, original}

      Store.profile_exists?(original.agent_id) ->
        Store.update_profile(original.agent_id, fn _profile -> desired end)

      true ->
        case Store.store_profile(desired) do
          :ok -> {:ok, desired}
          {:error, _} = error -> error
        end
    end
  end
end
