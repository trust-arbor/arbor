defmodule Arbor.Trust.FrozenTrustSecurityRegressionTest do
  @moduledoc """
  A frozen agent has to ask before it does what its rules let it do alone.

  Until 2026-12-23 a freeze changed nothing but a flag in the profile and the
  eligibility for new autonomy. An agent that had been frozen after an incident went
  on with every permission it had.

  These tests run the real store, grant owner, trust policy and security kernel.
  """

  use ExUnit.Case, async: false
  @moduletag :fast

  alias Arbor.Contracts.Security.Identity
  alias Arbor.Security
  alias Arbor.Security.ApprovalReceipts
  alias Arbor.Security.CapabilityStore
  alias Arbor.Security.FileGuard
  alias Arbor.Security.TestApprovalReceipts
  alias Arbor.Security.TestCapabilityMutation
  alias Arbor.Trust
  alias Arbor.Trust.CapabilityGrantOwner
  alias Arbor.Trust.CircuitBreaker

  import Arbor.Trust.TestHelpers,
    only: [
      actor_authority!: 0,
      ensure_provisioned_grant_owner!: 0,
      authorize_opts_with_grant!: 3
    ]

  defmodule CapturingRouter do
    @behaviour Arbor.Security.Contracts.InteractionRouter

    @impl true
    def request(attrs, _opts \\ []) do
      request_id = "irq_" <> Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)
      send(self(), {:asked, request_id, attrs})
      {:ok, request_id}
    end
  end

  defmodule Operator do
    @behaviour Arbor.Security.Contracts.OperatorResolver

    @impl true
    def resolve_operator(_principal_id), do: {:ok, "operator_test"}
  end

  defmodule Consensus do
    def submit(_proposal, _opts \\ []), do: {:ok, "proposal_test"}
    def healthy?, do: true
  end

  defmodule UnreadableBackend do
    def get(_key, _opts), do: {:error, :unavailable}
  end

  @security_settings [
    reflex_checking_enabled: false,
    capability_signing_required: false,
    strict_identity_mode: false,
    invocation_receipts_enabled: false,
    delegation_chain_verification_enabled: false,
    uri_registry_enforcement: false,
    consensus_escalation_enabled: false
  ]

  setup do
    for module <- [
          Arbor.Security.Identity.Registry,
          Arbor.Security.SystemAuthority,
          Arbor.Security.CapabilityStore,
          Arbor.Security.Reflex.Registry,
          Arbor.Security.Constraint.RateLimiter
        ],
        do: ensure_started(module)

    :ok = ensure_provisioned_grant_owner!()

    for {module, opts} <- [
          {Arbor.Trust.EventStore, []},
          {Arbor.Trust.Store, []},
          {Arbor.Trust.Manager, [circuit_breaker: false, decay: false, event_store: true]}
        ],
        do: ensure_started(module, opts)

    for {key, value} <- @security_settings, do: put_env(:arbor_capabilities, key, value)
    put_env(:arbor_trust, :approval_guard_enabled, true)
    put_env(:arbor_trust, :policy_enforcer_enabled, true)

    {:ok, identity} = Identity.generate(name: "frozen")
    :ok = Security.register_identity_fixture(identity)
    on_exit(fn -> _ = Security.deregister_identity_fixture(identity.agent_id) end)
    {:ok, _profile} = Trust.create_trust_profile(identity.agent_id)
    {_identity, actor_authority} = actor_authority!()

    {:ok, tmp} = Arbor.Common.SafePath.resolve_real(System.tmp_dir!())
    dir = Path.join(tmp, "frozen_trust_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    note = Path.join(dir, "note.txt")
    File.write!(note, "note")
    on_exit(fn -> File.rm_rf!(dir) end)

    {:ok,
     agent_id: identity.agent_id,
     identity: identity,
     actor_authority: actor_authority,
     note: note,
     uri: "arbor://fs/read#{note}"}
  end

  test "security regression: a frozen agent is asked about what it may otherwise do alone",
       %{agent_id: agent_id, note: note, uri: uri} = context do
    set_rules(agent_id, %{"arbor://fs/read" => :auto})
    assert {:ok, :authorized} = request(context, uri)
    {:ok, unattended} = CapabilityStore.find_authorizing(agent_id, uri)
    assert {:ok, ^note} = FileGuard.authorize(agent_id, note, :read)

    freeze!(agent_id)
    ask_through_router()

    assert Arbor.Trust.Policy.effective_mode(agent_id, uri) == :ask
    assert {:ok, :pending_approval, request_id} = request(context, uri)

    # The person who is asked learns why.
    assert_received {:asked, ^request_id, attrs}
    refute_received {:asked, _request_id, _attrs}
    assert attrs.metadata.gate == :trust_policy
    assert attrs.metadata.reason == :trust_frozen
    assert attrs.metadata.trust.effective_mode == :ask
    assert attrs.metadata.trust.user_mode == :auto
    assert attrs.metadata.trust.frozen_reason == :incident

    # The grant that worked without a question is gone, also for code that asks
    # the security kernel directly.
    assert {:error, :not_found} = TestCapabilityMutation.get_capability(unattended.id)
    assert {:error, :approval_required} = FileGuard.authorize(agent_id, note, :read)
  end

  test "security regression: a grant from an operator or a template asks as well",
       %{agent_id: agent_id, uri: uri, actor_authority: actor_authority} do
    set_rules(agent_id, %{"arbor://fs/read" => :allow})

    {:ok, _explicit} =
      Security.grant(principal: agent_id, resource: uri, actor_authority: actor_authority)

    assert {:ok, :authorized} = Trust.authorize(agent_id, uri, :read, verify_identity: false)

    freeze!(agent_id)
    ask_through_router()

    assert {:ok, :pending_approval, request_id} =
             Trust.authorize(agent_id, uri, :read, verify_identity: false)

    assert_received {:asked, ^request_id, %{metadata: %{reason: :trust_frozen}}}

    # Code that cannot ask has to look for itself.
    assert Trust.frozen?(agent_id, uri)
  end

  test "security regression: an approval that an operator gave in advance waits, too",
       %{agent_id: agent_id, uri: uri, actor_authority: actor_authority} do
    set_rules(agent_id, %{"arbor://fs/read" => :ask})

    {:ok, approved_in_advance} =
      Security.grant(
        principal: agent_id,
        resource: uri,
        metadata: %{provenance: %{source: :caps_file, issuer_id: "agent_test_issuer"}},
        actor_authority: actor_authority
      )

    assert {:ok, :authorized} = Trust.authorize(agent_id, uri, :read, verify_identity: false)
    assert :ok = Trust.check_notice_publication_policy(approved_in_advance, agent_id, uri)

    freeze!(agent_id)
    ask_through_router()

    assert {:ok, :pending_approval, request_id} =
             Trust.authorize(agent_id, uri, :read, verify_identity: false)

    assert_received {:asked, ^request_id, %{metadata: %{reason: :trust_frozen}}}
    refute Trust.permits?(approved_in_advance, agent_id, uri)

    assert {:error, :notice_approval_required} =
             Trust.check_notice_publication_policy(approved_in_advance, agent_id, uri)
  end

  test "what a person approves runs, once",
       %{agent_id: agent_id, note: note, uri: uri} = context do
    set_rules(agent_id, %{"arbor://fs/read" => :auto})
    freeze!(agent_id)
    assert {:error, :escalation_disabled} = request(context, uri)
    {:ok, grant} = CapabilityStore.find_authorizing(agent_id, uri)

    {:ok, digest} = ApprovalReceipts.argument_digest(%{"path" => note})
    {:ok, receipt} = TestApprovalReceipts.issue(agent_id, uri, :execute, digest, "irq_frozen")

    approved = [
      verify_identity: false,
      session_id: grant.session_id,
      approved_invocation: receipt,
      argument_digest: digest
    ]

    assert {:ok, :authorized} = Trust.authorize(agent_id, uri, :execute, approved)
    assert {:error, _reason} = Trust.authorize(agent_id, uri, :execute, approved)
  end

  test "a block stays a block", %{agent_id: agent_id, uri: uri} do
    set_rules(agent_id, %{"arbor://fs/read" => :block})
    freeze!(agent_id)

    assert Arbor.Trust.Policy.effective_mode(agent_id, uri) == :block

    assert {:error, _reason} =
             Trust.authorize(agent_id, uri, :execute, verify_identity: false)
  end

  test "only a person ends a freeze, and then the rules count again",
       %{agent_id: agent_id, note: note, uri: uri} = context do
    set_rules(agent_id, %{"arbor://fs/read" => :auto})
    freeze!(agent_id)
    assert {:error, :escalation_disabled} = request(context, uri)

    # New rules, a new preset and a restart of the agent leave it frozen.
    set_rules(agent_id, %{"arbor://fs" => :auto})

    {:ok, _profile} =
      Trust.ensure_trust_profile(agent_id, baseline: :ask, rules: %{"arbor://fs/read" => :auto})

    assert Arbor.Trust.Policy.effective_mode(agent_id, uri) == :ask

    :ok = Trust.unfreeze_trust(agent_id)
    assert {:ok, 0} = CapabilityGrantOwner.sync(agent_id, :profile_updated)

    assert Arbor.Trust.Policy.effective_mode(agent_id, uri) == :auto
    refute Trust.frozen?(agent_id, uri)
    assert {:ok, :authorized} = request(context, uri)
    assert {:ok, ^note} = FileGuard.authorize(agent_id, note, :read)
  end

  test "security regression: the circuit breaker does not lift a freeze by itself",
       %{agent_id: agent_id, uri: uri} do
    set_rules(agent_id, %{"arbor://fs/read" => :auto})
    breaker = start_supervised!({CircuitBreaker, [config: %{freeze_duration_seconds: 0}]})

    for _failure <- 1..5, do: CircuitBreaker.record_event(agent_id, :action_failure)
    assert CircuitBreaker.get_state(agent_id) in [:open, :half_open]
    {:ok, %{frozen: true, frozen_reason: :rapid_failures}} = Trust.get_trust_profile(agent_id)

    send(breaker, {:half_open, agent_id})
    send(breaker, {:auto_close, agent_id})
    _state = CircuitBreaker.get_state(agent_id)

    assert {:ok, %{frozen: true}} = Trust.get_trust_profile(agent_id)
    assert Arbor.Trust.Policy.effective_mode(agent_id, uri) == :ask

    # Resetting the breaker is what a person does.
    :ok = CircuitBreaker.reset(agent_id)
    assert CircuitBreaker.get_state(agent_id) == :closed
    assert {:ok, %{frozen: false}} = Trust.get_trust_profile(agent_id)
  end

  test "a frozen agent can still think and remember, and talk to its model",
       %{agent_id: agent_id} do
    egress =
      for tier <- [:on_host, :external_provider],
          do: Arbor.Trust.Policy.egress_mode(agent_id, tier)

    set_rules(agent_id, %{
      "arbor://orchestrator" => :auto,
      "arbor://memory" => :auto,
      "arbor://action/session_goals" => :auto,
      "arbor://comms" => :auto
    })

    freeze!(agent_id)

    # The steps of a turn and of a heartbeat, and the agent's own memory.
    for uri <- [
          "arbor://orchestrator/execute",
          "arbor://orchestrator/execute/compute",
          "arbor://action/session_goals/prune_stale_intents",
          "arbor://memory/write",
          "arbor://memory/recall",
          "arbor://memory/read/#{agent_id}",
          "arbor://memory/read/#{agent_id}/goals"
        ] do
      assert {uri, Arbor.Trust.Policy.effective_mode(agent_id, uri)} == {uri, :auto}
      refute Trust.frozen?(agent_id, uri)
    end

    for uri <- [
          "arbor://comms/send",
          "arbor://memory",
          "arbor://memory/read/agent_somebody_else",
          "arbor://memory/read/#{agent_id}x",
          "arbor://memory/read/#{agent_id}/../agent_somebody_else",
          "arbor://orchestrator/../fs/write/etc",
          "arbor://action/session_goalsx/prune"
        ] do
      assert {uri, Arbor.Trust.Policy.effective_mode(agent_id, uri)} == {uri, :ask}
      assert Trust.frozen?(agent_id, uri)
    end

    assert egress ==
             for(
               tier <- [:on_host, :external_provider],
               do: Arbor.Trust.Policy.egress_mode(agent_id, tier)
             )
  end

  test "an agent without a profile is not frozen, one whose profile cannot be read is",
       %{agent_id: agent_id, uri: uri} do
    refute Trust.frozen?("agent_without_a_profile", uri)
    refute Trust.frozen?(agent_id, uri)

    before = :sys.get_state(Trust.Store)
    on_exit(fn -> restore_store(before) end)

    :sys.replace_state(
      Trust.Store,
      &%{&1 | persistence_mode: :durable, durable_backend: UnreadableBackend}
    )

    :ets.delete(:trust_profile_cache, agent_id)

    assert Trust.frozen?(agent_id, uri)
    refute Trust.frozen?(agent_id, "arbor://orchestrator/execute")
  end

  test "the exemption loosens nothing", %{agent_id: agent_id} do
    set_rules(agent_id, %{"arbor://memory" => :ask, "arbor://orchestrator" => :block})
    freeze!(agent_id)

    assert Arbor.Trust.Policy.effective_mode(agent_id, "arbor://memory/write") == :ask
    assert Arbor.Trust.Policy.effective_mode(agent_id, "arbor://orchestrator/execute") == :block
  end

  test "explain/3 names the freeze", %{agent_id: agent_id, uri: uri} do
    set_rules(agent_id, %{"arbor://fs/read" => :auto})
    assert %{frozen_mode: :auto, frozen_reason: nil} = Arbor.Trust.Policy.explain(agent_id, uri)

    freeze!(agent_id)

    assert %{
             effective_mode: :ask,
             user_mode: :auto,
             user_match: {"arbor://fs/read", :auto},
             frozen_mode: :ask,
             frozen_reason: :incident
           } = Arbor.Trust.Policy.explain(agent_id, uri)

    # The freeze has nothing to do with the answer here.
    assert %{effective_mode: :ask, frozen_mode: :auto, frozen_reason: nil} =
             Arbor.Trust.Policy.explain(agent_id, "arbor://memory/write")
  end

  defp restore_store(before) do
    if Process.whereis(Trust.Store), do: :sys.replace_state(Trust.Store, fn _state -> before end)
  end

  defp freeze!(agent_id) do
    :ok = Trust.freeze_trust(agent_id, :incident)
    # The store has told the grant owner already. This waits until it is done.
    assert {:ok, 0} = CapabilityGrantOwner.sync(agent_id, :profile_updated)
  end

  defp request(%{agent_id: agent_id} = context, uri) do
    opts =
      authorize_opts_with_grant!(
        [verify_identity: false, actor_authority: context.actor_authority],
        context.identity,
        uri
      )

    Trust.authorize(agent_id, uri, :execute, opts)
  end

  defp set_rules(agent_id, rules) do
    {:ok, _profile} =
      Arbor.Trust.Store.update_profile(agent_id, &%{&1 | baseline: :ask, rules: rules})
  end

  defp ask_through_router do
    put_env(:arbor_capabilities, :consensus_escalation_enabled, true)
    put_env(:arbor_capabilities, :consensus_module, Consensus)
    put_env(:arbor_capabilities, :use_interaction_router_for_approval, true)
    put_env(:arbor_capabilities, :interaction_router, CapturingRouter)
    put_env(:arbor_capabilities, :operator_resolver, Operator)
  end

  defp put_env(app, key, value) do
    previous = Application.fetch_env(app, key)
    Application.put_env(app, key, value)

    on_exit(fn ->
      case previous do
        {:ok, old} -> Application.put_env(app, key, old)
        :error -> Application.delete_env(app, key)
      end
    end)
  end

  defp ensure_started(module, opts \\ []) do
    if Process.whereis(module),
      do: :already_running,
      else: start_supervised!({module, opts})
  end
end
