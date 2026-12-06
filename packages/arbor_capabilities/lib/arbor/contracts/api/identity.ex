defmodule Arbor.Contracts.API.Identity do
  @moduledoc """
  Public API contract for cryptographic agent identity management.

  Defines the facade interface for identity lifecycle: keypair generation,
  registration, public key lookup, and signed request verification.

  Identity is separate from Security (capabilities) and Trust (scoring/tiers).
  Security checks capabilities, Trust manages reputation — Identity provides
  the cryptographic foundation that binds agents to their keys.

  ## Quick Start

      # Generate and register an identity
      {:ok, identity} = Arbor.Security.generate_identity()
      :ok = Arbor.Security.register_identity(identity, actor_authority)

      # Look up a public key
      {:ok, public_key} = Arbor.Security.lookup_public_key(agent_id)

      # Verify a signed request
      {:ok, agent_id} = Arbor.Security.verify_request(signed_request)
  """

  use Boundary, top_level?: true, check: [out: false], exports: :all

  alias Arbor.Types

  @type verification_error ::
          :unknown_agent
          | :invalid_signature
          | :invalid_public_key
          | :expired_timestamp
          | :replayed_nonce
          | :malformed_request
          | :identity_suspended
          | :identity_revoked
          | :verification_unavailable
          | :verification_failed
          | :cluster_replay_protection_unavailable

  @type display_name_lookup_error :: :invalid_name | :not_found | :registry_unavailable

  # ===========================================================================
  # Identity Lifecycle
  # ===========================================================================

  @doc """
  Generate a new cryptographic identity keypair.

  Creates an Ed25519 keypair and derives the agent ID from the public key hash.
  """
  @callback generate_identity(opts :: keyword()) ::
              {:ok, Arbor.Contracts.Security.Identity.t()} | {:error, term()}

  @doc """
  Register an agent identity with an authenticated actor authority.

  The caller supplies the target identity, including its private key for a
  possession proof, and its own live actor authority. The private key is
  stripped before the public identity is stored. The one-argument facade
  deliberately refuses registration.
  """
  @callback register_identity(Arbor.Contracts.Security.Identity.t(), term()) ::
              :ok | {:error, term()}

  @doc """
  Look up the public key for a registered agent.
  """
  @callback lookup_public_key(Types.agent_id()) ::
              {:ok, Types.public_key()} | {:error, :not_found}

  @doc """
  Look up principal IDs by a non-authoritative identity display name.

  Display names are non-unique and must never be used as authentication or
  authorization inputs. This callback exists only for discovery and UI
  selection; callers must continue security decisions with an exact returned
  principal ID.
  """
  @callback lookup_identity_ids_by_display_name(String.t()) ::
              {:ok, [String.t()]} | {:error, display_name_lookup_error()}

  @doc """
  Verify the authenticity of a signed request.

  Checks timestamp freshness, signature validity, and nonce uniqueness.
  Returns the verified agent ID on success. Multi-node VMs without
  authenticated security-sync transport fail closed because unauthenticated
  nonce sync is not an authoritative cluster replay defense.
  """
  @callback verify_request(Arbor.Contracts.Security.SignedRequest.t()) ::
              {:ok, String.t()} | {:error, verification_error()}

  @optional_callbacks lookup_identity_ids_by_display_name: 1
end
