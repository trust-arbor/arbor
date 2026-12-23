defmodule Arbor.Security.ApprovedInvocation do
  @moduledoc false
  # The approval a person gave for one invocation, for as long as it runs.
  #
  # A grant marked `requires_approval` is refused wherever it is presented. An
  # approved action still has to pass the checks its own implementation makes (the
  # file facade, the memory facade, FileGuard), and those carry no receipt. So the
  # component that runs the action opens a frame with the receipt Security has just
  # consumed. Inside that frame the mark counts as answered for the approved
  # principal and address, and for addresses below it. Nothing else changes: the
  # grant itself, its scope, its constraints and the egress policy still apply.
  #
  # The frame is in the dictionary of the process that runs the action. It is never
  # read from options, action params or Engine context, where a caller could supply
  # one, and a process the action starts is outside it. Only the innermost frame
  # counts, so an action started by an approved one does not inherit its approval.
  #
  # As in `InvocationAudit`, the loaded BEAM is trusted: this keeps code paths from
  # borrowing an approval, it does not isolate arbitrary code inside the VM.

  alias Arbor.Contracts.Security.CapabilityUri
  alias Arbor.Security.ApprovalReceiptBroker

  @active_key {__MODULE__, :active}

  @doc "Run `fun` as the invocation that `receipt` approved. A receipt opens one frame."
  @spec run(term(), String.t(), String.t(), atom() | nil, String.t(), (-> result)) ::
          result | {:error, :invalid_approval_receipt}
        when result: term()
  def run(receipt, principal_id, resource_uri, action, argument_digest, fun)
      when is_function(fun, 0) do
    case ApprovalReceiptBroker.activate(
           receipt,
           principal_id,
           resource_uri,
           action,
           argument_digest
         ) do
      :ok -> with_frame(frame(principal_id, resource_uri), fun)
      {:error, _reason} = error -> error
    end
  end

  @doc "Run `fun` as an invocation nobody approved, whatever is running around it."
  @spec run_unapproved((-> result)) :: result when result: term()
  def run_unapproved(fun) when is_function(fun, 0), do: with_frame(nil, fun)

  @doc """
  Run `fun` for an address whose approval the kernel has just settled.

  Only for the kernel's own second look at the same address, for example when it
  asks FileGuard about the path it is authorizing.
  """
  @spec run_settled(String.t(), String.t(), (-> result)) :: result when result: term()
  def run_settled(principal_id, resource_uri, fun) when is_function(fun, 0),
    do: with_frame(frame(principal_id, resource_uri), fun)

  @doc "Whether the running invocation was approved for this principal and address."
  @spec covers?(term(), term()) :: boolean()
  def covers?(principal_id, resource_uri) do
    case approved_uri(principal_id) do
      {:ok, ^resource_uri} -> true
      {:ok, approved} -> below?(approved, resource_uri)
      :none -> false
    end
  end

  @doc "The address the running invocation was approved for, if it was approved for this principal."
  @spec approved_uri(term()) :: {:ok, String.t()} | :none
  def approved_uri(principal_id) do
    case Process.get(@active_key) do
      %{principal_id: ^principal_id, resource_uri: approved} -> {:ok, approved}
      _other -> :none
    end
  end

  # `prefix_match?/2` reads a trailing `*` as a wildcard. A person approved one
  # address, so an address that ends in one covers nothing but itself.
  defp below?(approved, resource_uri) do
    match?({:ok, %CapabilityUri{wildcard: :none}}, CapabilityUri.parse(approved)) and
      CapabilityUri.prefix_match?(approved, resource_uri)
  end

  defp frame(principal_id, resource_uri)
       when is_binary(principal_id) and principal_id != "" and is_binary(resource_uri),
       do: %{principal_id: principal_id, resource_uri: resource_uri}

  defp with_frame(frame, fun) do
    previous = Process.get(@active_key)
    put_frame(frame)

    try do
      fun.()
    after
      put_frame(previous)
    end
  end

  defp put_frame(nil), do: Process.delete(@active_key)
  defp put_frame(frame), do: Process.put(@active_key, frame)
end
