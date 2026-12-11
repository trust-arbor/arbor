defmodule Arbor.Security.ApprovalReceipts do
  @moduledoc """
  Public interface for exact-invocation approval receipts.

  `argument_digest/1` binds an approval to canonical arguments. The broker
  remains the private authority for issuer custody, signed issuance, and
  one-use consumption. Issuer operations run synchronously in the caller's
  process because the broker checks the configured owner's process identity.
  """

  alias Arbor.Contracts.Security.TaintEnvelope
  alias Arbor.Security.ApprovalReceiptBroker

  @doc "Return the canonical digest used to bind one approval to exact arguments."
  @spec argument_digest(term()) :: {:ok, String.t()} | {:error, :invalid_approval_arguments}
  def argument_digest(arguments) do
    with {:ok, bytes} <- TaintEnvelope.canonical_json(arguments) do
      {:ok, Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)}
    else
      _ -> {:error, :invalid_approval_arguments}
    end
  rescue
    _ -> {:error, :invalid_approval_arguments}
  catch
    _, _ -> {:error, :invalid_approval_arguments}
  end

  @doc "Issue a short-lived one-use receipt for an approved exact invocation."
  @spec issue(String.t(), String.t(), atom() | nil, String.t(), term()) ::
          {:ok, map()} | {:error, atom()}
  def issue(principal_id, resource_uri, action, request_id, arguments) do
    with {:ok, digest} <- argument_digest(arguments) do
      ApprovalReceiptBroker.issue(principal_id, resource_uri, action, digest, request_id)
    end
  end

  @doc "Claim issuer custody from the configured approval owner."
  @spec claim_issuer(keyword()) :: {:ok, binary()} | {:error, atom()}
  def claim_issuer(opts \\ []), do: ApprovalReceiptBroker.claim_issuer(opts)

  @doc "Issue a receipt using custody held by the calling approval owner."
  @spec issue(String.t(), String.t(), atom() | nil, String.t(), term(), binary()) ::
          {:ok, map()} | {:error, atom()}
  def issue(principal_id, resource_uri, action, request_id, arguments, issuer_custody) do
    with {:ok, digest} <- argument_digest(arguments) do
      ApprovalReceiptBroker.issue_authorized(
        principal_id,
        resource_uri,
        action,
        digest,
        request_id,
        issuer_custody
      )
    end
  end

  @doc "Confirm that Security consumed a receipt for the exact invocation."
  @spec confirm_consumed(term(), String.t(), String.t(), atom() | nil, String.t()) ::
          :ok | {:error, :invalid_approval_receipt}
  def confirm_consumed(receipt, principal_id, resource_uri, action, argument_digest) do
    ApprovalReceiptBroker.confirm_security_consumed(
      receipt,
      principal_id,
      resource_uri,
      action,
      argument_digest
    )
  end
end
