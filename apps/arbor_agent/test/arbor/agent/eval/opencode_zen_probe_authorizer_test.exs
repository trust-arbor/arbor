defmodule Arbor.Agent.Eval.OpenCodeZenProbeAuthorizerTest do
  use ExUnit.Case, async: false

  alias Arbor.Agent.Eval.OpenCodeZenProbeAuthorizer, as: Authorizer
  alias Arbor.Contracts.Security.SignedRequest
  alias Arbor.Security

  @moduletag :security_regression
  @probe_uri "arbor://llm/opencode_zen/probe"
  @ttl_ms 30_000
  @ids ["opencode-zen-free", "opencode-zen-fast"]

  setup do
    env = [
      {:arbor_agent, :opencode_zen_probe_session_ttl_ms},
      {:arbor_capabilities, :allow_local_human_identity},
      {:arbor_capabilities, :oidc},
      {:arbor_capabilities, :identity_verification},
      {:arbor_capabilities, :capability_signing_required},
      {:arbor_capabilities, :uri_registry_enforcement}
    ]

    previous = Map.new(env, fn {app, key} -> {{app, key}, Application.fetch_env(app, key)} end)

    Application.put_env(:arbor_agent, :opencode_zen_probe_session_ttl_ms, @ttl_ms)
    Application.put_env(:arbor_capabilities, :allow_local_human_identity, true)
    Application.delete_env(:arbor_capabilities, :oidc)
    Application.put_env(:arbor_capabilities, :identity_verification, true)
    Application.put_env(:arbor_capabilities, :capability_signing_required, true)
    Application.put_env(:arbor_capabilities, :uri_registry_enforcement, true)

    on_exit(fn ->
      Enum.each(previous, fn
        {{app, key}, {:ok, value}} -> Application.put_env(app, key, value)
        {{app, key}, :error} -> Application.delete_env(app, key)
      end)
    end)

    :ok
  end

  test "canonical request binds the owner, candidate set, and explicit TTL" do
    assert {:ok, payload} = Authorizer.request_payload(self(), @ids)
    assert String.starts_with?(payload, @probe_uri <> "/request/")

    assert {:ok, ^payload} =
             Authorizer.request_payload(self(), ["opencode-zen-fast", "opencode-zen-free"])

    assert {:ok, ^payload} =
             Authorizer.request_payload(self(), [
               "opencode-zen-fast",
               "opencode-zen-free",
               "opencode-zen-fast"
             ])

    other_owner = spawn(fn -> Process.sleep(:infinity) end)

    try do
      assert {:ok, other_payload} = Authorizer.request_payload(other_owner, @ids)
      refute payload == other_payload
    after
      Process.exit(other_owner, :kill)
    end

    assert {:ok, other_ids_payload} = Authorizer.request_payload(self(), ["opencode-zen-free"])
    refute payload == other_ids_payload

    Application.put_env(:arbor_agent, :opencode_zen_probe_session_ttl_ms, @ttl_ms + 1)
    assert {:ok, other_ttl_payload} = Authorizer.request_payload(self(), @ids)
    refute payload == other_ttl_payload
  end

  test "invalid candidate IDs or missing explicit TTL fail before a session is authorized" do
    for invalid <- [
          [],
          [""],
          [" leading"],
          ["trailing "],
          ["line\nfeed"],
          ["line\u0085feed"],
          ["line\u2028feed"],
          ["line\u2029feed"],
          [<<255>>],
          [String.duplicate("x", 513)],
          List.duplicate("valid", 33),
          [42]
        ] do
      assert {:error, _} = Authorizer.request_payload(self(), invalid)
    end

    for invalid <- [nil, 0, -1, "30000", 2_147_483_648] do
      case invalid do
        nil -> Application.delete_env(:arbor_agent, :opencode_zen_probe_session_ttl_ms)
        value -> Application.put_env(:arbor_agent, :opencode_zen_probe_session_ttl_ms, value)
      end

      assert {:error, _} = Authorizer.request_payload(self(), @ids)
      assert {:error, _} = Authorizer.authorize_probe_session(self(), @ids, %{})
    end
  end

  test "an active human owner with one literal ordinary grant and signed request is admitted once" do
    human = human_fixture!()
    cap = grant!(@probe_uri, human.principal)
    evidence = evidence!(human, @ids)

    assert {:ok, %{ttl_ms: @ttl_ms}} =
             Authorizer.authorize_probe_session(self(), @ids, evidence)

    assert {:error, _} = Authorizer.authorize_probe_session(self(), @ids, evidence)
    assert cap.resource_uri == @probe_uri
  end

  test "a covering grant or a scoped exact grant cannot stand in for an exact unscoped grant" do
    human = human_fixture!()
    broad = grant!("arbor://llm/opencode_zen/*", human.principal)
    evidence = evidence!(human, @ids)

    assert Security.capability_authorizes?(broad, @probe_uri)
    assert {:error, _} = Authorizer.authorize_probe_session(self(), @ids, evidence)

    _scoped = grant!(@probe_uri, human.principal, session_id: "session_unrelated")
    fresh = evidence!(human, @ids)
    assert {:error, _} = Authorizer.authorize_probe_session(self(), @ids, fresh)
  end

  test "caller PID, principal, payload, and live exact grant are all required" do
    human = human_fixture!()
    cap = grant!(@probe_uri, human.principal)
    evidence = evidence!(human, @ids)
    other_owner = spawn(fn -> Process.sleep(:infinity) end)

    try do
      assert {:error, _} = Authorizer.authorize_probe_session(other_owner, @ids, evidence)
    after
      Process.exit(other_owner, :kill)
    end

    assert {:error, _} =
             Authorizer.authorize_probe_session(self(), @ids, %{
               evidence
               | principal_id: "human_" <> String.duplicate("a", 32)
             })

    assert {:error, _} =
             Authorizer.authorize_probe_session(self(), @ids, %{
               evidence
               | principal_id: "agent_" <> String.duplicate("a", 32)
             })

    assert {:error, _} =
             Authorizer.authorize_probe_session(self(), ["different-candidate"], evidence)

    assert {:error, _} =
             Authorizer.authorize_probe_session(
               self(),
               @ids,
               Map.delete(evidence, :signed_request)
             )

    fresh = evidence!(human, @ids)
    stale = %{fresh.signed_request | timestamp: DateTime.add(DateTime.utc_now(), -3600)}

    stale = %{
      stale
      | signature:
          :crypto.sign(
            :eddsa,
            :none,
            SignedRequest.signing_payload(stale),
            [human.private_key, :ed25519]
          )
    }

    assert {:error, _} =
             Authorizer.authorize_probe_session(self(), @ids, %{fresh | signed_request: stale})

    :ok = Security.revoke_fixture(cap.id)
    assert {:error, _} = Authorizer.authorize_probe_session(self(), @ids, evidence!(human, @ids))
  end

  test "a suspended human cannot open a session with a previously signed request" do
    human = human_fixture!()
    _cap = grant!(@probe_uri, human.principal)
    evidence = evidence!(human, @ids)

    assert :ok = Security.suspend_identity_fixture(human.principal)
    assert {:error, _} = Authorizer.authorize_probe_session(self(), @ids, evidence)
  end

  defp human_fixture! do
    claims = [
      user: "probe-#{System.unique_integer([:positive])}",
      host: "opencode-zen-probe.test"
    ]

    principal = Security.local_human_principal_id(claims)
    {public_key, private_key} = :crypto.generate_key(:eddsa, :ed25519)

    {:ok, registration_payload} =
      Security.local_human_registration_request_payload(principal, public_key)

    {:ok, registration_proof} = SignedRequest.sign(registration_payload, principal, private_key)

    assert {:ok, _identity, :created} =
             Security.register_local_human_identity(public_key, registration_proof, claims)

    :ok = Security.store_signing_key_fixture(principal, private_key)

    {:ok, acquisition_proof} =
      Security.build_signing_authority_acquisition_proof(
        principal,
        private_key,
        purpose: :session
      )

    {:ok, authority} = Security.open_signing_authority(acquisition_proof)

    on_exit(fn ->
      _ = Security.close_signing_authority(authority)
      _ = Security.delete_signing_key_fixture(principal)
      _ = Security.deregister_identity_fixture(principal)
    end)

    %{principal: principal, authority: authority, private_key: private_key}
  end

  defp grant!(resource, principal, opts \\ []) do
    assert {:ok, cap} =
             Security.grant_fixture([principal: principal, resource: resource] ++ opts)

    on_exit(fn -> _ = Security.revoke_fixture(cap.id) end)
    cap
  end

  defp evidence!(human, ids) do
    {:ok, payload} = Authorizer.request_payload(self(), ids)
    {:ok, signed_request} = Security.sign_with_authority(human.authority, payload)

    %{
      principal_id: human.principal,
      authority: human.authority,
      signed_request: signed_request
    }
  end
end
