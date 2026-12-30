defmodule Arbor.Memory.Host.ResourceAuthority do
  @moduledoc """
  Arbor's resource-authorization adapter for the Memory library.

  Keeps the product's Memory URIs, execute action and legacy Security backend
  compatibility in the host. The library supplies only operation and scope data.
  """

  @behaviour Arbor.Memory.Ports.ResourceAuthority

  alias Arbor.Security

  @impl true
  def authorize_operation(caller_id, operation, agent_id, opts)
      when operation in [:init, :cleanup] do
    authorize(caller_id, "arbor://memory/#{operation}/#{agent_id}", opts)
  end

  def authorize_operation(caller_id, operation, agent_id, opts)
      when operation in [:read, :write, :search] do
    authorize_self_scoped_memory(caller_id, Atom.to_string(operation), agent_id, opts)
  end

  def authorize_operation(_caller_id, _operation, _agent_id, _opts),
    do: {:error, :unsupported_memory_operation}

  # Self-scoped memory ops: the agent's own memory is covered by a capability on
  # the canonical parent (`arbor://memory/<op>`), which is what trust policy
  # mints. Another agent's memory still needs the scoped grant. Falls back to
  # the plain scoped check when Security predates the helper.
  defp authorize_self_scoped_memory(caller_id, op, agent_id, opts) do
    scoped = "arbor://memory/#{op}/#{agent_id}"
    parent = "arbor://memory/#{op}"

    if Code.ensure_loaded?(Security) and
         function_exported?(Security, :authorize_self_scoped, 6) and
         security_available?() do
      auth_opts = Keyword.put_new(opts, :verify_identity, false)

      case Security.authorize_self_scoped(
             caller_id,
             scoped,
             agent_id,
             parent,
             :execute,
             auth_opts
           ) do
        {:ok, :authorized} -> :ok
        {:ok, :authorized, _} -> :ok
        {:ok, :pending_approval, _proposal_id} = pending -> pending
        {:error, reason} -> {:error, reason}
      end
    else
      authorize(caller_id, scoped, opts)
    end
  end

  # The product host declares the Security host dependency. These runtime
  # checks retain compatibility with unavailable or older backend modules.
  defp authorize(caller_id, resource_uri, opts) do
    if Code.ensure_loaded?(Security) and
         function_exported?(Security, :authorize, 4) and
         security_available?() do
      # Facade-level auth: identity was already verified by authorize_and_execute
      # at the action layer. Skip identity re-verification here — just check capability.
      auth_opts = Keyword.put_new(opts, :verify_identity, false)

      case Security.authorize(caller_id, resource_uri, :execute, auth_opts) do
        {:ok, :authorized} -> :ok
        {:ok, :authorized, _} -> :ok
        {:ok, :pending_approval, _proposal_id} = pending -> pending
        {:error, reason} -> {:error, reason}
      end
    else
      # H6: pre-fix, this branch returned :ok unconditionally — any time
      # Security was loaded-but-not-running or healthy? returned false,
      # the Memory facade silently authorized every call.
      when_security_unavailable()
    end
  end

  # Keep the product backend fallback private; H6 exercises public Memory calls.
  @spec when_security_unavailable() :: {:error, :security_unavailable}
  defp when_security_unavailable do
    {:error, :security_unavailable}
  end

  defp security_available? do
    # Check that the Security GenServer is actually running, not just module loaded
    if function_exported?(Security, :healthy?, 0) do
      try do
        Security.healthy?()
      rescue
        _ -> false
      catch
        :exit, _ -> false
      end
    else
      true
    end
  end
end
