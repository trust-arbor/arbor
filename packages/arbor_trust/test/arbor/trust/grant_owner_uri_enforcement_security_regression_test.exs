defmodule Arbor.Trust.GrantOwnerUriEnforcementSecurityRegressionTest do
  @moduledoc """
  Before it starts work, the grant owner asks `Arbor.Security.authorize/4` whether
  it holds its one right. That check also looks the address up in the URI registry.

  From 2026-10-07 to 2026-12-23 the registry did not know the address. An install
  that enforces the registry, as dev and prod do, kept even a correctly provisioned
  owner dormant. Arbor then refused every permission a trust profile would have
  asked a person about, and asked nobody. The test suites turn enforcement off, so
  they did not see it.
  """

  use ExUnit.Case, async: false
  @moduletag :fast

  alias Arbor.Contracts.Security.Identity
  alias Arbor.Security.CapabilityStore
  alias Arbor.Trust
  alias Arbor.Trust.PolicyEnforcer

  import Arbor.Trust.TestHelpers,
    only: [
      actor_authority!: 0,
      ensure_provisioned_grant_owner!: 0,
      authorize_opts_with_grant!: 3
    ]

  setup do
    :ok = ensure_provisioned_grant_owner!()

    for {app, key, value} <- [
          {:arbor_capabilities, :uri_registry_enforcement, true},
          {:arbor_trust, :policy_enforcer_enabled, true},
          {:arbor_trust, :approval_guard_enabled, true}
        ] do
      previous = Application.fetch_env(app, key)
      Application.put_env(app, key, value)

      on_exit(fn ->
        case previous do
          {:ok, original} -> Application.put_env(app, key, original)
          :error -> Application.delete_env(app, key)
        end
      end)
    end

    {:ok, identity} = Identity.generate(name: "uri-enforcement")
    :ok = Arbor.Security.register_identity_fixture(identity)
    on_exit(fn -> _ = Arbor.Security.deregister_identity_fixture(identity.agent_id) end)
    {:ok, _profile} = Trust.create_trust_profile(identity.agent_id)

    %{identity: identity, agent_id: identity.agent_id}
  end

  test "security regression: a provisioned owner starts work while the registry is enforced",
       %{identity: identity, agent_id: agent_id} do
    assert {:error, :unregistered_uri} =
             Arbor.Security.UriRegistry.validate("arbor://not_registered/x")

    assert {:ok, %{state: :ready, reason: nil, principal_id: owner_id}} =
             Trust.restart_capability_grant_owner()

    set_rules(agent_id, %{"arbor://fs/read" => :auto})
    uri = "arbor://fs/read/uri-enforcement/note.txt"
    {_identity, actor_authority} = actor_authority!()

    opts =
      authorize_opts_with_grant!(
        [verify_identity: false, actor_authority: actor_authority],
        identity,
        uri
      )

    assert {:ok, :authorized} = Trust.authorize(agent_id, uri, :read, opts)
    assert {:ok, minted} = CapabilityStore.find_authorizing(agent_id, uri)
    assert minted.metadata["granter_id"] == owner_id
  end

  # The owner may grant anything to anybody, so what policy lets it mint is the
  # only limit. No rule may turn that into the right to grant.
  test "security regression: no trust rule makes a security right mintable", %{agent_id: agent_id} do
    for rules <- [%{"arbor://security" => :auto}, %{"arbor://security/grant" => :allow}] do
      set_rules(agent_id, rules)

      for uri <- [
            "arbor://security/grant/#{agent_id}",
            "arbor://security/grant/**",
            "arbor://security/revoke/#{agent_id}",
            "arbor://security/identity/register",
            "arbor://**"
          ] do
        assert {:error, :unauthorized} = PolicyEnforcer.grant_spec(agent_id, uri)
        refute PolicyEnforcer.mintable?(agent_id, uri)
      end
    end
  end

  defp set_rules(agent_id, rules) do
    {:ok, _profile} =
      Trust.Store.update_profile(agent_id, fn profile ->
        %{profile | baseline: :ask, rules: rules}
      end)
  end
end
