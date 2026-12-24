defmodule Arbor.Historian.Host.AuditCipher do
  @moduledoc "Seals security events with the installation's master key, which stays in Security."
  @behaviour Arbor.Historian.Contracts.AuditCipher
  @impl true
  def seal(content, context), do: Arbor.Security.seal_audit_record(content, context)
  @impl true
  def open(sealed, context), do: Arbor.Security.open_audit_record(sealed, context)
end
