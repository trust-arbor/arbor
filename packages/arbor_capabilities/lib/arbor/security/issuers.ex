defmodule Arbor.Security.Issuers do
  @moduledoc """
  Public authority for capability issuers and their envelopes.

  `register/3`, `update_envelopes/3`, and `revoke/3` require exactly one actor
  authority or signed actor proof. `mutation_payload_digest/4` computes the
  exact digest bound into the actor proof. `prepare_key_file_mutation/3` signs
  the request payload containing that digest with an offline key. Neither
  method mutates the registry.
  `lookup/1` and `verify_envelope/2` inspect the active issuer envelope.
  """

  alias Arbor.Contracts.Security.Capability
  alias Arbor.Contracts.Security.SignedRequest
  alias Arbor.Security.IssuerRegistry
  alias Arbor.Security.KeyFile
  alias Arbor.Security.SystemAuthority

  @doc "Look up an enrolled, active capability issuer and its envelope."
  @spec lookup(String.t()) :: {:ok, map()} | {:error, atom()}
  def lookup(issuer_id) when is_binary(issuer_id), do: IssuerRegistry.lookup(issuer_id)
  def lookup(_issuer_id), do: {:error, :not_found}

  @doc "Register a capability issuer through an authenticated actor authority."
  @spec register(String.t(), Capability.t() | [Capability.t()], keyword()) ::
          :ok | {:error, term()}
  def register(issuer_id, envelopes, opts \\ []) when is_list(opts) do
    envelope_list = List.wrap(envelopes)
    actor_authority = Keyword.get(opts, :actor_authority)
    actor_proof = Keyword.get(opts, :actor_proof)
    registry_opts = Keyword.drop(opts, [:actor_authority, :actor_proof])

    with :ok <- validate_exactly_one_actor_proof(actor_authority, actor_proof),
         {:ok, digest} <-
           IssuerRegistry.mutation_payload_digest(
             :register,
             issuer_id,
             envelope_list,
             registry_opts
           ),
         {:ok, proof} <-
           issue_issuer_actor_attestation(actor_authority, actor_proof, :register, digest) do
      IssuerRegistry.register_authorized(issuer_id, envelope_list, registry_opts, proof)
    else
      {:error, _} = error -> error
      _ -> {:error, :issuer_mutation_unauthorized}
    end
  end

  @doc "Update a capability issuer's envelopes through an authenticated actor authority."
  @spec update_envelopes(String.t(), [Capability.t()], keyword()) ::
          :ok | {:error, term()}
  def update_envelopes(issuer_id, envelopes, opts \\ []) when is_list(opts) do
    actor_authority = Keyword.get(opts, :actor_authority)
    actor_proof = Keyword.get(opts, :actor_proof)
    registry_opts = Keyword.drop(opts, [:actor_authority, :actor_proof])

    with :ok <- validate_exactly_one_actor_proof(actor_authority, actor_proof),
         {:ok, digest} <-
           IssuerRegistry.mutation_payload_digest(:update, issuer_id, envelopes, registry_opts),
         {:ok, proof} <-
           issue_issuer_actor_attestation(actor_authority, actor_proof, :update, digest) do
      IssuerRegistry.update_envelopes_authorized(
        issuer_id,
        envelopes,
        registry_opts,
        proof
      )
    else
      {:error, _} = error -> error
      _ -> {:error, :issuer_mutation_unauthorized}
    end
  end

  @doc "Revoke a capability issuer through an authenticated actor authority."
  @spec revoke(String.t(), String.t() | nil, keyword()) :: :ok | {:error, term()}
  def revoke(issuer_id, reason \\ nil, opts \\ []) when is_list(opts) do
    actor_authority = Keyword.get(opts, :actor_authority)
    actor_proof = Keyword.get(opts, :actor_proof)

    with :ok <- validate_exactly_one_actor_proof(actor_authority, actor_proof),
         true <- Enum.sort(Keyword.keys(opts)) in [[:actor_authority], [:actor_proof]],
         {:ok, digest} <- IssuerRegistry.mutation_payload_digest(:revoke, issuer_id, reason, []),
         {:ok, proof} <-
           issue_issuer_actor_attestation(actor_authority, actor_proof, :revoke, digest) do
      IssuerRegistry.revoke_authorized(issuer_id, reason, proof)
    else
      false -> {:error, :issuer_mutation_unauthorized}
      {:error, _} = error -> error
    end
  end

  @doc "Return the canonical full issuer-mutation digest used by actor proofs."
  @spec mutation_payload_digest(atom(), String.t(), term(), keyword()) ::
          {:ok, String.t()} | {:error, term()}
  def mutation_payload_digest(operation, issuer_id, payload, opts \\ []) do
    IssuerRegistry.mutation_payload_digest(operation, issuer_id, payload, opts)
  end

  defp validate_exactly_one_actor_proof(authority, proof) do
    case {is_nil(authority), is_nil(proof)} do
      {false, true} -> :ok
      {true, false} -> :ok
      _ -> {:error, :issuer_mutation_unauthorized}
    end
  end

  defp issue_issuer_actor_attestation(authority, nil, operation, digest),
    do: SystemAuthority.issue_issuer_mutation_attestation(authority, operation, digest)

  defp issue_issuer_actor_attestation(nil, proof, operation, digest),
    do: SystemAuthority.issue_issuer_mutation_attestation_proof(proof, operation, digest)

  defp issue_issuer_actor_attestation(_authority, _proof, _operation, _digest),
    do: {:error, :issuer_mutation_unauthorized}

  @doc "Verify that a capability remains within the active issuer envelope."
  @spec verify_envelope(String.t(), Capability.t()) :: :ok | {:error, term()}
  defdelegate verify_envelope(issuer_id, capability), to: IssuerRegistry

  @doc "Sign an issuer-mutation request payload binding the exact digest in an offline CLI process."
  @spec prepare_key_file_mutation(term(), atom(), String.t()) ::
          {:ok, String.t(), SignedRequest.t()} | {:error, term()}
  def prepare_key_file_mutation(io_device, operation, payload_digest)
      when not is_binary(io_device) do
    with {:ok, payload} <-
           SystemAuthority.issuer_mutation_request_payload(operation, payload_digest),
         {:ok, %{agent_id: actor_id, private_key: private_key}} <-
           KeyFile.read_device(io_device),
         {:ok, proof} <- SignedRequest.sign(payload, actor_id, private_key) do
      {:ok, actor_id, proof}
    else
      _ -> {:error, :issuer_mutation_unauthorized}
    end
  end

  def prepare_key_file_mutation(_io_device, _operation, _payload_digest),
    do: {:error, :issuer_mutation_unauthorized}
end
