defmodule Arbor.Security.TestApprovalReceipts do
  @moduledoc """
  Test-only issuance and consumption of exact-invocation approval receipts.

  This module compiles and is Boundary-exported only in test builds.
  """

  alias Arbor.Security.ApprovalReceiptBroker

  @doc "Issue a receipt without a production approval owner for a test invocation."
  defdelegate issue(principal_id, resource_uri, action, argument_digest, request_id),
    to: ApprovalReceiptBroker,
    as: :issue_for_test

  @doc "Consume a test receipt for the exact invocation once."
  defdelegate consume(receipt, principal_id, resource_uri, action, argument_digest),
    to: ApprovalReceiptBroker
end
