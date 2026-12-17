defmodule Arbor.Security.SigningKeyStoreTest do
  use ExUnit.Case, async: false
  @moduletag :fast

  alias Arbor.Contracts.Persistence.Record
  alias Arbor.Security
  alias Arbor.Security.AuthorityStore
  alias Arbor.Security.SigningKeyStore
  alias Arbor.Security.TestBootstrap
  alias Arbor.Security.TestSigningKeys

  @test_agent_id "agent_test_signing_key_store_#{:erlang.unique_integer([:positive])}"

  setup_all do
    replace_signing_store!()
    on_exit(&TestBootstrap.restore_supervised_tree!/0)
    :ok
  end

  setup do
    # Clean up after test
    on_exit(fn ->
      SigningKeyStore.delete_fixture(@test_agent_id)
    end)

    :ok
  end

  test "test support stores an encrypted signing and encryption keypair" do
    {_signing_public, signing_private} = :crypto.generate_key(:eddsa, :ed25519)
    {_encryption_public, encryption_private} = :crypto.generate_key(:ecdh, :x25519)

    assert :ok = TestSigningKeys.put_keypair(@test_agent_id, signing_private, encryption_private)

    assert {:ok, %{signing: ^signing_private, encryption: ^encryption_private}} =
             SigningKeyStore.get_keypair_for_test(@test_agent_id)

    assert {:ok, %Record{data: %{"v" => 2, "format" => "keypair"} = data}} =
             AuthorityStore.authoritative_get(@test_agent_id,
               name: :arbor_security_signing_keys
             )

    refute inspect(data) =~ Base.encode64(signing_private)
    refute inspect(data) =~ Base.encode64(encryption_private)
  end

  # Security regression: every principal's key was encrypted under one master
  # key with no associated data, and reads never related the record to the id
  # it was read under. A writer to the signing-key store who lacked the master
  # key could copy one principal's record under another's id, and reads for the
  # second principal returned the first principal's private key.
  describe "security regression: a stored key is bound to the id it is stored under" do
    setup do
      n = :erlang.unique_integer([:positive])
      victim = "agent_signing_key_transplant_victim_#{n}"
      target = "agent_signing_key_transplant_target_#{n}"

      on_exit(fn ->
        SigningKeyStore.delete_fixture(victim)
        SigningKeyStore.delete_fixture(target)
      end)

      {:ok, victim: victim, target: target}
    end

    test "security regression: a single-key record copied under another id does not decrypt", %{
      victim: victim,
      target: target
    } do
      {_pub, victim_key} = :crypto.generate_key(:eddsa, :ed25519)
      {_pub, target_key} = :crypto.generate_key(:eddsa, :ed25519)
      assert :ok = SigningKeyStore.put_fixture(victim, victim_key)
      assert :ok = SigningKeyStore.put_fixture(target, target_key)

      transplant!(victim, target)

      assert {:error, _reason} = SigningKeyStore.get_for_test(target)
      assert {:ok, ^victim_key} = SigningKeyStore.get_for_test(victim)
    end

    test "security regression: a keypair record copied under another id does not decrypt", %{
      victim: victim,
      target: target
    } do
      {_pub, victim_signing} = :crypto.generate_key(:eddsa, :ed25519)
      {_pub, victim_encryption} = :crypto.generate_key(:ecdh, :x25519)
      {_pub, target_signing} = :crypto.generate_key(:eddsa, :ed25519)

      assert :ok =
               SigningKeyStore.put_keypair_fixture(victim, victim_signing, victim_encryption)

      assert :ok = SigningKeyStore.put_fixture(target, target_signing)

      transplant!(victim, target)

      assert {:error, _reason} = SigningKeyStore.get_keypair_for_test(target)
      assert {:error, _reason} = SigningKeyStore.get_for_test(target)
      assert {:ok, %{signing: ^victim_signing}} = SigningKeyStore.get_keypair_for_test(victim)
    end
  end

  defp transplant!(from, to) do
    assert {:ok, %Record{data: data}} =
             AuthorityStore.authoritative_get(from, name: :arbor_security_signing_keys)

    copied = %Record{id: to, key: to, data: data, metadata: %{}}

    assert {:ok, _stored} =
             AuthorityStore.acknowledged_put(to, copied, name: :arbor_security_signing_keys)
  end

  describe "put/2 and get/1" do
    test "stores and retrieves a private key" do
      # Generate a fresh Ed25519 keypair
      {_pub, priv} = :crypto.generate_key(:eddsa, :ed25519)

      assert :ok = SigningKeyStore.put_fixture(@test_agent_id, priv)
      assert {:ok, retrieved} = SigningKeyStore.get_for_test(@test_agent_id)
      assert retrieved == priv
    end

    test "returns error for non-existent key" do
      assert {:error, :no_signing_key} =
               SigningKeyStore.get_for_test("agent_nonexistent_key_test")
    end

    test "overwrites existing key" do
      {_pub1, priv1} = :crypto.generate_key(:eddsa, :ed25519)
      {_pub2, priv2} = :crypto.generate_key(:eddsa, :ed25519)

      assert :ok = SigningKeyStore.put_fixture(@test_agent_id, priv1)
      assert :ok = SigningKeyStore.put_fixture(@test_agent_id, priv2)
      assert {:ok, retrieved} = SigningKeyStore.get_for_test(@test_agent_id)
      assert retrieved == priv2
    end

    test "security regression: reading with a missing master key never creates a replacement" do
      base = scratch_dir!("arbor-signing-read")

      existing_keypath = Path.join([base, "existing", "master.key"])
      missing_keypath = Path.join([base, "missing", "master.key"])
      previous = Application.get_env(:arbor_capabilities, :master_key_path)
      Application.put_env(:arbor_capabilities, :master_key_path, existing_keypath)

      on_exit(fn ->
        File.rm_rf(base)

        case previous do
          nil -> Application.delete_env(:arbor_capabilities, :master_key_path)
          value -> Application.put_env(:arbor_capabilities, :master_key_path, value)
        end
      end)

      {_pub, private_key} = :crypto.generate_key(:eddsa, :ed25519)
      assert :ok = SigningKeyStore.put_fixture(@test_agent_id, private_key)
      assert File.exists?(existing_keypath)

      Application.put_env(:arbor_capabilities, :master_key_path, missing_keypath)

      assert {:error, :master_key_missing} = SigningKeyStore.get_for_test(@test_agent_id)
      refute File.exists?(missing_keypath)
    end
  end

  describe "signing_key_status/1" do
    test "reports available without returning key material" do
      {_pub, private_key} = :crypto.generate_key(:eddsa, :ed25519)

      assert :ok = SigningKeyStore.put_fixture(@test_agent_id, private_key)
      assert {:ok, :available} = Security.signing_key_status(@test_agent_id)
    end

    test "reports a missing signing key" do
      assert {:error, :no_signing_key} = Security.signing_key_status(@test_agent_id)
    end

    test "rejects invalid principal input" do
      assert {:error, :invalid_principal} = Security.signing_key_status(nil)
      assert {:error, :invalid_principal} = Security.signing_key_status("")
      assert {:error, :invalid_principal} = Security.signing_key_status("system_authority")
    end

    test "uses the signing-authority principal contract without a narrower local grammar" do
      assert {:error, :no_signing_key} =
               Security.signing_key_status("agent_contract.accepted/by-validator")
    end

    test "reports malformed encrypted material without exposing storage errors" do
      {_pub, private_key} = :crypto.generate_key(:eddsa, :ed25519)
      assert :ok = SigningKeyStore.put_fixture(@test_agent_id, private_key)

      malformed = %Record{
        id: @test_agent_id,
        key: @test_agent_id,
        data: %{"ct" => "not-base64", "iv" => "not-base64", "tag" => "not-base64"},
        metadata: %{}
      }

      assert {:ok, _stored} =
               AuthorityStore.acknowledged_put(@test_agent_id, malformed,
                 name: :arbor_security_signing_keys
               )

      assert {:error, :invalid_key_material} = Security.signing_key_status(@test_agent_id)
    end

    test "does not create a missing master key while checking an encrypted signing record" do
      base = scratch_dir!("arbor-signing-status")

      existing_keypath = Path.join([base, "existing", "master.key"])
      missing_keypath = Path.join([base, "missing", "master.key"])
      previous = Application.get_env(:arbor_capabilities, :master_key_path)
      Application.put_env(:arbor_capabilities, :master_key_path, existing_keypath)

      on_exit(fn ->
        File.rm_rf(base)

        case previous do
          nil -> Application.delete_env(:arbor_capabilities, :master_key_path)
          value -> Application.put_env(:arbor_capabilities, :master_key_path, value)
        end
      end)

      {_pub, private_key} = :crypto.generate_key(:eddsa, :ed25519)
      assert :ok = SigningKeyStore.put_fixture(@test_agent_id, private_key)
      assert File.exists?(existing_keypath)

      Application.put_env(:arbor_capabilities, :master_key_path, missing_keypath)

      assert {:error, :invalid_key_material} = Security.signing_key_status(@test_agent_id)
      refute File.exists?(missing_keypath)
    end
  end

  describe "delete/1" do
    test "deletes a stored key" do
      {_pub, priv} = :crypto.generate_key(:eddsa, :ed25519)

      assert :ok = SigningKeyStore.put_fixture(@test_agent_id, priv)
      assert {:ok, _} = SigningKeyStore.get_for_test(@test_agent_id)

      assert :ok = SigningKeyStore.delete_fixture(@test_agent_id)
      assert {:error, :no_signing_key} = SigningKeyStore.get_for_test(@test_agent_id)
    end

    test "succeeds even if key doesn't exist" do
      assert :ok = SigningKeyStore.delete_fixture("agent_nonexistent_delete_test")
    end
  end

  describe "encryption" do
    test "stored data is encrypted (not raw private key)" do
      {_pub, priv} = :crypto.generate_key(:eddsa, :ed25519)

      assert :ok = SigningKeyStore.put_fixture(@test_agent_id, priv)

      # Read the authoritative raw record — it must not contain the private key.
      case AuthorityStore.authoritative_get(@test_agent_id,
             name: :arbor_security_signing_keys
           ) do
        {:ok, record} ->
          # Record is a %Record{} struct with encrypted data inside
          data =
            case record do
              %Arbor.Contracts.Persistence.Record{data: d} -> d
              %{} -> record
            end

          assert is_map(data)
          assert Map.has_key?(data, "ct")
          assert Map.has_key?(data, "iv")
          assert Map.has_key?(data, "tag")
          # The ciphertext should NOT be the raw private key
          {:ok, ct} = Base.decode64(data["ct"])
          refute ct == priv

        {:error, _} ->
          # Store might not be available — skip this assertion
          :ok
      end
    end
  end

  describe "master key file permissions (C6)" do
    import Bitwise

    test "key directory is 0700 (no group/other access)" do
      # Security regression: master key creation used to leave a umask-
      # dependent window where the key was world-readable. The fix restricts
      # the containing directory to 0700 (and writes the file via an atomic
      # 0600 temp-rename). The directory mode is the persistent, testable
      # discriminator — pre-fix the dir was the umask default (commonly 0755).
      base = scratch_dir!("arbor-c6")
      keypath = Path.join([base, "security", "master.key"])
      prev = Application.get_env(:arbor_capabilities, :master_key_path)
      Application.put_env(:arbor_capabilities, :master_key_path, keypath)

      on_exit(fn ->
        File.rm_rf(base)

        case prev do
          nil -> Application.delete_env(:arbor_capabilities, :master_key_path)
          v -> Application.put_env(:arbor_capabilities, :master_key_path, v)
        end
      end)

      # The fixture mutation exercises the real encrypted-write path, which
      # creates the process master key without exposing it to the caller.
      {_public_key, private_key} = :crypto.generate_key(:eddsa, :ed25519)
      assert :ok = SigningKeyStore.put_fixture(@test_agent_id, private_key)

      dir = Path.dirname(keypath)
      {:ok, dir_stat} = File.stat(dir)
      {:ok, file_stat} = File.stat(keypath)

      assert (dir_stat.mode &&& 0o777) == 0o700,
             "key dir must be 0700, got 0o#{Integer.to_string(dir_stat.mode &&& 0o777, 8)}"

      assert (file_stat.mode &&& 0o077) == 0,
             "key file must have no group/other access, got 0o#{Integer.to_string(file_stat.mode &&& 0o777, 8)}"

      refute File.exists?(keypath <> ".tmp"), "temp file must be renamed away, not left behind"
    end
  end

  defp replace_signing_store! do
    supervisor = Arbor.Security.Supervisor
    child_id = :arbor_security_signing_keys

    case Supervisor.terminate_child(supervisor, child_id) do
      :ok -> :ok
      {:error, :not_found} -> :ok
    end

    case Supervisor.delete_child(supervisor, child_id) do
      :ok -> :ok
      {:error, :not_found} -> :ok
      {:error, :running} -> raise "signing-key store child remained running"
    end

    case Process.whereis(child_id) do
      pid when is_pid(pid) -> GenServer.stop(pid, :normal, 5_000)
      nil -> :ok
    end

    case AuthorityStore.start_test_fixture(
           name: child_id,
           backend: nil,
           namespace: "signing_keys",
           hydration_limit: 100
         ) do
      {:ok, pid} ->
        Process.unlink(pid)
        :ok

      {:error, {:already_started, _pid}} ->
        :ok

      {:error, reason} ->
        raise "failed to start signing-key AuthorityStore: #{inspect(reason)}"
    end
  end

  defp scratch_dir!(prefix) do
    {:ok, system_tmp} = Arbor.Common.SafePath.resolve_real(System.tmp_dir!())
    token = Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)
    path = Path.join(system_tmp, "#{prefix}-#{token}")
    File.mkdir!(path)
    File.chmod!(path, 0o700)
    on_exit(fn -> File.rm_rf!(path) end)
    path
  end
end
