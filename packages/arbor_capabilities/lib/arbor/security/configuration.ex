defmodule Arbor.Security.Configuration do
  @moduledoc """
  Read-only Security configuration visible to consuming libraries.

  These readers retain the host's configured values and Security's frozen
  enforcement and durable-path claims. Configuration and freeze operations
  remain internal to the Security host.
  """

  alias Arbor.Security.Config

  @doc "Whether signed identity verification is required for authorization."
  @spec identity_verification_enabled?() :: boolean()
  defdelegate identity_verification_enabled?(), to: Config

  @doc "Whether capabilities must carry a valid issuer signature."
  @spec capability_signing_required?() :: boolean()
  defdelegate capability_signing_required?(), to: Config

  @doc "Whether delegated capabilities require chain verification."
  @spec delegation_chain_verification_enabled?() :: boolean()
  defdelegate delegation_chain_verification_enabled?(), to: Config

  @doc "Whether authorization enforces capability constraints."
  @spec constraint_enforcement_enabled?() :: boolean()
  defdelegate constraint_enforcement_enabled?(), to: Config

  @doc "The host-selected invocation audit mode."
  @spec invocation_audit_mode() :: term()
  defdelegate invocation_audit_mode(), to: Config

  @doc "The frozen absolute authority root, or a not-frozen error."
  @spec authority_root() :: {:ok, String.t()} | {:error, :authority_root_not_frozen}
  defdelegate authority_root(), to: Config

  @doc "The frozen independent revocation-ledger path, or a not-frozen error."
  @spec revocation_ledger_path() :: {:ok, String.t()} | {:error, :authority_root_not_frozen}
  defdelegate revocation_ledger_path(), to: Config

  @doc "The validated host-supplied signing-key owner roles, or an invalid-roles error."
  @spec signing_key_owner_roles() :: {:ok, map()} | {:error, :invalid_signing_key_owner_roles}
  defdelegate signing_key_owner_roles(), to: Config
end
