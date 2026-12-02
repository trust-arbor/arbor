defmodule Arbor.Capabilities.Signals.ProviderUnavailableError do
  @moduledoc "Raised when the explicitly configured Signals provider cannot serve a callback."

  defexception message: "arbor_capabilities_signals provider_module is unavailable"
end

defmodule Arbor.Capabilities.Signals do
  @moduledoc """
  Passive Signals provider that calls an explicitly configured authority.

  Set `:arbor_capabilities_signals, :provider_module` to a module that
  implements the three Signals provider contracts. An absent or invalid
  provider raises `ProviderUnavailableError`; this adapter never chooses an
  authority implicitly or starts its application.
  """

  use Boundary, top_level?: true, deps: [Arbor.Signals], exports: [ProviderUnavailableError]

  @behaviour Arbor.Signals.Contracts.Authorization
  @behaviour Arbor.Signals.Contracts.Crypto
  @behaviour Arbor.Signals.Contracts.IdentityKeys

  @required_callbacks [
    authorize: 4,
    lookup: 1,
    lookup_encryption_key: 1,
    generate_encryption_keypair: 0,
    encrypt: 2,
    decrypt: 4,
    seal: 3,
    unseal: 3
  ]

  alias __MODULE__.ProviderUnavailableError

  @impl Arbor.Signals.Contracts.Authorization
  def authorize(principal, resource, action, opts),
    do: call(:authorize, [principal, resource, action, opts])

  @impl Arbor.Signals.Contracts.IdentityKeys
  def lookup(agent_id), do: call(:lookup, [agent_id])

  @impl Arbor.Signals.Contracts.IdentityKeys
  def lookup_encryption_key(agent_id), do: call(:lookup_encryption_key, [agent_id])

  @impl Arbor.Signals.Contracts.Crypto
  def generate_encryption_keypair, do: call(:generate_encryption_keypair, [])

  @impl Arbor.Signals.Contracts.Crypto
  def encrypt(plaintext, key), do: call(:encrypt, [plaintext, key])

  @impl Arbor.Signals.Contracts.Crypto
  def decrypt(ciphertext, key, iv, tag), do: call(:decrypt, [ciphertext, key, iv, tag])

  @impl Arbor.Signals.Contracts.Crypto
  def seal(plaintext, recipient_public, sender_private),
    do: call(:seal, [plaintext, recipient_public, sender_private])

  @impl Arbor.Signals.Contracts.Crypto
  def unseal(sealed, recipient_private, sender_public),
    do: call(:unseal, [sealed, recipient_private, sender_public])

  defp call(function, args) do
    provider = Application.get_env(:arbor_capabilities_signals, :provider_module)

    if valid_provider?(provider) do
      apply(provider, function, args)
    else
      raise ProviderUnavailableError
    end
  end

  defp valid_provider?(provider) do
    is_atom(provider) and provider not in [nil, true, false, __MODULE__] and
      Code.ensure_loaded?(provider) and
      Enum.all?(@required_callbacks, fn {callback, arity} ->
        function_exported?(provider, callback, arity)
      end)
  end
end
