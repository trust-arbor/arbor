defmodule Arbor.Trust.AskGrantEnforcementSecurityRegressionTest do
  @moduledoc """
  Trust policy grants a capability under `:ask` before anyone has been asked.

  Until 2026-12-23 only `Arbor.Trust.authorize/4` knew that. The grant itself was
  an ordinary one, so everything that asks the security kernel or FileGuard
  directly used it without a question, as soon as the agent had once requested the
  resource, and even when a person had refused that request.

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

  defmodule Log do
    @behaviour Arbor.Security.Contracts.EventLogAdapter

    @impl true
    def persist_security_event(type, data) do
      send(self(), {:stored, type, data})
      :ok
    end

    @impl true
    def read_security_events(_opts), do: {:ok, []}
  end

  # What an operator reaches with `config :arbor_trust, security_ceilings: ...`.
  # The policy host reads that setting once, when it starts.
  defmodule AutoPolicy do
    def effective_mode(_principal_id, _uri, _opts), do: :auto
  end

  defmodule BlockPolicy do
    def effective_mode(_principal_id, _uri, _opts), do: :block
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

    {:ok, identity} = Identity.generate(name: "ask-grant")
    :ok = Security.register_identity_fixture(identity)
    on_exit(fn -> _ = Security.deregister_identity_fixture(identity.agent_id) end)
    {:ok, _profile} = Trust.create_trust_profile(identity.agent_id)
    {_identity, actor_authority} = actor_authority!()

    {:ok, tmp} = Arbor.Common.SafePath.resolve_real(System.tmp_dir!())
    dir = Path.join(tmp, "ask_grant_#{System.unique_integer([:positive])}")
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

  test "security regression: a grant minted under :ask opens nothing until it is approved",
       %{
         agent_id: agent_id,
         note: note,
         uri: uri
       } = context do
    set_rules(agent_id, %{"arbor://fs/read" => :ask})
    grant = request!(context, uri)

    direct_opts = [verify_identity: false, session_id: grant.session_id]
    assert {:error, :escalation_disabled} = Security.authorize(agent_id, uri, :read, direct_opts)

    assert {:error, :escalation_disabled} =
             Security.read_authorized_file(agent_id, note, direct_opts)

    assert {:error, :approval_required} = FileGuard.authorize(agent_id, note, :read)
    refute FileGuard.can?(agent_id, note, :read)
    refute FileGuard.allows?(grant, note, :read)

    # Every limit of the risk profile is still there.
    assert grant.constraints == %{rate_limit: 300, requires_approval: true}
    assert grant.metadata[:mode] == :ask
  end

  test "security regression: an operator's relaxed ceiling does not take the mark off a class " <>
         "that is always asked about",
       %{agent_id: agent_id} = context do
    uri = "arbor://shell/exec/echo"
    put_env(:arbor_trust, :policy_module, AutoPolicy)
    grant = request!(context, uri)

    assert {:error, :escalation_disabled} =
             Security.authorize(agent_id, uri, :execute,
               verify_identity: false,
               session_id: grant.session_id
             )
  end

  test "an approved use passes, together with the checks it makes while it runs",
       %{
         agent_id: agent_id,
         note: note,
         uri: uri
       } = context do
    set_rules(agent_id, %{"arbor://fs/read" => :ask})
    grant = request!(context, uri)
    {:ok, digest} = ApprovalReceipts.argument_digest(%{"path" => note})
    {:ok, receipt} = TestApprovalReceipts.issue(agent_id, uri, :execute, digest, "irq_ask_grant")

    assert {:ok, :authorized} =
             Trust.authorize(agent_id, uri, :execute,
               verify_identity: false,
               session_id: grant.session_id,
               approved_invocation: receipt,
               argument_digest: digest
             )

    ApprovalReceipts.run_approved(receipt, agent_id, uri, :execute, digest, fn ->
      assert {:ok, ^note} = FileGuard.authorize(agent_id, note, :read)

      assert {:ok, "note", ^note} =
               Security.read_authorized_file(agent_id, note,
                 verify_identity: false,
                 session_id: grant.session_id
               )

      assert {:ok, :authorized} =
               Security.authorize(agent_id, uri, :execute,
                 verify_identity: false,
                 session_id: grant.session_id
               )

      # An action without a facade of its own asks trust policy once more.
      assert {:ok, :authorized} = authorize(agent_id, uri, grant)
    end)

    # The approval was for that one use.
    assert {:error, :approval_required} = FileGuard.authorize(agent_id, note, :read)
    assert {:error, :escalation_disabled} = authorize(agent_id, uri, grant)
  end

  test "an approved use passes with the approval guard switched off, and only that one",
       %{
         agent_id: agent_id,
         uri: uri
       } = context do
    set_rules(agent_id, %{"arbor://fs/read" => :ask})
    grant = request!(context, uri)
    put_env(:arbor_trust, :approval_guard_enabled, false)
    {:ok, digest} = ApprovalReceipts.argument_digest(%{"path" => uri})
    {:ok, receipt} = TestApprovalReceipts.issue(agent_id, uri, :execute, digest, "irq_guard_off")

    assert {:error, :escalation_disabled} = authorize(agent_id, uri, grant)

    assert {:ok, :authorized} =
             authorize(agent_id, uri, grant,
               approved_invocation: receipt,
               argument_digest: digest
             )

    assert {:error, :invalid_approval_receipt} =
             authorize(agent_id, uri, grant,
               approved_invocation: receipt,
               argument_digest: digest
             )
  end

  test "one use is one question, and it says why trust asks",
       %{
         agent_id: agent_id,
         uri: uri
       } = context do
    set_rules(agent_id, %{"arbor://fs/read" => :ask})
    ask_through_router()

    assert {:ok, :pending_approval, first} =
             Trust.authorize(agent_id, uri, :execute, grant_opts(context, uri))

    assert_received {:asked, ^first, attrs}
    refute_received {:asked, _request_id, _attrs}
    assert attrs.agent_id == agent_id
    assert attrs.resource_uri == uri
    assert attrs.metadata.gate == :trust_policy
    assert attrs.metadata.reason == :policy_gated
    assert attrs.metadata.trust.effective_mode == :ask
    assert attrs.metadata.trust.profile.uri_prefix == "arbor://fs/read"

    # The grant is there by now. Asking for the same thing again is one more
    # question, through trust policy or not.
    {:ok, grant} = CapabilityStore.find_authorizing(agent_id, uri)
    assert {:ok, :pending_approval, second} = authorize(agent_id, uri, grant)
    assert_received {:asked, ^second, _attrs}
    refute_received {:asked, _request_id, _attrs}

    assert {:ok, :pending_approval, third} =
             Security.authorize(agent_id, uri, :execute,
               verify_identity: false,
               session_id: grant.session_id
             )

    assert_received {:asked, ^third, %{metadata: %{gate: :capability_constraint}}}
  end

  test "security regression: what the policy asks about or refuses is not stored as granted",
       %{
         agent_id: agent_id,
         uri: uri
       } do
    # An ordinary grant, so the kernel alone would say yes.
    {:ok, grant} = Security.grant_fixture(principal: agent_id, resource: uri)
    ask_through_router()
    put_env(:arbor_capabilities, :event_log_adapter, Log)

    set_rules(agent_id, %{"arbor://fs/read" => :ask})
    assert {:ok, :pending_approval, request_id} = authorize(agent_id, uri, grant)
    assert_received {:asked, ^request_id, _attrs}
    assert_received {:stored, :authorization_pending, %{proposal_id: ^request_id}}

    put_env(:arbor_trust, :policy_module, BlockPolicy)
    assert {:error, :policy_denied} = authorize(agent_id, uri, grant)
    assert_received {:stored, :authorization_denied, %{reason: ":policy_denied"}}

    refute_received {:stored, :authorization_granted, _data}
  end

  test "security regression: what is refused before the kernel is asked is stored as well",
       %{
         agent_id: agent_id,
         note: note,
         uri: uri
       } do
    put_env(:arbor_capabilities, :event_log_adapter, Log)
    opts = [verify_identity: false, file_path: note]

    # The agent holds no grant, and nobody signed a request for one.
    assert {:error, :unauthorized} = Trust.authorize(agent_id, "arbor://fs/read", :read, opts)

    # The record names the file, not only the kind of access.
    assert_received {:stored, :authorization_denied, refused}
    assert %{principal_id: ^agent_id, resource_uri: ^uri, reason: ":unauthorized"} = refused

    # A path that leads out of the workspace has no address.
    opts = [verify_identity: false, workspace: Path.dirname(note), file_path: "../other.txt"]
    assert {:error, reason} = Trust.authorize(agent_id, "arbor://fs/read", :read, opts)
    assert_received {:stored, :authorization_denied, refused}
    assert %{principal_id: ^agent_id, resource_uri: "arbor://fs/read"} = refused
    assert refused.reason == inspect(reason)

    refute_received {:stored, _type, _data}
  end

  test "security regression: a grant under :ask that is blocked by now leaves a record",
       %{
         agent_id: agent_id,
         uri: uri
       } = context do
    set_rules(agent_id, %{"arbor://fs/read" => :ask})
    grant = request!(context, uri)
    put_env(:arbor_trust, :policy_module, BlockPolicy)
    put_env(:arbor_capabilities, :event_log_adapter, Log)

    assert {:error, :policy_denied} = authorize(agent_id, uri, grant)
    assert_received {:stored, :authorization_denied, refused}
    assert %{principal_id: ^agent_id, resource_uri: ^uri, reason: ":policy_denied"} = refused
    refute_received {:stored, _type, _data}
  end

  test "nobody is asked about a use that the policy denies by now",
       %{
         agent_id: agent_id,
         uri: uri
       } = context do
    set_rules(agent_id, %{"arbor://fs/read" => :ask})
    ask_through_router()

    assert {:ok, :pending_approval, _request_id} =
             Trust.authorize(agent_id, uri, :execute, grant_opts(context, uri))

    assert_received {:asked, _request_id, _attrs}
    {:ok, grant} = CapabilityStore.find_authorizing(agent_id, uri)

    # The grant outlives a change that no profile update announces.
    put_env(:arbor_trust, :policy_module, BlockPolicy)

    assert {:error, :policy_denied} = authorize(agent_id, uri, grant)
    refute_received {:asked, _request_id, _attrs}
  end

  test "security regression: grants minted under :ask before they were marked are revoked", %{
    agent_id: agent_id,
    actor_authority: actor_authority
  } do
    uri = "arbor://memory/recall"
    set_rules(agent_id, %{uri => :ask})

    {:ok, unmarked} =
      Security.grant(
        principal: agent_id,
        resource: uri,
        delegation_depth: 0,
        metadata: %{source: :trust_policy_enforcer, mode: :ask},
        actor_authority: actor_authority
      )

    assert {:ok, 1} =
             Arbor.Trust.PolicyEnforcer.sync_capabilities(agent_id,
               actor_authority: actor_authority
             )

    assert {:error, :not_found} = TestCapabilityMutation.get_capability(unmarked.id)
  end

  test "the mark follows the rule in both directions",
       %{
         agent_id: agent_id,
         note: note,
         uri: uri
       } = context do
    set_rules(agent_id, %{"arbor://fs/read" => :ask})
    asked = request!(context, uri)

    # An unrelated change leaves the grant alone.
    set_rules(agent_id, %{"arbor://fs/read" => :ask, "arbor://memory/recall" => :auto})
    assert {:ok, 0} = CapabilityGrantOwner.sync(agent_id, :profile_updated)
    assert {:ok, ^asked} = TestCapabilityMutation.get_capability(asked.id)

    set_rules(agent_id, %{"arbor://fs/read" => :auto})
    assert {:ok, 0} = CapabilityGrantOwner.sync(agent_id, :profile_updated)
    assert {:error, :not_found} = TestCapabilityMutation.get_capability(asked.id)

    assert {:ok, :authorized} =
             Trust.authorize(agent_id, uri, :execute, grant_opts(context, uri))

    {:ok, unattended} = CapabilityStore.find_authorizing(agent_id, uri)
    assert {:ok, ^note} = FileGuard.authorize(agent_id, note, :read)

    set_rules(agent_id, %{"arbor://fs/read" => :ask})
    assert {:ok, 0} = CapabilityGrantOwner.sync(agent_id, :profile_updated)
    assert {:error, :not_found} = TestCapabilityMutation.get_capability(unattended.id)

    _asked_again = request!(context, uri)
    assert {:error, :approval_required} = FileGuard.authorize(agent_id, note, :read)
  end

  # The grant is recorded as :ask because of its risk profile. The rule still says
  # :auto, and that is what decides.
  test "an explicit :auto rule on a high-risk address still runs unattended",
       %{
         agent_id: agent_id
       } = context do
    uri = "arbor://agent/create"
    put_env(:arbor_trust, :policy_module, AutoPolicy)

    assert {:ok, :authorized} = Trust.authorize(agent_id, uri, :execute, grant_opts(context, uri))
    {:ok, grant} = CapabilityStore.find_authorizing(agent_id, uri)
    assert grant.metadata[:mode] == :ask
    refute grant.constraints[:requires_approval]

    assert {:ok, :authorized} = authorize(agent_id, uri, grant)
    assert {:ok, 0} = CapabilityGrantOwner.sync(agent_id, :profile_updated)
    assert {:ok, ^grant} = TestCapabilityMutation.get_capability(grant.id)
  end

  test "a grant that an operator adds later is not hidden by the marked one",
       %{
         agent_id: agent_id,
         note: note,
         uri: uri,
         actor_authority: actor_authority
       } = context do
    set_rules(agent_id, %{"arbor://fs/read" => :ask})
    _marked = request!(context, uri)

    {:ok, _explicit} =
      Security.grant(principal: agent_id, resource: uri, actor_authority: actor_authority)

    assert {:ok, :authorized} = Security.authorize(agent_id, uri, :read, verify_identity: false)
    assert {:ok, ^note} = FileGuard.authorize(agent_id, note, :read)
  end

  test "permits?/4 and denied?/3 know the rules, the mark and a running approval, and ask nobody",
       %{agent_id: agent_id, note: note, uri: uri} do
    ask_through_router()
    {:ok, digest} = ApprovalReceipts.argument_digest(%{"path" => note})

    for {mode, permitted, denied} <- [
          {:auto, true, false},
          {:ask, false, false},
          {:block, false, true}
        ] do
      set_rules(agent_id, %{"arbor://fs/read" => mode})
      plain = held(agent_id, uri, %{})
      marked = held(agent_id, uri, %{requires_approval: true})

      assert {mode, Trust.permits?(plain, agent_id, uri)} == {mode, permitted}
      assert {mode, Trust.permits?(marked, agent_id, uri)} == {mode, false}
      assert {mode, Trust.denied?(agent_id, uri)} == {mode, denied}

      {:ok, receipt} = TestApprovalReceipts.issue(agent_id, uri, :execute, digest, "irq_permits")

      ApprovalReceipts.run_approved(receipt, agent_id, uri, :execute, digest, fn ->
        assert {mode, Trust.permits?(marked, agent_id, uri)} == {mode, not denied}
        refute Trust.permits?(marked, agent_id, uri <> ".other")
      end)
    end

    refute_received {:asked, _request_id, _attrs}

    put_env(:arbor_trust, :approval_guard_enabled, false)
    assert Trust.permits?(held(agent_id, uri, %{}), agent_id, uri)
    refute Trust.permits?(held(agent_id, uri, %{requires_approval: true}), agent_id, uri)
    refute Trust.denied?(agent_id, uri)
  end

  defp held(agent_id, uri, constraints) do
    {:ok, capability} =
      Arbor.Contracts.Security.Capability.new(
        principal_id: agent_id,
        resource_uri: uri,
        constraints: constraints
      )

    capability
  end

  # Asks for the resource once, unapproved, and returns the grant that this left.
  defp request!(%{agent_id: agent_id} = context, uri) do
    assert {:error, :escalation_disabled} =
             Trust.authorize(agent_id, uri, :execute, grant_opts(context, uri))

    assert {:ok, grant} = CapabilityStore.find_authorizing(agent_id, uri)
    assert grant.metadata[:source] == :trust_policy_enforcer
    grant
  end

  defp grant_opts(%{identity: identity, actor_authority: actor_authority}, uri) do
    authorize_opts_with_grant!(
      [verify_identity: false, actor_authority: actor_authority],
      identity,
      uri
    )
  end

  defp authorize(agent_id, uri, grant, opts \\ []) do
    Trust.authorize(
      agent_id,
      uri,
      :execute,
      [verify_identity: false, session_id: grant.session_id] ++ opts
    )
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
    if Process.whereis(module), do: :ok, else: start_supervised!({module, opts})
  end
end
