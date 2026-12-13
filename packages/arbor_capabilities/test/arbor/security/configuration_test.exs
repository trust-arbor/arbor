defmodule Arbor.Security.ConfigurationTest do
  use ExUnit.Case, async: false

  @moduletag :fast
  @moduletag security: :regression

  alias Arbor.Security.Config
  alias Arbor.Security.Configuration
  alias Arbor.Security.Store.JSONFile

  @enforcement_keys [
    :identity_verification,
    :capability_signing_required,
    :delegation_chain_verification_enabled,
    :constraint_enforcement_enabled
  ]

  @env_keys @enforcement_keys ++
              [
                :invocation_audit_mode,
                :signing_key_owner_roles,
                :authority_state_root,
                :revocation_ledger_path,
                JSONFile
              ]

  setup do
    originals = Map.new(@env_keys, &{&1, Application.fetch_env(:arbor_capabilities, &1)})
    Config.restore_enforcement_toggles()
    Config.restore_authority_root()

    on_exit(fn ->
      Config.restore_enforcement_toggles()
      Config.restore_authority_root()

      Enum.each(originals, fn
        {key, {:ok, value}} -> Application.put_env(:arbor_capabilities, key, value)
        {key, :error} -> Application.delete_env(:arbor_capabilities, key)
      end)
    end)

    :ok
  end

  test "public configuration view owns exactly the eight cold-consumer readers" do
    assert Application.get_application(Configuration) == :arbor_capabilities

    assert MapSet.new(Configuration.__info__(:functions)) ==
             MapSet.new(
               identity_verification_enabled?: 0,
               capability_signing_required?: 0,
               delegation_chain_verification_enabled?: 0,
               constraint_enforcement_enabled?: 0,
               invocation_audit_mode: 0,
               authority_root: 0,
               revocation_ledger_path: 0,
               signing_key_owner_roles: 0
             )
  end

  test "unfrozen readers preserve host toggles, audit mode and validated owner roles" do
    Enum.each(@enforcement_keys, &Application.put_env(:arbor_capabilities, &1, false))
    Application.put_env(:arbor_capabilities, :invocation_audit_mode, :required)

    roles = %{
      fixture_owner: %{
        application: :arbor_capabilities,
        path: [Arbor.Security],
        registered_name: Arbor.Security,
        purposes: [:fixture]
      }
    }

    Application.put_env(:arbor_capabilities, :signing_key_owner_roles, roles)

    assert Configuration.identity_verification_enabled?() == false
    assert Configuration.capability_signing_required?() == false
    assert Configuration.delegation_chain_verification_enabled?() == false
    assert Configuration.constraint_enforcement_enabled?() == false
    assert Configuration.invocation_audit_mode() == :required
    assert Configuration.signing_key_owner_roles() == {:ok, roles}

    assert Configuration.identity_verification_enabled?() ==
             Config.identity_verification_enabled?()

    assert Configuration.invocation_audit_mode() == Config.invocation_audit_mode()

    Application.put_env(:arbor_capabilities, :signing_key_owner_roles, %{fixture_owner: :invalid})

    assert Configuration.signing_key_owner_roles() ==
             {:error, :invalid_signing_key_owner_roles}
  end

  test "frozen enforcement view cannot be weakened by later host writes" do
    Enum.each(@enforcement_keys, &Application.put_env(:arbor_capabilities, &1, true))
    assert :ok = Config.freeze_enforcement_toggles()

    Enum.each(@enforcement_keys, &Application.put_env(:arbor_capabilities, &1, false))

    for reader <- [
          &Configuration.identity_verification_enabled?/0,
          &Configuration.capability_signing_required?/0,
          &Configuration.delegation_chain_verification_enabled?/0,
          &Configuration.constraint_enforcement_enabled?/0
        ] do
      assert reader.() == true
    end

    assert Configuration.identity_verification_enabled?() ==
             Config.identity_verification_enabled?()
  end

  test "authority paths require the existing freeze and retain its first snapshot" do
    assert Configuration.authority_root() == {:error, :authority_root_not_frozen}
    assert Configuration.revocation_ledger_path() == {:error, :authority_root_not_frozen}

    base =
      Path.join(
        System.tmp_dir!(),
        "arbor-configuration-view-#{System.unique_integer([:positive])}"
      )

    root = Path.join(base, "authority")
    ledger = Path.join(base, "independent-revocations/ledger.json")
    File.mkdir_p!(root)
    File.mkdir_p!(Path.dirname(ledger))
    on_exit(fn -> File.rm_rf!(base) end)

    Application.put_env(:arbor_capabilities, :authority_state_root, root)
    Application.put_env(:arbor_capabilities, :revocation_ledger_path, ledger)
    Application.delete_env(:arbor_capabilities, JSONFile)
    assert :ok = Config.freeze_authority_root()

    Application.put_env(:arbor_capabilities, :authority_state_root, Path.join(base, "other"))

    Application.put_env(
      :arbor_capabilities,
      :revocation_ledger_path,
      Path.join(base, "other-revocations/ledger.json")
    )

    assert Configuration.authority_root() == {:ok, root}
    assert Configuration.revocation_ledger_path() == {:ok, ledger}
    assert Configuration.authority_root() == Config.authority_root()
    assert Configuration.revocation_ledger_path() == Config.revocation_ledger_path()
  end
end
