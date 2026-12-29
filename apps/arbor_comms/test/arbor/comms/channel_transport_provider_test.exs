defmodule Arbor.Comms.ChannelTransportProviderTest do
  use ExUnit.Case, async: false

  alias Arbor.Comms.Channel
  alias Arbor.Comms.ChannelKeyStore
  alias Arbor.Comms.Config
  alias Arbor.Contracts.Security.Identity
  alias Arbor.Security
  alias Arbor.Security.Crypto
  alias Arbor.Security.TestBootstrap

  @moduletag :fast

  defmodule RecordingCrypto do
    def encrypt(content, key) do
      send(observer(), {:provider_encrypt, self(), content})
      Crypto.encrypt(content, key)
    end

    def decrypt(ciphertext, key, iv, tag) do
      send(observer(), {:provider_decrypt, self()})
      Crypto.decrypt(ciphertext, key, iv, tag)
    end

    defp observer, do: Application.fetch_env!(:arbor_comms, :transport_provider_test_pid)
  end

  defmodule MissingCrypto do
  end

  defmodule CaptureStore do
    def available?, do: true

    def ensure_channel(channel_id, _attrs) do
      send(observer(), {:ensure_channel, channel_id})
      :ok
    end

    def append_message(channel_id, message) do
      send(observer(), {:append_message, channel_id, message})
      :ok
    end

    def add_member(channel_id, member) do
      send(observer(), {:add_member, channel_id, member})
      :ok
    end

    defp observer, do: Application.fetch_env!(:arbor_comms, :transport_provider_test_pid)
  end

  setup do
    previous =
      for key <- [:channel_security_module, :channel_store_module, :transport_provider_test_pid] do
        {key, Application.fetch_env(:arbor_comms, key)}
      end

    on_exit(fn ->
      for {key, value} <- previous do
        case value do
          {:ok, configured} -> Application.put_env(:arbor_comms, key, configured)
          :error -> Application.delete_env(:arbor_comms, key)
        end
      end
    end)

    unless Process.whereis(Arbor.Comms.ChannelRegistry) do
      start_supervised!({Registry, keys: :unique, name: Arbor.Comms.ChannelRegistry})
    end

    Application.put_env(:arbor_comms, :channel_store_module, CaptureStore)
    Application.put_env(:arbor_comms, :transport_provider_test_pid, self())
    :ok
  end

  test "the unconfigured built-in provider persists and decrypts private messages" do
    Application.delete_env(:arbor_comms, :channel_security_module)
    assert {:ok, Security} = Config.channel_security_module()

    {pid, channel_id} = start_private_channel!()
    persisted = persist_message!(pid, channel_id)

    assert Channel.decrypt_content(persisted.content, :sys.get_state(pid).encryption_key) ==
             "private provider sentinel"
  end

  test "a custom encrypt/decrypt-only provider receives both operations" do
    Application.put_env(:arbor_comms, :channel_security_module, RecordingCrypto)
    assert {:ok, RecordingCrypto} = Config.channel_security_module()
    assert RecordingCrypto.__info__(:functions) == [decrypt: 4, encrypt: 2]

    {pid, channel_id} = start_private_channel!()
    persisted = persist_message!(pid, channel_id)
    assert_receive {:provider_encrypt, ^pid, "private provider sentinel"}

    assert Channel.decrypt_content(persisted.content, :sys.get_state(pid).encryption_key) ==
             "private provider sentinel"

    caller = self()
    assert_receive {:provider_decrypt, ^caller}
  end

  test "security regression: an admitted module missing crypto callbacks closes both paths" do
    Application.delete_env(:arbor_comms, :channel_security_module)
    {pid, channel_id} = start_private_channel!()
    persisted = persist_message!(pid, channel_id)

    Application.put_env(:arbor_comms, :channel_security_module, MissingCrypto)
    assert {:ok, MissingCrypto} = Config.channel_security_module()
    assert_private_message_rejected(pid, channel_id)

    assert Channel.decrypt_content(persisted.content, :sys.get_state(pid).encryption_key) ==
             "[encrypted]"
  end

  test "security regression: invalid provider configuration closes both paths" do
    Application.delete_env(:arbor_comms, :channel_security_module)
    {pid, channel_id} = start_private_channel!()
    persisted = persist_message!(pid, channel_id)

    Application.put_env(:arbor_comms, :channel_security_module, "not-a-module")
    assert {:error, :invalid_config} = Config.channel_security_module()
    assert_private_message_rejected(pid, channel_id)

    assert Channel.decrypt_content(persisted.content, :sys.get_state(pid).encryption_key) ==
             "[encrypted]"
  end

  test "member key distribution uses the built-in provider despite a two-callback crypto port" do
    :ok = TestBootstrap.start!()
    {:ok, identity} = Identity.generate(name: "channel-transport-recipient")
    :ok = Security.register_identity_fixture(identity)

    assert {:ok, public_key} = Security.lookup_encryption_key(identity.agent_id)
    assert public_key == identity.encryption_public_key

    Application.put_env(:arbor_comms, :channel_security_module, RecordingCrypto)
    assert RecordingCrypto.__info__(:functions) == [decrypt: 4, encrypt: 2]
    {pid, channel_id} = start_private_channel!()

    on_exit(fn -> ChannelKeyStore.delete_channel(channel_id) end)
    assert {:error, :not_found} = ChannelKeyStore.get(channel_id, identity.agent_id)

    assert :ok =
             Channel.add_member(pid, %{id: identity.agent_id, name: "Recipient", type: :agent})

    assert_receive {:add_member, ^channel_id, %{"id" => member_id}}
    assert member_id == identity.agent_id

    # This asserts a real store effect, not successful offline key restoration.
    # The existing producer's envelope overwrite is a separate tracked defect.
    assert {:ok, %{ciphertext: ciphertext, signature: signature}} =
             ChannelKeyStore.get(channel_id, identity.agent_id)

    assert is_binary(ciphertext) and byte_size(ciphertext) > 0
    assert is_binary(signature) and byte_size(signature) > 0
    refute_receive {:provider_encrypt, _, _}
    refute_receive {:provider_decrypt, _}
  end

  defp start_private_channel! do
    channel_id = "chan_provider_#{System.unique_integer([:positive])}"

    pid =
      start_supervised!(
        {Channel,
         channel_id: channel_id,
         name: "Provider fixture",
         type: :private,
         members: [%{id: "user_1", name: "Sender", type: :human}],
         rate_limit_ms: 0},
        id: channel_id
      )

    assert_receive {:ensure_channel, ^channel_id}
    {pid, channel_id}
  end

  defp persist_message!(pid, channel_id) do
    assert {:ok, _message} =
             Channel.send_message(pid, "user_1", "Sender", :human, "private provider sentinel")

    assert_receive {:append_message, ^channel_id, persisted}
    assert persisted.metadata.encrypted == true
    refute persisted.content == "private provider sentinel"
    persisted
  end

  defp assert_private_message_rejected(pid, channel_id) do
    before = Channel.get_history(pid)

    assert {:error, :private_channel_encryption_unavailable} =
             Channel.send_message(pid, "user_1", "Sender", :human, "must-not-be-persisted")

    assert Channel.get_history(pid) == before
    refute_receive {:append_message, ^channel_id, _}
  end
end
