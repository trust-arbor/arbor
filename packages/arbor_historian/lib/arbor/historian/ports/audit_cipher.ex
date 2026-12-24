defmodule Arbor.Historian.Ports.AuditCipher do
  @moduledoc false
  @behaviour Arbor.Historian.Contracts.AuditCipher
  alias Arbor.Historian.Config

  # Whether the host has a provider. It says nothing about the key behind it.
  def configured?, do: Config.audit_cipher() not in [nil, false]

  @impl true
  def seal(content, context) do
    case invoke(:seal, [content, context]) do
      {:ok, sealed} when is_map(sealed) and not is_struct(sealed) -> {:ok, sealed}
      {:error, reason} when is_atom(reason) -> {:error, reason}
      _other -> {:error, :audit_cipher_unavailable}
    end
  end

  @impl true
  def open(sealed, context) do
    case invoke(:open, [sealed, context]) do
      {:ok, content} when is_binary(content) -> {:ok, content}
      {:error, reason} when is_atom(reason) -> {:error, reason}
      _other -> {:error, :audit_cipher_unavailable}
    end
  end

  defp invoke(function, args) do
    provider = Config.audit_cipher()

    if is_atom(provider) and provider not in [nil, true, false, __MODULE__] and
         Code.ensure_loaded?(provider) and
         function_exported?(provider, :seal, 2) and function_exported?(provider, :open, 2),
       do: apply(provider, function, args),
       else: {:error, :audit_cipher_unavailable}
  rescue
    _ -> {:error, :audit_cipher_unavailable}
  catch
    _, _ -> {:error, :audit_cipher_unavailable}
  end
end
