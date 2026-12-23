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
  alias Arbor.Security.ApprovedInvocation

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

  @doc """
  Run the invocation that a consumed receipt approved.

  A capability marked `requires_approval` is refused wherever it is presented:
  by `Arbor.Security.authorize/4` without a receipt, and by
  `Arbor.Security.FileGuard`. An approved action also passes checks of its own
  while it runs, and those have no receipt to show. Inside `fun`, in this
  process, the mark counts as answered for `principal_id` on `resource_uri` and
  on addresses below it. Grants, constraints, reflexes and the egress policy
  apply as before.

  Call it only with a receipt that `Arbor.Security.authorize/4` has just
  accepted for the same arguments. A receipt starts one invocation; for any
  other receipt `fun` is not run.
  """
  @spec run_approved(
          term(),
          String.t(),
          String.t(),
          atom() | nil,
          String.t(),
          (-> result)
        ) :: result | {:error, :invalid_approval_receipt}
        when result: term()
  def run_approved(receipt, principal_id, resource_uri, action, argument_digest, fun)
      when is_function(fun, 0) do
    ApprovedInvocation.run(receipt, principal_id, resource_uri, action, argument_digest, fun)
  end

  @doc """
  Run an invocation that needed no approval.

  An approved action may start another one. That one must not borrow the
  approval, so the component that runs actions uses this around every action,
  and `run_approved/6` inside it for the ones it holds a receipt for.
  """
  @spec run_unapproved((-> result)) :: result when result: term()
  def run_unapproved(fun) when is_function(fun, 0), do: ApprovedInvocation.run_unapproved(fun)

  @doc """
  Whether the running invocation was approved for `principal_id` on `resource_uri`.

  True inside `run_approved/6`, for the approved address and the ones below it. A
  policy layer above Security asks this, so that it does not put the same question
  to a person again when an approved action makes a check of its own.
  """
  @spec running_approved?(String.t(), String.t()) :: boolean()
  def running_approved?(principal_id, resource_uri),
    do: ApprovedInvocation.covers?(principal_id, resource_uri)
end
