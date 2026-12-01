defmodule Arbor.Capabilities.Signals.ProviderBindingTest do
  use ExUnit.Case, async: false

  alias Arbor.Capabilities.Signals

  @moduletag :fast

  defmodule RecordingProvider do
    def authorize(principal, resource, action, opts),
      do: {:provided, :authorize, [principal, resource, action, opts]}

    def lookup(agent_id), do: {:provided, :lookup, [agent_id]}
    def lookup_encryption_key(agent_id), do: {:provided, :lookup_encryption_key, [agent_id]}
    def generate_encryption_keypair, do: {:provided, :generate_encryption_keypair, []}
    def encrypt(plaintext, key), do: {:provided, :encrypt, [plaintext, key]}
    def decrypt(ciphertext, key, iv, tag), do: {:provided, :decrypt, [ciphertext, key, iv, tag]}

    def seal(plaintext, recipient_public, sender_private),
      do: {:provided, :seal, [plaintext, recipient_public, sender_private]}

    def unseal(sealed, recipient_private, sender_public),
      do: {:provided, :unseal, [sealed, recipient_private, sender_public]}
  end

  defmodule IncompleteProvider do
    def authorize(_principal, _resource, _action, _opts), do: {:error, :denied}
  end

  defmodule PartialCryptoProvider do
    def encrypt(_plaintext, _key), do: {"ciphertext", "iv", "tag"}
  end

  defmodule RaisingProvider do
    alias Arbor.Capabilities.Signals.ProviderBindingTest.RecordingProvider

    defdelegate authorize(principal, resource, action, opts), to: RecordingProvider
    defdelegate lookup(agent_id), to: RecordingProvider
    defdelegate lookup_encryption_key(agent_id), to: RecordingProvider
    defdelegate generate_encryption_keypair(), to: RecordingProvider
    def encrypt(_plaintext, _key), do: raise(ArgumentError, "provider failure")
    defdelegate decrypt(ciphertext, key, iv, tag), to: RecordingProvider
    defdelegate seal(plaintext, recipient_public, sender_private), to: RecordingProvider
    defdelegate unseal(sealed, recipient_private, sender_public), to: RecordingProvider
  end

  setup do
    original = Application.fetch_env(:arbor_capabilities_signals, :provider_module)

    on_exit(fn ->
      case original do
        {:ok, value} -> Application.put_env(:arbor_capabilities_signals, :provider_module, value)
        :error -> Application.delete_env(:arbor_capabilities_signals, :provider_module)
      end
    end)

    :ok
  end

  test "every callback fails closed without an explicit provider" do
    Application.delete_env(:arbor_capabilities_signals, :provider_module)

    calls = [
      fn -> Signals.authorize("principal", "arbor://signals/subscribe/topic", :subscribe, []) end,
      fn -> Signals.lookup("agent") end,
      fn -> Signals.lookup_encryption_key("agent") end,
      fn -> Signals.generate_encryption_keypair() end,
      fn -> Signals.encrypt("plaintext", "key") end,
      fn -> Signals.decrypt("ciphertext", "key", "iv", "tag") end,
      fn -> Signals.seal("plaintext", "public", "private") end,
      fn -> Signals.unseal(%{}, "private", "public") end
    ]

    for call <- calls do
      assert_raise Signals.ProviderUnavailableError, fn -> call.() end
    end
  end

  test "invalid, self-referential and incomplete providers fail closed" do
    providers = [
      nil,
      true,
      false,
      42,
      "Arbor.Security",
      Signals,
      __MODULE__.MissingProvider,
      IncompleteProvider
    ]

    for provider <- providers do
      Application.put_env(:arbor_capabilities_signals, :provider_module, provider)

      assert_raise Signals.ProviderUnavailableError, fn ->
        Signals.encrypt("plaintext", "key")
      end
    end
  end

  test "a partial provider is rejected even for a callback it implements" do
    Application.put_env(:arbor_capabilities_signals, :provider_module, PartialCryptoProvider)

    assert_raise Signals.ProviderUnavailableError, fn ->
      Signals.encrypt("plaintext", "key")
    end
  end

  test "a configured provider receives exact arguments and returns exact results" do
    Application.put_env(:arbor_capabilities_signals, :provider_module, RecordingProvider)

    assert {:provided, :authorize,
            ["principal", "resource", :subscribe, [session_token: "token"]]} =
             Signals.authorize("principal", "resource", :subscribe, session_token: "token")

    assert {:provided, :lookup, ["agent"]} = Signals.lookup("agent")

    assert {:provided, :lookup_encryption_key, ["agent"]} =
             Signals.lookup_encryption_key("agent")

    assert {:provided, :generate_encryption_keypair, []} =
             Signals.generate_encryption_keypair()

    assert {:provided, :encrypt, ["plaintext", "key"]} = Signals.encrypt("plaintext", "key")

    assert {:provided, :decrypt, ["ciphertext", "key", "iv", "tag"]} =
             Signals.decrypt("ciphertext", "key", "iv", "tag")

    assert {:provided, :seal, ["plaintext", "public", "private"]} =
             Signals.seal("plaintext", "public", "private")

    assert {:provided, :unseal, [%{ciphertext: "sealed"}, "private", "public"]} =
             Signals.unseal(%{ciphertext: "sealed"}, "private", "public")
  end

  test "a configured provider's own exception is preserved" do
    Application.put_env(:arbor_capabilities_signals, :provider_module, RaisingProvider)

    assert_raise ArgumentError, "provider failure", fn ->
      Signals.encrypt("plaintext", "key")
    end
  end
end
