for fixture <- ["approval_answer_fixture", "recording_event_log_adapter"] do
  Code.require_file(
    Path.expand(
      "../../../../../packages/arbor_capabilities/test/support/#{fixture}.ex",
      __DIR__
    )
  )
end

defmodule Arbor.Consensus.OverrideProofSecurityRegressionTest do
  @moduledoc """
  Overriding a council vote takes proof of who is asking. The name of an
  administrator is not proof.

  Everybody named here holds the capabilities for an override unless the test
  says otherwise, so a refusal comes from the proof and not from a missing grant.
  """
  use ExUnit.Case, async: false

  @moduletag :fast
  @moduletag :security_regression

  alias Arbor.Consensus
  alias Arbor.Consensus.TestHelpers
  alias Arbor.Contracts.Consensus.Proposal
  alias Arbor.Contracts.Security.{Identity, SignedRequest}
  alias Arbor.Security
  alias Arbor.Security.TestSupport.ApprovalAnswerFixture, as: Fixture
  alias Arbor.Security.TestSupport.RecordingEventLogAdapter, as: Log

  defmodule ApprovalRequests do
    @moduledoc false
    def submit(_proposal, _opts) do
      send(self(), :approval_requested)
      {:ok, "prop_waiting"}
    end
  end

  @required {:error, {:unauthorized, :override_proof_required}}
  @invalid {:error, {:unauthorized, :override_proof_invalid}}

  @admin_uri "arbor://consensus/admin"
  @override_uris [
    "arbor://consensus/force_approve",
    "arbor://consensus/force_reject",
    @admin_uri
  ]

  setup do
    fixture = Fixture.setup!()

    {_pid, server} =
      TestHelpers.start_test_coordinator(
        evaluator_backend: TestHelpers.SlowBackend,
        config: [evaluation_timeout_ms: 60_000]
      )

    grant_override!(fixture.human_id)

    ctx = %{
      server: server,
      admin: admin!(),
      person: fixture.human_id,
      token: fixture.token
    }

    Map.put(ctx, :id, submit!(ctx))
  end

  describe "without proof" do
    test "security regression: naming an administrator does not override a vote", ctx do
      for operation <- [:approve, :reject], name <- [ctx.admin.agent_id, ctx.person] do
        assert override(ctx, operation, name, []) == @required
      end

      assert_undecided(ctx, ctx.id)
    end

    test "security regression: the contract callbacks refuse a bare name" do
      admin = admin!().agent_id

      {:ok, id} =
        Consensus.submit_proposal_for_consensus_evaluation(
          %{proposer: "agent_x", topic: :code_modification, description: unique("callback")},
          []
        )

      assert Consensus.force_approve_proposal_by_authority(id, admin) == @required
      assert Consensus.force_reject_proposal_by_authority(id, admin) == @required
    end

    test "security regression: a direct message to the Coordinator does not override", ctx do
      name = ctx.admin.agent_id
      token_of_another = [session_token: ctx.token]

      for operation <- [:force_approve, :force_reject] do
        assert GenServer.call(ctx.server, {operation, ctx.id, name}) == @required
        assert GenServer.call(ctx.server, {operation, ctx.id, name, []}) == @required
        assert GenServer.call(ctx.server, {operation, ctx.id, name, token_of_another}) == @invalid
      end

      assert_undecided(ctx, ctx.id)
    end
  end

  describe "a signed request" do
    test "is signed over a payload that names the operation and the proposal" do
      assert Consensus.override_payload(:approve, "prop_1") ==
               ~s(["arbor.consensus.override.v1","approve","prop_1"])

      assert Consensus.override_payload(:reject, "prop_1") ==
               ~s(["arbor.consensus.override.v1","reject","prop_1"])
    end

    test "overrides the vote and is recorded under the name of its signer", ctx do
      assert :ok = override(ctx, :approve, ctx.admin, signed(ctx.admin, "approve", ctx.id))
      assert {:ok, :approved} = Consensus.get_status(ctx.id, ctx.server)

      assert {:ok, %{override: true, approver: approver}} =
               Consensus.get_decision(ctx.id, ctx.server)

      assert approver == ctx.admin.agent_id

      other = submit!(ctx)

      assert :ok =
               override(ctx, :reject, ctx.admin, signed(ctx.admin, "reject", other), other)

      assert {:ok, :rejected} = Consensus.get_status(other, ctx.server)

      assert {:ok, %{override: true, rejector: rejector}} =
               Consensus.get_decision(other, ctx.server)

      assert rejector == ctx.admin.agent_id
    end

    test "security regression: works once", ctx do
      proof = signed(ctx.admin, "approve", ctx.id)

      assert :ok = override(ctx, :approve, ctx.admin, proof)
      assert override(ctx, :approve, ctx.admin, proof) == @invalid
    end

    test "security regression: does not cover another proposal", ctx do
      other = submit!(ctx)
      proof = signed(ctx.admin, "approve", ctx.id)

      assert override(ctx, :approve, ctx.admin, proof, other) == @invalid
      assert_undecided(ctx, other)

      # The refusal was about the proposal: the request still works where it belongs.
      assert :ok = override(ctx, :approve, ctx.admin, proof)
    end

    test "security regression: does not cover a proposal submitted under a used id", ctx do
      {:ok, original} = Consensus.get_proposal(ctx.id, ctx.server)

      assert {:error, :duplicate_proposal} =
               Consensus.submit(
                 %{
                   id: ctx.id,
                   proposer: "agent_x",
                   topic: :code_modification,
                   description: unique("something else")
                 },
                 server: ctx.server
               )

      assert {:ok, ^original} = Consensus.get_proposal(ctx.id, ctx.server)
    end

    test "security regression: does not cover the other operation", ctx do
      proof = signed(ctx.admin, "approve", ctx.id)

      assert override(ctx, :reject, ctx.admin, proof) == @invalid
      assert_undecided(ctx, ctx.id)

      assert :ok = override(ctx, :approve, ctx.admin, proof)
    end

    test "security regression: does not cover another administrator", ctx do
      other_admin = admin!()
      proof = signed(ctx.admin, "approve", ctx.id)

      assert override(ctx, :approve, other_admin, proof) == @invalid
      assert_undecided(ctx, ctx.id)

      assert :ok = override(ctx, :approve, ctx.admin, proof)
    end

    test "security regression: must be signed with the key of its principal", ctx do
      stranger = agent!()
      forged = signed(%{ctx.admin | private_key: stranger.private_key}, "approve", ctx.id)

      assert override(ctx, :approve, ctx.admin, forged) == @invalid
      assert_undecided(ctx, ctx.id)
    end

    test "security regression: must be recent", ctx do
      two_minutes_ago = DateTime.add(DateTime.utc_now(), -120, :second)
      old = signed(ctx.admin, "approve", ctx.id, two_minutes_ago)

      assert override(ctx, :approve, ctx.admin, old) == @invalid
      assert_undecided(ctx, ctx.id)
    end

    test "security regression: a request signed for something else is no proof", ctx do
      for payload <- [@admin_uri, ctx.id, "approve", Jason.encode!(["approve", ctx.id])] do
        {:ok, request} =
          SignedRequest.sign(payload, ctx.admin.agent_id, ctx.admin.private_key)

        assert override(ctx, :approve, ctx.admin, signed_request: request) == @invalid
      end

      assert_undecided(ctx, ctx.id)
    end

    test "proves the signer, who still needs the capability", ctx do
      stranger = agent!()
      Fixture.grant!(stranger.agent_id, "arbor://consensus/force_approve")

      assert {:error, {:unauthorized, :consensus_admin_required}} =
               override(ctx, :approve, stranger, signed(stranger, "approve", ctx.id))

      assert_undecided(ctx, ctx.id)
    end

    test "does not stand in for the approval that a grant asks for", ctx do
      careful = agent!()
      Fixture.grant!(careful.agent_id, "arbor://consensus/force_approve")
      Fixture.grant!(careful.agent_id, @admin_uri, constraints: %{requires_approval: true})

      assert {:error, {:unauthorized, :pending_approval}} =
               override(ctx, :approve, careful, signed(careful, "approve", ctx.id))

      assert_undecided(ctx, ctx.id)
    end

    test "is refused once its signer is suspended", ctx do
      proof = signed(ctx.admin, "approve", ctx.id)
      assert :ok = Arbor.Security.TestIdentityMutation.suspend(ctx.admin.agent_id)

      assert {:error, {:unauthorized, _reason}} = override(ctx, :approve, ctx.admin, proof)
      assert_undecided(ctx, ctx.id)
    end
  end

  describe "a person's session" do
    test "overrides the vote and is recorded under the name of the person", ctx do
      assert :ok = override(ctx, :approve, ctx.person, session_token: ctx.token)
      assert {:ok, %{approver: approver}} = Consensus.get_decision(ctx.id, ctx.server)
      assert approver == ctx.person

      other = submit!(ctx)
      assert :ok = override(ctx, :reject, ctx.person, [session_token: ctx.token], other)
      assert {:ok, %{rejector: rejector}} = Consensus.get_decision(other, ctx.server)
      assert rejector == ctx.person
    end

    test "security regression: is too old after five minutes", ctx do
      old = [session_token: opened_earlier(ctx.token, 301)]

      assert override(ctx, :approve, ctx.person, old) == @invalid
      assert_undecided(ctx, ctx.id)

      recent = [session_token: opened_earlier(ctx.token, 240)]
      assert :ok = override(ctx, :approve, ctx.person, recent)
    end

    test "security regression: does not cover another person or an agent", ctx do
      somebody_else = Fixture.human!()
      grant_override!(somebody_else)

      for name <- [somebody_else, ctx.admin.agent_id] do
        assert override(ctx, :approve, name, session_token: ctx.token) == @invalid
      end

      assert_undecided(ctx, ctx.id)
    end

    test "security regression: is no proof once the person logged out", ctx do
      assert :ok = Security.revoke_human_session(ctx.person, ctx.token)

      assert override(ctx, :approve, ctx.person, session_token: ctx.token) == @invalid
      assert_undecided(ctx, ctx.id)
    end

    test "security regression: a token that is none, or is for one conversation, is refused",
         ctx do
      {:ok, conversation} =
        Arbor.Security.SessionToken.generate_conversation_fixture(ctx.person, "agent_x")

      for token <- ["forged", "", nil, :token, conversation] do
        assert override(ctx, :approve, ctx.person, session_token: token) == @invalid
      end

      assert_undecided(ctx, ctx.id)
    end

    test "proves the person, who still needs the capability", ctx do
      visitor = Fixture.human!()
      Fixture.grant!(visitor, "arbor://consensus/force_approve")
      {:ok, token} = Arbor.Security.SessionToken.generate(visitor)

      assert {:error, {:unauthorized, :consensus_admin_required}} =
               override(ctx, :approve, visitor, session_token: token)

      assert_undecided(ctx, ctx.id)
    end
  end

  describe "the names and the proof" do
    test "security regression: a second name is not recorded", ctx do
      other_admin = admin!().agent_id
      proof = signed(ctx.admin, "approve", ctx.id)

      for {caller, approver} <- [
            {ctx.admin.agent_id, other_admin},
            {other_admin, ctx.admin.agent_id}
          ] do
        assert Consensus.authorize_force_approve(
                 caller,
                 ctx.id,
                 approver,
                 [server: ctx.server] ++ proof
               ) == @invalid

        assert Consensus.authorize_force_reject(
                 caller,
                 ctx.id,
                 approver,
                 [server: ctx.server] ++ signed(ctx.admin, "reject", ctx.id)
               ) == @invalid
      end

      assert_undecided(ctx, ctx.id)
    end

    test "security regression: two proofs at once are refused", ctx do
      proofs = [session_token: ctx.token] ++ signed(ctx.admin, "approve", ctx.id)

      for name <- [ctx.person, ctx.admin.agent_id] do
        assert override(ctx, :approve, name, proofs) == @invalid
      end

      assert override(ctx, :approve, ctx.person,
               session_token: ctx.token,
               session_token: ctx.token
             ) ==
               @invalid

      assert_undecided(ctx, ctx.id)
    end
  end

  describe "a force_approve or force_reject grant whose use has to be approved" do
    setup do
      previous =
        for {key, value} <- [
              consensus_escalation_enabled: true,
              consensus_module: ApprovalRequests,
              use_interaction_router_for_approval: false
            ] do
          before = Application.fetch_env(:arbor_capabilities, key)
          Application.put_env(:arbor_capabilities, key, value)
          {key, before}
        end

      on_exit(fn ->
        Enum.each(previous, fn
          {key, {:ok, value}} -> Application.put_env(:arbor_capabilities, key, value)
          {key, :error} -> Application.delete_env(:arbor_capabilities, key)
        end)
      end)

      careful = agent!()
      Fixture.grant!(careful.agent_id, @admin_uri)

      for uri <- @override_uris -- [@admin_uri],
          do: Fixture.grant!(careful.agent_id, uri, constraints: %{requires_approval: true})

      {:ok, careful: careful}
    end

    test "is refused with the id of the approval request", ctx do
      for operation <- [:approve, :reject] do
        proof = signed(ctx.careful, to_string(operation), ctx.id)

        assert {:error, {:unauthorized, {:pending_approval, "prop_waiting"}}} =
                 override(ctx, operation, ctx.careful, proof)

        assert_received :approval_requested
      end

      assert_undecided(ctx, ctx.id)
    end

    test "security regression: a bare name does not start an approval request", ctx do
      for operation <- [:approve, :reject],
          do: assert(override(ctx, operation, ctx.careful, []) == @required)

      refute_received :approval_requested
    end
  end

  # The checks inside the Coordinator record nothing. Before, a try to override a vote or
  # to answer for a person was only a line in the node's log.
  describe "what is refused" do
    setup do
      previous = Application.fetch_env(:arbor_capabilities, :event_log_adapter)
      Log.setup()
      Application.put_env(:arbor_capabilities, :event_log_adapter, Log)

      on_exit(fn ->
        case previous do
          {:ok, adapter} -> Application.put_env(:arbor_capabilities, :event_log_adapter, adapter)
          :error -> Application.delete_env(:arbor_capabilities, :event_log_adapter)
        end
      end)
    end

    test "security regression: is stored once, under the name that was given", ctx do
      stranger = agent!()
      Fixture.grant!(stranger.agent_id, "arbor://consensus/force_approve")
      name = ctx.person

      for {attempt, by, uri, reason} <- [
            {fn -> override(ctx, :approve, name, []) end, name, "arbor://consensus/force_approve",
             :override_proof_required},
            {fn -> GenServer.call(ctx.server, {:force_reject, ctx.id, name}) end, name,
             @admin_uri, :override_proof_required},
            {fn -> override(ctx, :reject, name, session_token: "forged") end, name, @admin_uri,
             :override_proof_invalid},
            {fn ->
               override(ctx, :approve, stranger, signed(stranger, "approve", ctx.id))
             end, stranger.agent_id, @admin_uri, :consensus_admin_required}
          ] do
        assert attempt.() == {:error, {:unauthorized, reason}}
        assert refusals() == [{by, uri, inspect(reason)}]
      end

      assert :ok = override(ctx, :approve, name, session_token: ctx.token)
      assert refusals() == []
    end

    test "security regression: is stored once if somebody answers without the right to", ctx do
      id = ask_for_approval!(ctx)
      uri = "arbor://approval/answer/agent_x"

      for proof <- [[], [session_token: ctx.token], [session_token: 1, session_token: 2]] do
        answer = [server: ctx.server] ++ proof

        assert {:error, {:unauthorized, :approval_answer_required}} =
                 Consensus.answer_authorization_request(id, :approve, ctx.person, answer)

        assert refusals() == [{ctx.person, uri, ":approval_answer_required"}]
      end

      # Its submitter named no agent. That must not stop the Coordinator.
      odd = ask_for_approval!(ctx, %{not: "an agent"})

      assert {:error, {:unauthorized, _reason}} =
               Consensus.answer_authorization_request(odd, :approve, ctx.person,
                 server: ctx.server
               )

      assert [{_person, "arbor://approval/answer", _reason}] = refusals()

      Fixture.grant!(ctx.person, "arbor://approval/answer")
      proven = [server: ctx.server, session_token: ctx.token]
      assert :ok = Consensus.answer_authorization_request(id, :approve, ctx.person, proven)
      assert refusals() == []
    end
  end

  test "security regression: a question that no answer can be checked for is not accepted", ctx do
    question = %{proposer: "agent_x", topic: :authorization_request, description: "approval"}
    {:ok, proposal} = Proposal.new(question)

    odd_fields = [metadata: "text", context: [a: 1], target_layer: "4", description: nil]

    for form <- [question, proposal], {key, odd} <- odd_fields do
      assert {:error, :invalid_proposal} =
               Consensus.submit(Map.put(form, key, odd), server: ctx.server)
    end

    assert {:error, :invalid_proposal} = Consensus.submit("text", server: ctx.server)
  end

  test "a call that fails does not hand the proof to the caller's crash log", ctx do
    assert {:error, :coordinator_unavailable} =
             Consensus.force_approve(
               ctx.id,
               ctx.person,
               [session_token: ctx.token],
               :no_such_coordinator
             )
  end

  test "security regression: an administrator named without proof does not answer an approval",
       ctx do
    id = ask_for_approval!(ctx)

    assert {:error, {:unauthorized, :approval_answer_required}} =
             Consensus.answer_authorization_request(id, :approve, ctx.admin.agent_id,
               server: ctx.server
             )

    assert_undecided(ctx, id)
  end

  # Both names are the same one, as an honest caller sends them.
  defp override(ctx, operation, actor, proof, id \\ nil)

  defp override(ctx, operation, %{agent_id: name}, proof, id),
    do: override(ctx, operation, name, proof, id)

  defp override(ctx, :approve, name, proof, id),
    do:
      Consensus.authorize_force_approve(
        name,
        id || ctx.id,
        name,
        [server: ctx.server] ++ proof
      )

  defp override(ctx, :reject, name, proof, id),
    do: Consensus.authorize_force_reject(name, id || ctx.id, name, [server: ctx.server] ++ proof)

  defp ask_for_approval!(ctx, principal_id \\ "agent_x") do
    Consensus.TopicRegistry.register_topic(%{
      topic: :authorization_request,
      min_quorum: :majority,
      match_patterns: ["authorization_request"]
    })

    {:ok, id} =
      Consensus.submit(
        %{
          proposer: unique("agent"),
          topic: :authorization_request,
          description: unique("approval"),
          metadata: %{principal_id: principal_id, resource_uri: "arbor://code/write/exact.ex"}
        },
        server: ctx.server
      )

    id
  end

  # What was refused since the last call.
  defp refusals do
    refused =
      for {:persist_security_event, :authorization_denied, data} <- Log.invocations(),
          do: {data.principal_id, data.resource_uri, data.reason}

    Log.reset()
    refused
  end

  defp assert_undecided(ctx, id) do
    assert {:ok, :evaluating} = Consensus.get_status(id, ctx.server)
    assert {:error, :not_decided} = Consensus.get_decision(id, ctx.server)
  end

  defp submit!(ctx) do
    {:ok, id} =
      Consensus.submit(
        %{proposer: "agent_x", topic: :code_modification, description: unique("proposal")},
        server: ctx.server
      )

    id
  end

  defp admin! do
    identity = agent!()
    grant_override!(identity.agent_id)
    identity
  end

  defp agent! do
    {:ok, identity} = Identity.generate()
    :ok = Security.register_identity_fixture(identity)
    on_exit(fn -> Security.deregister_identity_fixture(identity.agent_id) end)
    identity
  end

  defp grant_override!(principal),
    do: Enum.each(@override_uris, &Fixture.grant!(principal, &1))

  # The payload is written out because its signers build it outside this library too.
  defp signed(identity, operation, id, timestamp \\ DateTime.utc_now()) do
    payload = Jason.encode!(["arbor.consensus.override.v1", operation, id])
    {:ok, request} = SignedRequest.sign(payload, identity.agent_id, identity.private_key)
    request = %{request | timestamp: timestamp}

    signature =
      :crypto.sign(:eddsa, :sha512, SignedRequest.signing_payload(request), [
        identity.private_key,
        :ed25519
      ])

    [signed_request: %{request | signature: signature}]
  end

  # The same session, as if the person had logged in that many seconds earlier.
  defp opened_earlier(token, seconds) do
    {:ok, <<_mac::binary-size(32), bytes::binary>>} = Base.url_decode64(token, padding: false)
    claims = :erlang.binary_to_term(bytes, [:safe])

    bytes =
      :erlang.term_to_binary(%{claims | iat: claims.iat - seconds, exp: claims.exp - seconds})

    secret = Application.fetch_env!(:arbor_capabilities, :session_token_secret)
    Base.url_encode64(:crypto.mac(:hmac, :sha256, secret, bytes) <> bytes, padding: false)
  end

  defp unique(text), do: "#{text} #{System.unique_integer([:positive])}"
end
