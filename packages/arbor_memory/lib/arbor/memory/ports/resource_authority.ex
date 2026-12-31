defmodule Arbor.Memory.Ports.ResourceAuthority do
  @moduledoc """
  Host-supplied resource admission for ordinary and private-conversation Memory calls.

  The host translates an operation and target into its authorization vocabulary.
  Provider selection comes from trusted application configuration, never operation
  arguments. Unbound Memory starts normally and refuses calls reaching this port
  with `:security_unavailable`. Earlier request/private-admission checks still run.

  Scope options retain the caller's existing session, task and principal scope.
  The host owns identity-verification policy and must restrict a parent resource
  grant to the caller's own target. Another target requires its scoped grant.

  Pending results and provider failures retain their existing caller behavior;
  this contract neither grants authority nor manufactures an approved result.
  """

  @type operation :: :init | :cleanup | :read | :write | :search
  @type result :: :ok | {:error, term()} | {:ok, :pending_approval, term()}

  @callback authorize_operation(String.t(), operation(), String.t(), keyword()) :: result()
end
