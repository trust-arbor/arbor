defmodule Arbor.Consensus.OverrideProof do
  @moduledoc """
  Proof that the administrator named in an override asked for it.

  An override replaces the council's vote (`Arbor.Consensus.force_approve/4` and
  `force_reject/4`). Anybody can name an administrator, so the caller passes
  exactly one of:

    * `session_token: token` - the session of the person who is named, opened at
      most five minutes ago. It proves the person and not the operation: within
      that time it covers every override this person asks for.
    * `signed_request: request` - an `Arbor.Contracts.Security.SignedRequest` over
      `payload/2`, signed by the person or agent who is named. It covers one
      operation on one proposal, once, while the request is fresh.

  The administrator also needs `arbor://consensus/admin`. A grant whose use has to
  be approved each time does not allow an override.
  """

  alias Arbor.Contracts.Security.SignedRequest
  alias Arbor.Security.AuthDecision

  @admin_uri "arbor://consensus/admin"
  @operations [:approve, :reject]

  @type operation :: :approve | :reject

  @doc "The text to sign for an override of the vote on one proposal."
  @spec payload(operation(), String.t()) :: String.t()
  def payload(operation, proposal_id)
      when operation in @operations and is_binary(proposal_id),
      do: Jason.encode!(["arbor.consensus.override.v1", operation, proposal_id])

  @doc """
  Decide on an override, with the results of `Arbor.Security.AuthDecision.check/4`.

  A missing or unusable proof is `{:error, :override_proof_required}` or
  `{:error, {:override_proof_invalid, reason}}`.

  This runs inside the Coordinator. It must not use `Arbor.Security.authorize/4`,
  which may submit an approval request and would then wait for the Coordinator.
  """
  @spec decide(operation(), String.t(), String.t(), term()) :: AuthDecision.simple_decision()
  def decide(operation, proposal_id, actor_id, proof)

  def decide(_operation, _proposal_id, actor_id, session_token: token) do
    case AuthDecision.check(actor_id, @admin_uri, :force, session_token: token) do
      {:error, :invalid_session_token} -> invalid(:invalid_session_token)
      decision -> decision
    end
  end

  # What the request says is compared first, because verifying it uses it up.
  def decide(operation, proposal_id, actor_id, signed_request: request) do
    payload = payload(operation, proposal_id)

    with {:ok, request} <- SignedRequest.canonicalize(request),
         %{agent_id: ^actor_id, payload: ^payload} <- request,
         {:ok, ^actor_id} <- Arbor.Security.verify_request(request) do
      AuthDecision.check(actor_id, @admin_uri, :force, verify_identity: false)
    else
      {:error, reason} -> invalid(reason)
      _ -> invalid(:signed_for_something_else)
    end
  end

  def decide(_operation, _proposal_id, _actor_id, [_ | _]), do: invalid(:not_one_known_proof)

  def decide(_operation, _proposal_id, _actor_id, _none), do: {:error, :override_proof_required}

  defp invalid(reason), do: {:error, {:override_proof_invalid, reason}}
end
