defmodule Arbor.Agent.IdentityAliasesTest do
  use ExUnit.Case, async: false
  @moduletag :fast

  alias Arbor.Agent.IdentityAliases

  @manage_resource "arbor://identity/alias/manage"

  defmodule Backend do
    @moduledoc false
    # A JSONFile store that can refuse to change keys with a certain beginning.
    @behaviour Arbor.Contracts.Persistence.Store

    alias Arbor.Security.Store.JSONFile

    def refuse(prefix), do: :persistent_term.put(__MODULE__, prefix)
    def accept, do: :persistent_term.erase(__MODULE__)

    @impl true
    def put(key, value, opts), do: change(key, fn -> JSONFile.put(key, value, opts) end)
    @impl true
    def delete(key, opts), do: change(key, fn -> JSONFile.delete(key, opts) end)
    @impl true
    defdelegate get(key, opts), to: JSONFile
    @impl true
    defdelegate list(opts), to: JSONFile

    defp change(key, fun) do
      refused = :persistent_term.get(__MODULE__, nil)
      if refused && String.starts_with?(key, refused), do: {:error, :refused}, else: fun.()
    end
  end

  test "identity alias data access uses the Persistence Core boundary" do
    {:ok, {_module, chunks}} =
      IdentityAliases
      |> :code.which()
      |> :beam_lib.chunks([:imports])

    imports = Keyword.fetch!(chunks, :imports)

    assert {Arbor.Persistence.Core, :get, 3} in imports
    assert {Arbor.Persistence.Core, :put, 4} in imports
    assert {Arbor.Persistence.Core, :delete, 3} in imports

    refute Enum.any?(imports, fn {module, function, _arity} ->
             module == Arbor.Persistence.BufferedStore and
               function in [:get, :put, :delete]
           end)
  end

  setup_all do
    # Real grants and possession proofs exercise the same signed authority and
    # mutation audit gates as production. These synchronous fixtures restore
    # every temporary setting after the module completes.
    prev_security =
      for key <- [:capability_signing_required, :strict_identity_mode, :identity_verification] do
        {key, Application.get_env(:arbor_capabilities, key)}
      end

    Application.put_env(:arbor_capabilities, :capability_signing_required, true)
    Application.put_env(:arbor_capabilities, :strict_identity_mode, false)
    Application.put_env(:arbor_capabilities, :identity_verification, true)

    on_exit(fn ->
      for {key, value} <- prev_security do
        if is_nil(value),
          do: Application.delete_env(:arbor_capabilities, key),
          else: Application.put_env(:arbor_capabilities, key, value)
      end
    end)

    # arbor_agent's app supervisor doesn't bring up Arbor.Security on test
    # boot — but our M5 fix authorizes against Arbor.Security.CapabilityStore.
    # Start the minimum chain needed for authorize/4 to actually run.
    buffered_store = Arbor.Persistence.BufferedStore

    security_backend =
      Application.get_env(:arbor_capabilities, :storage_backend, Arbor.Security.Store.JSONFile)

    for {name, collection} <- [
          {:arbor_security_capabilities, "capabilities"},
          {:arbor_security_identities, "identities"},
          {:arbor_security_signing_keys, "signing_keys"}
        ] do
      child =
        Supervisor.child_spec(
          {buffered_store,
           name: name, backend: security_backend, write_mode: :sync, collection: collection},
          id: name
        )

      case Supervisor.start_child(Arbor.Security.Supervisor, child) do
        {:ok, _} -> :ok
        {:error, {:already_started, _}} -> :ok
        {:error, _} -> :ok
      end
    end

    for child <- [
          {Arbor.Security.Identity.Registry, []},
          {Arbor.Security.Identity.NonceCache, []},
          {Arbor.Security.SystemAuthority, []},
          {Arbor.Security.Constraint.RateLimiter, []},
          {Arbor.Security.CapabilityStore, []},
          {Arbor.Security.Reflex.Registry, []}
        ] do
      Supervisor.start_child(Arbor.Security.Supervisor, child)
    end

    # IdentityAliases persists into the :arbor_user_config BufferedStore, which
    # isn't part of the test_helper boot sequence. Start it via start_supervised
    # (tied to THIS module — cleaned up when the module finishes) rather than the
    # persistent AppSupervisor. The old AppSupervisor.start_child LEAKED the
    # globally-named process for the rest of the suite, so depending on test order
    # it collided with UserConfigTest's start_supervised! of the same name
    # (:already_started) and made the suite flaky by seed. Both tests are
    # async: false, so they never run concurrently — each owns a clean store.
    start_supervised!(
      Supervisor.child_spec(
        {Arbor.Persistence.BufferedStore,
         name: :arbor_user_config,
         backend: Backend,
         write_mode: :sync,
         ack_mode: :backend,
         collection: "user_config"},
        id: :arbor_user_config
      )
    )

    :ok
  end

  setup do
    # Per-test unique caller / identity ids so we don't collide with sibling
    # tests in the same OS process.
    n = System.unique_integer([:positive])

    %{
      caller: "human_caller_m5_#{n}",
      victim_primary: "human_victim_primary_m5_#{n}",
      victim_secondary: "human_victim_secondary_m5_#{n}",
      attacker_secondary: "human_attacker_alias_m5_#{n}"
    }
  end

  test "security regression: authoritative alias resolver rejects malformed stored mapping", c do
    alias_key = "alias:" <> c.victim_secondary
    on_exit(fn -> Arbor.Persistence.BufferedStore.delete(alias_key, name: :arbor_user_config) end)

    for malformed <- [
          %{unexpected: "corrupt"},
          %{primary_id: c.victim_primary},
          %{primary_id: c.victim_primary, secondary_id: "human_other"}
        ] do
      assert :ok =
               Arbor.Persistence.BufferedStore.put(
                 alias_key,
                 Arbor.Contracts.Persistence.Record.new(alias_key, malformed),
                 name: :arbor_user_config
               )

      assert {:error, :identity_alias_malformed} =
               Arbor.Agent.IdentityAliasResolver.resolve(c.victim_secondary)
    end

    assert :ok = Arbor.Persistence.BufferedStore.delete(alias_key, name: :arbor_user_config)
    assert {:ok, id} = Arbor.Agent.IdentityAliasResolver.resolve(c.victim_secondary)
    assert id == c.victim_secondary
  end

  defp grant_manage_cap(principal) do
    assert {:ok, cap} =
             Arbor.Security.grant_fixture(principal: principal, resource: @manage_resource)

    on_exit(fn -> Arbor.Security.revoke_fixture(cap.id) end)
    cap
  end

  defp registered_principal do
    {:ok, identity} = Arbor.Security.generate_identity()
    :ok = Arbor.Security.register_identity_fixture(identity)
    identity
  end

  defp signed_proof(identity, mutation) do
    {:ok, signed} =
      Arbor.Agent.IdentityAliasProof.sign(
        %{agent_id: identity.agent_id, private_key: identity.private_key},
        mutation
      )

    signed
  end

  defp cleanup_principal(identity, secondary_ids \\ []) do
    Enum.each(List.wrap(secondary_ids), fn secondary ->
      case Arbor.Agent.IdentityAliasProof.sign(
             %{agent_id: identity.agent_id, private_key: identity.private_key},
             {:unlink, secondary}
           ) do
        {:ok, signed} ->
          _ = IdentityAliases.unlink(identity.agent_id, secondary, signed_request: signed)

        _ ->
          :ok
      end
    end)

    _ = Arbor.Security.TestSigningKeys.delete(identity.agent_id)
    _ = Arbor.Security.deregister_identity_fixture(identity.agent_id)
    :ok
  rescue
    _ -> :ok
  catch
    _, _ -> :ok
  end

  describe "link/3" do
    test "security regression (M5): unauthorized caller cannot create an alias",
         %{caller: caller, victim_primary: victim, attacker_secondary: attacker} do
      # M5: pre-fix, IdentityAliases.link/2 checked only self-aliasing and
      # circular alias chains. Anyone who could call it could redirect a
      # victim's OIDC logins to an attacker-controlled identity, then collect
      # whatever capabilities had been granted to the victim's primary id.
      # The fix requires the caller to hold arbor://identity/alias/manage.

      # Caller has NOT been granted manage_resource.
      result = IdentityAliases.link(caller, attacker, victim)

      assert {:error, {:unauthorized_alias_management, _}} = result,
             "Unauthorized caller must NOT be able to link an alias — M5 regression. " <>
               "Got: #{inspect(result)}"

      # And the alias must not have been created — resolve should return self.
      assert IdentityAliases.resolve(attacker) == attacker,
             "Alias persisted despite unauthorized caller — M5 regression"
    end

    test "authorized caller can create an alias",
         %{victim_primary: primary, victim_secondary: secondary} do
      identity = registered_principal()
      caller = identity.agent_id
      grant_manage_cap(caller)

      {link_result, resolved} =
        try do
          result =
            IdentityAliases.link(caller, secondary, primary,
              signed_request: signed_proof(identity, {:link, secondary, primary})
            )

          {result, IdentityAliases.resolve(secondary)}
        after
          cleanup_principal(identity, secondary)
        end

      assert :ok = link_result
      assert resolved == primary
    end

    test "rejects self-aliasing even with manage capability" do
      identity = registered_principal()
      caller = identity.agent_id
      grant_manage_cap(caller)

      result =
        try do
          IdentityAliases.link(caller, "h_x", "h_x",
            signed_request: signed_proof(identity, {:link, "h_x", "h_x"})
          )
        after
          cleanup_principal(identity)
        end

      assert {:error, :cannot_alias_self} = result
    end

    test "rejects linking when the primary is itself an alias",
         %{victim_primary: primary, victim_secondary: secondary} do
      identity = registered_principal()
      caller = identity.agent_id
      grant_manage_cap(caller)

      n = System.unique_integer([:positive])
      root = "human_root_m5_#{n}"

      result =
        try do
          :ok =
            IdentityAliases.link(caller, primary, root,
              signed_request: signed_proof(identity, {:link, primary, root})
            )

          IdentityAliases.link(caller, secondary, primary,
            signed_request: signed_proof(identity, {:link, secondary, primary})
          )
        after
          cleanup_principal(identity, [primary, secondary])
        end

      assert {:error, {:primary_is_alias, ^root}} = result
    end
  end

  describe "unlink/2" do
    test "security regression (M5): unauthorized caller cannot unlink an alias",
         %{caller: caller, victim_primary: primary, victim_secondary: secondary} do
      privileged_identity = registered_principal()
      privileged = privileged_identity.agent_id
      grant_manage_cap(privileged)

      {unlink_result, still_aliased} =
        try do
          :ok =
            IdentityAliases.link(privileged, secondary, primary,
              signed_request: signed_proof(privileged_identity, {:link, secondary, primary})
            )

          assert IdentityAliases.resolve(secondary) == primary

          result = IdentityAliases.unlink(caller, secondary)
          {result, IdentityAliases.resolve(secondary)}
        after
          cleanup_principal(privileged_identity, secondary)
        end

      assert {:error, {:unauthorized_alias_management, _}} = unlink_result,
             "Unauthorized caller must NOT be able to unlink — M5 regression. " <>
               "Got: #{inspect(unlink_result)}"

      assert still_aliased == primary
    end

    test "authorized caller can unlink",
         %{victim_primary: primary, victim_secondary: secondary} do
      identity = registered_principal()
      caller = identity.agent_id
      grant_manage_cap(caller)

      resolved =
        try do
          :ok =
            IdentityAliases.link(caller, secondary, primary,
              signed_request: signed_proof(identity, {:link, secondary, primary})
            )

          :ok =
            IdentityAliases.unlink(caller, secondary,
              signed_request: signed_proof(identity, {:unlink, secondary})
            )

          IdentityAliases.resolve(secondary)
        after
          cleanup_principal(identity, secondary)
        end

      assert resolved == secondary
    end
  end

  describe "a change that cannot be stored" do
    setup c do
      identity = registered_principal()
      grant_manage_cap(identity.agent_id)

      on_exit(fn ->
        Backend.accept()
        cleanup_principal(identity, c.victim_secondary)
      end)

      change = fn mutation ->
        opts = [signed_request: signed_proof(identity, mutation)]
        [operation | args] = Tuple.to_list(mutation)
        apply(IdentityAliases, operation, [identity.agent_id | args] ++ [opts])
      end

      %{change: change, secondary: c.victim_secondary, primary: c.victim_primary}
    end

    test "security regression: a link is not reported as done", c do
      link = {:link, c.secondary, c.primary}

      for refused <- ["alias:", c.primary] do
        Backend.refuse(refused)
        assert {:error, :refused} = c.change.(link)
        assert IdentityAliases.resolve(c.secondary) == c.secondary
      end

      Backend.accept()
      assert :ok = c.change.(link)
      assert IdentityAliases.resolve(c.secondary) == c.primary
      assert IdentityAliases.list_aliases(c.primary) == [c.secondary]
    end

    test "security regression: an unlink is not reported as done", c do
      assert :ok = c.change.({:link, c.secondary, c.primary})

      for refused <- ["alias:", c.primary] do
        Backend.refuse(refused)
        assert {:error, :refused} = c.change.({:unlink, c.secondary})
        assert IdentityAliases.resolve(c.secondary) == c.primary
      end

      Backend.accept()
      assert :ok = c.change.({:unlink, c.secondary})
      assert IdentityAliases.resolve(c.secondary) == c.secondary
      assert IdentityAliases.list_aliases(c.primary) == []
    end

    test "a link moved to another identity leaves the list of the first one", c do
      other = c.primary <> "_other"
      assert :ok = c.change.({:link, c.secondary, c.primary})
      assert :ok = c.change.({:link, c.secondary, other})

      assert IdentityAliases.resolve(c.secondary) == other
      assert IdentityAliases.list_aliases(c.primary) == []
      assert IdentityAliases.list_aliases(other) == [c.secondary]
    end
  end

  describe "possession-proof authorization" do
    test "proof-backed caller with the capability can link" do
      identity = registered_principal()
      caller = identity.agent_id
      grant_manage_cap(caller)
      n = System.unique_integer([:positive])
      secondary = "human_proof_sec_#{n}"
      primary = "human_proof_pri_#{n}"

      {link_result, resolved} =
        try do
          result =
            IdentityAliases.link(caller, secondary, primary,
              signed_request: signed_proof(identity, {:link, secondary, primary})
            )

          {result, IdentityAliases.resolve(secondary)}
        after
          cleanup_principal(identity, secondary)
        end

      assert :ok = link_result
      assert resolved == primary
    end

    test "valid proof without the capability is a capability denial, not a proof failure" do
      identity = registered_principal()
      caller = identity.agent_id
      n = System.unique_integer([:positive])
      secondary = "human_nocap_sec_#{n}"
      primary = "human_nocap_pri_#{n}"

      result =
        try do
          IdentityAliases.link(caller, secondary, primary,
            signed_request: signed_proof(identity, {:link, secondary, primary})
          )
        after
          cleanup_principal(identity, secondary)
        end

      assert {:error, {:unauthorized_alias_management, :unauthorized}} = result
      assert IdentityAliases.resolve(secondary) == secondary
    end

    test "capability without a produced proof is a proof failure" do
      identity = registered_principal()
      caller = identity.agent_id
      grant_manage_cap(caller)
      n = System.unique_integer([:positive])
      secondary = "human_noproof_sec_#{n}"
      primary = "human_noproof_pri_#{n}"

      result =
        try do
          IdentityAliases.link(caller, secondary, primary)
        after
          cleanup_principal(identity, secondary)
        end

      assert {:error, {:unauthorized_alias_management, :missing_signed_request}} = result
      assert IdentityAliases.resolve(secondary) == secondary
    end

    test "security regression: naming another stored-key principal cannot exercise alias-management" do
      # The rejected design loaded the named principal's SigningKeyStore key
      # and signed on its behalf. This test stores the victim's key, grants
      # the capability, then names the victim WITHOUT a client-produced
      # SignedRequest. A server-signs-for-you implementation would return :ok.
      victim = registered_principal()
      :ok = Arbor.Security.TestSigningKeys.store(victim.agent_id, victim.private_key)
      grant_manage_cap(victim.agent_id)

      n = System.unique_integer([:positive])
      secondary = "human_impersonation_sec_#{n}"
      primary = "human_impersonation_pri_#{n}"

      result =
        try do
          IdentityAliases.link(victim.agent_id, secondary, primary)
        after
          cleanup_principal(victim, secondary)
        end

      assert {:error, {:unauthorized_alias_management, :missing_signed_request}} = result,
             "Naming a stored-key principal must not exercise its " <>
               "alias-management capability. Got: #{inspect(result)}"

      assert IdentityAliases.resolve(secondary) == secondary
    end

    test "security regression: a proof for a different principal cannot be used as the victim" do
      victim = registered_principal()
      attacker = registered_principal()
      :ok = Arbor.Security.TestSigningKeys.store(victim.agent_id, victim.private_key)
      grant_manage_cap(victim.agent_id)

      n = System.unique_integer([:positive])
      secondary = "human_mismatch_sec_#{n}"
      primary = "human_mismatch_pri_#{n}"

      result =
        try do
          IdentityAliases.link(victim.agent_id, secondary, primary,
            signed_request: signed_proof(attacker, {:link, secondary, primary})
          )
        after
          cleanup_principal(victim, secondary)
          cleanup_principal(attacker)
        end

      assert {:error, {:unauthorized_alias_management, {:identity_mismatch, _, _}}} = result
      assert IdentityAliases.resolve(secondary) == secondary
    end

    @tag :security_regression
    test "security regression: a proof produced for one link cannot authorize a different link" do
      # A captured proof for link(sec_a, pri_a) must not become a bearer
      # credential for link(sec_b, pri_a), link(sec_a, pri_b), or both.
      identity = registered_principal()
      caller = identity.agent_id
      grant_manage_cap(caller)
      n = System.unique_integer([:positive])
      sec_a = "human_bind_sec_a_#{n}"
      pri_a = "human_bind_pri_a_#{n}"
      sec_b = "human_bind_sec_b_#{n}"
      pri_b = "human_bind_pri_b_#{n}"
      proof_a = signed_proof(identity, {:link, sec_a, pri_a})

      {diff_secondary, diff_primary, both} =
        try do
          {
            IdentityAliases.link(caller, sec_b, pri_a, signed_request: proof_a),
            IdentityAliases.link(caller, sec_a, pri_b, signed_request: proof_a),
            IdentityAliases.link(caller, sec_b, pri_b, signed_request: proof_a)
          }
        after
          cleanup_principal(identity, [sec_a, sec_b])
        end

      assert {:error, {:unauthorized_alias_management, :payload_mismatch}} = diff_secondary
      assert {:error, {:unauthorized_alias_management, :payload_mismatch}} = diff_primary
      assert {:error, {:unauthorized_alias_management, :payload_mismatch}} = both
      assert IdentityAliases.resolve(sec_a) == sec_a
      assert IdentityAliases.resolve(sec_b) == sec_b
    end

    @tag :security_regression
    test "security regression: a link proof cannot authorize unlink, and vice versa" do
      identity = registered_principal()
      caller = identity.agent_id
      grant_manage_cap(caller)
      n = System.unique_integer([:positive])
      secondary = "human_op_sec_#{n}"
      primary = "human_op_pri_#{n}"
      other_secondary = "human_op_sec_other_#{n}"
      link_proof = signed_proof(identity, {:link, secondary, primary})
      unlink_proof = signed_proof(identity, {:unlink, secondary})

      {unlink_with_link, still_aliased, link_with_unlink} =
        try do
          :ok =
            IdentityAliases.link(caller, secondary, primary, signed_request: link_proof)

          unlink_result =
            IdentityAliases.unlink(caller, secondary, signed_request: link_proof)

          link_result =
            IdentityAliases.link(caller, other_secondary, primary, signed_request: unlink_proof)

          {unlink_result, IdentityAliases.resolve(secondary), link_result}
        after
          cleanup_principal(identity, [secondary, other_secondary])
        end

      assert {:error, {:unauthorized_alias_management, :payload_mismatch}} = unlink_with_link
      assert still_aliased == primary
      assert {:error, {:unauthorized_alias_management, :payload_mismatch}} = link_with_unlink
      assert IdentityAliases.resolve(other_secondary) == other_secondary
    end

    test "capability denial, proof failure, and payload mismatch are distinguishable" do
      n = System.unique_integer([:positive])
      secondary = "human_dist_sec_#{n}"
      primary = "human_dist_pri_#{n}"
      other_secondary = "human_dist_sec_other_#{n}"

      no_cap = registered_principal()
      no_proof = registered_principal()
      grant_manage_cap(no_proof.agent_id)
      wrong_mutation = registered_principal()
      grant_manage_cap(wrong_mutation.agent_id)

      {cap_denial, proof_failure, payload_mismatch} =
        try do
          {
            IdentityAliases.link(no_cap.agent_id, secondary, primary,
              signed_request: signed_proof(no_cap, {:link, secondary, primary})
            ),
            IdentityAliases.link(no_proof.agent_id, secondary, primary),
            IdentityAliases.link(wrong_mutation.agent_id, secondary, primary,
              signed_request: signed_proof(wrong_mutation, {:link, other_secondary, primary})
            )
          }
        after
          cleanup_principal(no_cap)
          cleanup_principal(no_proof)
          cleanup_principal(wrong_mutation, [secondary, other_secondary])
        end

      assert {:error, {:unauthorized_alias_management, :unauthorized}} = cap_denial
      assert {:error, {:unauthorized_alias_management, :missing_signed_request}} = proof_failure
      assert {:error, {:unauthorized_alias_management, :payload_mismatch}} = payload_mismatch
      refute cap_denial == proof_failure
      refute proof_failure == payload_mismatch
      refute cap_denial == payload_mismatch
    end
  end
end
