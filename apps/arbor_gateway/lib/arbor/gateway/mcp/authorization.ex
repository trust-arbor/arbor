defmodule Arbor.Gateway.MCP.Authorization do
  @moduledoc """
  Decides whether an agent may use one tool or resource of an external MCP server.

  `Arbor.Trust.authorize/4` decides. The agent needs the capability for the address.
  Then the rules of its trust profile block the call, let it pass, or hold it until a
  person approves it. No rule creates the capability.

  Two of the caller's options count, and both are proofs that others issued:

  - `:auth_context` — the context of the request that the gateway has verified. In
    production, `Arbor.Security` answers nobody who has not proven who it is.
  - `:approved_invocation` — the receipt for an answered request. A person approves one
    call, with the arguments that go to the server. What the receipt has to match is
    worked out here.

  What a server says about its own tools, such as `readOnlyHint`, is not considered.
  """

  alias Arbor.Contracts.Security.{AuthContext, SignedRequest}
  alias Arbor.Security.ApprovalReceipts

  @typedoc """
  The tool call or resource read to decide about.

  `:uri` is its address, or `nil` when its name fits into no address. The person who
  may have to approve it is shown `:name` and `:arguments`. `:target` describes it in
  an error.
  """
  @type call :: %{
          uri: String.t() | nil,
          action: :execute | :read,
          name: String.t(),
          target: String.t(),
          arguments: map()
        }

  @type decision ::
          :ok | {:ok, :pending_approval, String.t()} | {:error, :unauthorized, String.t()}

  @doc """
  Decide about one call. Only `:ok` lets it go ahead.

  Fails closed: a security subsystem that is not running, a crash, an exit and an
  unknown answer all refuse the call.
  """
  @spec authorize(String.t(), call(), keyword()) :: decision()
  def authorize(agent_id, %{uri: uri} = call, opts) do
    cond do
      not security_available?() ->
        {:error, :unauthorized, "security subsystem unavailable; cannot authorize #{uri}"}

      is_nil(uri) ->
        {:error, :unauthorized, "no capability can cover #{call.target}"}

      true ->
        with :ok <- ask_injected(security_module(), agent_id, call),
             do: ask_trust(agent_id, call, opts)
    end
  rescue
    e ->
      {:error, :unauthorized, "authorization check failed for #{uri}: " <> Exception.message(e)}
  catch
    :exit, reason ->
      {:error, :unauthorized, "authorization check exited for #{uri}: " <> inspect(reason)}
  end

  defp ask_trust(agent_id, %{uri: uri} = call, opts) do
    trust_opts = trust_opts(call, opts) ++ proof(agent_id, Keyword.get(opts, :auth_context))

    case Arbor.Trust.authorize(agent_id, uri, call.action, trust_opts) do
      {:ok, :authorized} ->
        :ok

      {:ok, :pending_approval, request_id} when is_binary(request_id) ->
        {:ok, :pending_approval, request_id}

      # Trust reports it this way when the capability itself demands the approval.
      {:error, {:pending_approval, request_id}} when is_binary(request_id) ->
        {:ok, :pending_approval, request_id}

      {:error, reason} ->
        refuse(agent_id, uri, reason)

      other ->
        refuse(agent_id, uri, {:unexpected_answer, other})
    end
  end

  # A deployment or a test can configure another security module. It can refuse, but
  # its consent does not replace the decision of the trust layer.
  defp ask_injected(Arbor.Security, _agent_id, _call), do: :ok

  defp ask_injected(module, agent_id, %{uri: uri, action: action}) do
    case module.authorize(agent_id, uri, action) do
      {:ok, _} -> :ok
      {:error, reason} -> refuse(agent_id, uri, reason)
    end
  end

  defp trust_opts(call, opts) do
    [receipt_action: call.action, approval_action: call.name, params: call.arguments]
    |> put_unless_nil(:argument_digest, digest(call.arguments))
    |> put_unless_nil(:approved_invocation, Keyword.get(opts, :approved_invocation))
  end

  # The signature has been used up, so it cannot be checked again. As in
  # `Arbor.Actions`, only the typed context for this agent counts.
  defp proof(agent_id, %AuthContext{
         identity_verified: true,
         principal_id: agent_id,
         signed_request: %SignedRequest{agent_id: agent_id} = signed_request
       }),
       do: [signed_request: signed_request, identity_verified: true]

  defp proof(_agent_id, _none), do: []

  # Arguments that have no digest cannot be approved, only allowed.
  defp digest(arguments) do
    case ApprovalReceipts.argument_digest(arguments) do
      {:ok, digest} -> digest
      {:error, _reason} -> nil
    end
  end

  defp put_unless_nil(opts, _key, nil), do: opts
  defp put_unless_nil(opts, key, value), do: Keyword.put(opts, key, value)

  defp refuse(agent_id, uri, :policy_denied),
    do: {:error, :unauthorized, "The trust rules of agent #{agent_id} block #{uri}"}

  defp refuse(agent_id, uri, :invalid_approval_receipt) do
    {:error, :unauthorized,
     "The approval that agent #{agent_id} presents is used up, expired or not for this call: #{uri}"}
  end

  defp refuse(agent_id, uri, :unauthorized),
    do: {:error, :unauthorized, "Agent #{agent_id} lacks capability: #{uri} (:unauthorized)"}

  defp refuse(agent_id, uri, reason) do
    {:error, :unauthorized, "Agent #{agent_id} may not use #{uri} (#{inspect(reason)})"}
  end

  defp security_module do
    Application.get_env(:arbor_gateway, :security_module, Arbor.Security)
  end

  defp security_available? do
    mod = security_module()

    Code.ensure_loaded?(mod) and function_exported?(mod, :authorize, 3) and
      security_running?(mod)
  end

  defp security_running?(Arbor.Security),
    do: Arbor.Security.capability_authorization_available?()

  defp security_running?(_injected), do: true
end
