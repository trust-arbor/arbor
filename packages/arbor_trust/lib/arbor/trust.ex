defmodule Arbor.Trust do
  @moduledoc """
  Public API facade for the Arbor Trust system.

  This module implements the `Arbor.Contracts.API.Trust` behaviour,
  providing a unified entry point for all trust operations:

  - **Trust Profiles** - Create and manage agent trust profiles
  - **Trust Events** - Record trust-affecting events
  - **Trust Freezing** - Make an agent ask before everything, until a person lifts it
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
  - `Arbor.Trust.Config` (internal) - Configuration and capability baseline
  """

  if Mix.env() == :test do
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
        Arbor.Common.SafePath,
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
  else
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
        Arbor.Common.SafePath,
        Arbor.Common.Pagination.Cursor,
        Arbor.Persistence.Event,
        Jason,
        Logger,
        Phoenix.PubSub
      ],
      exports: [
        Authority,
        CapabilityGrantOwner,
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
  end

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
  @impl true
  defdelegate create_trust_profile(agent_id), to: Manager

  @doc """
  Get the trust profile for an agent.

  ## Examples

      {:ok, profile} = Arbor.Trust.get_trust_profile("agent_001")
  """
  @spec get_trust_profile(String.t()) ::
          {:ok, Arbor.Contracts.Trust.Profile.t()} | {:error, :not_found | term()}
  @impl true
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
  `:baseline` and `:rules` to replace the policy atomically. They must meet the
  requirements of `update_existing_policy/3`. Otherwise the result is
  `{:error, :invalid_policy_update}` and no profile is created or changed.
  """
  @spec ensure_trust_profile(String.t(), keyword()) ::
          {:ok, Arbor.Contracts.Trust.Profile.t()} | {:error, term()}
  def ensure_trust_profile(agent_id, opts \\ []) when is_binary(agent_id) do
    with :ok <- validate_supplied_policy(opts),
         {:ok, profile} <- get_or_build_trust_profile(agent_id),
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

  @doc """
  Atomically update the baseline and rules of an existing profile.

  `{:replace, rules}` installs the exact supplied rule map. `{:merge, changes}`
  applies ordered `{uri_prefix, mode}` pairs through the rule authority, so
  later pairs win and existing unrelated rules remain.

  An update must be one that mode resolution can apply as written:

    * the baseline and every mode are `:block`, `:ask`, `:allow` or `:auto`;
    * every prefix is a capability URI in canonical form, with no wildcard, no
      glob and no `.` or `..` segment. A rule covers its whole subtree, so
      `arbor://fs/read` needs no `/**`.

  Unlike `set_rule/3`, an update may name a bare namespace, as in
  `"arbor://shell" => :block`. Presets and worker policies rely on that.

  Any other update returns `{:error, :invalid_policy_update}` before touching the
  Store. Neither form creates a missing profile; a valid update to a missing
  profile returns `{:error, :not_found}`. For valid updates, the Store's result or
  exit is passed through unchanged.
  """
  @spec update_existing_policy(
          String.t(),
          atom(),
          {:replace, map()} | {:merge, [{String.t(), atom()}]}
        ) :: {:ok, Arbor.Contracts.Trust.Profile.t()} | {:error, term()}
  def update_existing_policy(agent_id, baseline, {:replace, rules}) when is_map(rules) do
    with :ok <- validate_policy(baseline, {:replace, rules}) do
      Store.update_profile(agent_id, fn profile ->
        %{profile | baseline: baseline, rules: rules}
      end)
    end
  end

  def update_existing_policy(agent_id, baseline, {:merge, changes}) when is_list(changes) do
    with :ok <- validate_policy(baseline, {:merge, changes}) do
      Store.update_profile(agent_id, fn profile ->
        profile = %{profile | baseline: baseline}

        Enum.reduce(changes, profile, fn {uri_prefix, mode}, acc ->
          Authority.set_rule(acc, uri_prefix, mode)
        end)
      end)
    end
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
  @impl true
  def record_trust_event(agent_id, event_type, metadata \\ %{}),
    do: Manager.record_trust_event(agent_id, event_type, metadata)

  @doc """
  Freeze an agent's trust. Nothing but `unfreeze_trust/1` ends that.

  What the agent's rules let it do alone (`:auto`, `:allow`) needs an approval from
  then on, each time. What trust had granted for unattended use is revoked, an
  approval that was given in advance waits, and the agent earns no new autonomy. A
  `:block` stays a block. The agent can still think, use its own memory and call its
  model, see `Arbor.Trust.Authority.frozen_mode/3`.

  A capability that somebody granted explicitly stays. It is asked about wherever
  `authorize/4` is used. Code that goes to `Arbor.Security` directly has to look at
  `frozen?/2`.
  """
  @spec freeze_trust(String.t(), atom()) :: :ok | {:error, term()}
  @impl true
  defdelegate freeze_trust(agent_id, reason), to: Manager

  @doc "End a freeze. The rules in the agent's profile count again."
  @spec unfreeze_trust(String.t()) :: :ok | {:error, term()}
  @impl true
  defdelegate unfreeze_trust(agent_id), to: Manager

  @doc """
  Tell trust that the agent is about to read something from outside, such as a web page.

  Outside content can carry instructions. For 24 hours after it, the agent has to ask
  before risky effects wherever `authorize/4` is called with `autonomous: true`
  (`Arbor.Trust.Authority.outside_content_mode/3`).

  An error means that this could not be stored. The agent must not get the content
  then. There is nothing to store for an agent without a profile, whose baseline is
  `:ask`, or while the approval guard is off: that is `:ok`.
  """
  @spec note_outside_content(String.t()) :: :ok | {:error, term()}
  def note_outside_content(agent_id) when is_binary(agent_id) do
    if ApprovalGuard.enabled?() do
      case Store.note_outside_content(agent_id) do
        {:error, :not_found} ->
          if Store.profile_absent?(agent_id), do: :ok, else: {:error, :trust_profile_unavailable}

        result ->
          result
      end
    else
      :ok
    end
  catch
    :exit, reason -> {:error, {:trust_store_exit, reason}}
  end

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

  Normalizes legacy permissive baselines to `:ask` by default, or to `:block`
  with `baseline: :block`. Any other baseline returns
  `{:error, :invalid_baseline}` and nothing is migrated. Pass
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

  @doc """
  Restart the supervised JIT grant owner so that it reads its provisioning again.

  For use after an operator has granted the owner its required capability. It
  grants nothing: without that capability the owner comes back dormant.
  """
  @spec restart_capability_grant_owner() ::
          {:ok, CapabilityGrantOwner.status()} | {:error, term()}
  defdelegate restart_capability_grant_owner(), to: Arbor.Trust.Supervisor

  @doc "Return the baseline and rules for a named preset; unknown names use the cautious preset."
  @spec preset_rules(atom()) :: {:block | :ask | :allow | :auto, map()}
  defdelegate preset_rules(name), to: Arbor.Trust.Policy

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

  @doc """
  Whether a freeze of the agent's trust applies to `resource_uri`.

  `authorize/4` asks a person then. This is for code that has to go to
  `Arbor.Security` directly and cannot ask: it has to refuse. Like `authorize/4`, it
  says no while the approval guard is off.
  """
  @spec frozen?(String.t(), String.t()) :: boolean()
  defdelegate frozen?(agent_id, resource_uri), to: ApprovalGuard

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
        Arbor.Security.refuse_egress(agent_id, tier, :malformed_policy_opts)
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

  A capability minted under `:ask` is marked `requires_approval`, and it is the
  kernel that asks about it. The result is the same `{:ok, :pending_approval, id}`
  as for any other use that trust policy wants approved. A mark that trust did not
  set, and an egress policy that asks, still come back as
  `{:error, {:pending_approval, id}}`.

  Pass `autonomous: true` if a model chose the operation while nobody was watching, and
  with it `:effect_class` and `:egress_tier` if they are known. See
  `note_outside_content/1`.

  Call `Arbor.Security.authorize/4` directly when the caller wants a pure
  capability check with no trust-policy minting.
  """
  @spec authorize(String.t(), String.t(), atom(), keyword()) ::
          {:ok, :authorized}
          | {:ok, :pending_approval, String.t()}
          | {:error, term()}
  def authorize(agent_id, resource_uri, action \\ nil, opts \\ []) do
    with {:ok, opts} <-
           agent_id
           |> Arbor.Trust.Policy.tighten_public_opts(opts)
           |> record_refusal(agent_id, resource_uri),
         {:ok, effective_uri} <-
           resource_uri
           |> Arbor.Security.normalize_authorization_resource_uri(opts)
           |> record_refusal(agent_id, resource_uri),
         {:ok, cap} <-
           agent_id
           |> PolicyEnforcer.ensure_capability(effective_uri, opts)
           |> record_refusal(agent_id, effective_uri),
         ask_grant? = PolicyEnforcer.ask_grant?(cap),
         {:ok, kernel_opts} <-
           ask_grant?
           |> kernel_opts(agent_id, effective_uri, opts)
           |> record_refusal(agent_id, effective_uri) do
      policy = fn -> ApprovalGuard.check(cap, agent_id, effective_uri, opts) end

      result =
        Arbor.Security.authorize_with_policy(agent_id, resource_uri, action, kernel_opts, policy)

      case result do
        {:policy, answer} -> answer
        {:ok, :pending_approval, id} when not ask_grant? -> {:error, {:pending_approval, id}}
        _ -> result
      end
    end
  end

  # The kernel records what it decides. What is refused before that never gets there.
  defp record_refusal({:error, reason} = refused, agent_id, resource_uri) do
    Arbor.Security.record_authorization(agent_id, resource_uri, {:denied, reason})
    refused
  end

  defp record_refusal(result, _agent_id, _resource_uri), do: result

  @doc """
  Whether a held `capability` may be used on `resource_uri` now, without asking anybody.

  This is the approval part of `authorize/4` without its effects. It is meant for
  code that comes across more resources while it uses one that was authorized, for
  example the files below a directory that it searches. What a person approved counts
  while it runs, see `Arbor.Security.ApprovalReceipts.run_approved/6`.

  Whether the capability covers the resource is for the caller to check.
  """
  @spec permits?(map(), String.t(), String.t(), keyword()) :: boolean()
  defdelegate permits?(capability, principal_id, resource_uri, opts \\ []), to: ApprovalGuard

  @doc """
  Whether the policy denies `resource_uri` to the agent, whatever capability it holds.

  `authorize/4` checks this itself. It is meant for code that has to go to
  `Arbor.Security` directly, which knows about capabilities but not about the rules
  in a trust profile. Like `authorize/4`, it says no while the approval guard is off.
  """
  @spec denied?(String.t(), String.t(), keyword()) :: boolean()
  defdelegate denied?(principal_id, resource_uri, opts \\ []), to: ApprovalGuard

  defp put_egress_tier(opts, tier) do
    if Keyword.keyword?(opts) do
      Keyword.put(opts, :egress_tier, tier)
    else
      opts
    end
  end

  defp kernel_opts(false, _agent_id, _effective_uri, opts), do: {:ok, opts}

  defp kernel_opts(true, agent_id, effective_uri, opts),
    do: ApprovalGuard.before_kernel(agent_id, effective_uri, opts)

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

  @doc """
  Store that a person approved a request, right before the approval takes effect.

  This is for a caller whose approved step is not authorized again, so that it has no use
  for a receipt. `expected` is the same as for `record_approval_answer/3`. Without `:ok`
  the step must not run: `:approval_not_recorded` means that the host keeps such records
  and could not store this one.
  """
  @spec confirm_approval(:interaction | :consensus, String.t(), map()) ::
          :ok | {:error, atom()}
  defdelegate confirm_approval(source, request_id, expected),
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

  The prefix must be an Arbor capability URI in canonical form, with no wildcard,
  no glob, no `.`, `..` or `**` segment, and at least two path segments. Unsafe
  prefixes return `{:error, {:unsafe_prefix, reason}}` without touching the store.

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
    with {:ok, parsed} <- parse_rule_prefix(prefix) do
      if length(parsed.segments) < 2,
        do: {:error, {:unsafe_prefix, :bare_namespace}},
        else: :ok
    end
  end

  # Mode resolution compares rule prefixes as text, by whole segment. Most forms
  # refused here would never match. A trailing glob would, but only as a second
  # spelling of the bare prefix.
  defp parse_rule_prefix(prefix) do
    case CapabilityUri.parse(prefix) do
      {:error, :traversal_segment} ->
        {:error, {:unsafe_prefix, :unsafe_segment}}

      {:error, reason} ->
        {:error, {:unsafe_prefix, {:unparseable, reason}}}

      {:ok, parsed} ->
        cond do
          parsed.wildcard != :none ->
            {:error, {:unsafe_prefix, :wildcard}}

          TrustRule.glob?(prefix) ->
            {:error, {:unsafe_prefix, :glob}}

          "**" in parsed.segments ->
            {:error, {:unsafe_prefix, :unsafe_segment}}

          "." in parsed.segments ->
            {:error, {:unsafe_prefix, :unsafe_segment}}

          CapabilityUri.canonical(parsed) != prefix ->
            {:error, {:unsafe_prefix, :non_canonical}}

          true ->
            {:ok, parsed}
        end
    end
  end

  # An absent policy is fine, and apply_profile_policy/2 refuses half of one.
  defp validate_supplied_policy(opts) do
    case {Keyword.fetch(opts, :baseline), Keyword.fetch(opts, :rules)} do
      {{:ok, baseline}, {:ok, rules}} -> validate_policy(baseline, {:replace, rules})
      _absent_or_partial -> :ok
    end
  end

  defp validate_policy(baseline, {:replace, rules}) when is_map(rules) and not is_struct(rules),
    do: validate_policy(baseline, {:merge, Map.to_list(rules)})

  defp validate_policy(baseline, {:merge, changes})
       when baseline in [:block, :ask, :allow, :auto],
       do: validate_ordered_rule_changes(changes)

  defp validate_policy(_baseline, _update), do: {:error, :invalid_policy_update}

  defp validate_ordered_rule_changes([]), do: :ok

  defp validate_ordered_rule_changes([{uri_prefix, mode} | rest])
       when is_binary(uri_prefix) and mode in [:block, :ask, :allow, :auto] do
    case parse_rule_prefix(uri_prefix) do
      {:ok, _parsed} -> validate_ordered_rule_changes(rest)
      {:error, _reason} -> {:error, :invalid_policy_update}
    end
  end

  defp validate_ordered_rule_changes(_changes), do: {:error, :invalid_policy_update}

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
