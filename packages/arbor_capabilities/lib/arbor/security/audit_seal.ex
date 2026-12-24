defmodule Arbor.Security.AuditSeal do
  @moduledoc false
  # The form in which security events are stored. A record names its key, so that
  # a later key does not make the older records look damaged. The context says where
  # the record belongs. It is authenticated together with the content, so a record
  # that was copied to another place does not open there.

  alias Arbor.Security.SigningKeyStore

  @domain "arbor.security.audit_record.v1"
  @max_context_parts 8

  @spec seal(binary(), [String.t()]) :: {:ok, map()} | {:error, atom()}
  def seal(content, context) when is_binary(content) do
    with {:ok, aad} <- aad(context),
         {:ok, sealed} <- SigningKeyStore.encrypt_audit_record(content, aad) do
      {:ok,
       %{
         "v" => 1,
         "key" => sealed.key_id,
         "iv" => Base.encode64(sealed.iv),
         "tag" => Base.encode64(sealed.tag),
         "ct" => Base.encode64(sealed.ciphertext)
       }}
    end
  end

  def seal(_content, _context), do: {:error, :invalid_audit_record}

  @spec open(map(), [String.t()]) :: {:ok, binary()} | {:error, atom()}
  def open(%{"v" => 1, "key" => key_id, "iv" => iv, "tag" => tag, "ct" => ct}, context)
      when is_binary(key_id) and is_binary(iv) and is_binary(tag) and is_binary(ct) do
    with {:ok, aad} <- aad(context),
         {:ok, <<_::binary-size(12)>> = iv} <- Base.decode64(iv),
         {:ok, <<_::binary-size(16)>> = tag} <- Base.decode64(tag),
         {:ok, ct} <- Base.decode64(ct) do
      SigningKeyStore.decrypt_audit_record(key_id, ct, iv, tag, aad)
    else
      {:error, reason} -> {:error, reason}
      _malformed -> {:error, :invalid_audit_record}
    end
  end

  def open(_record, _context), do: {:error, :invalid_audit_record}

  # Each part carries its length, so ["ab", "c"] and ["a", "bc"] differ.
  defp aad([_ | _] = parts) when length(parts) <= @max_context_parts do
    if Enum.all?(parts, &(is_binary(&1) and &1 != "")),
      do:
        {:ok,
         for(part <- [@domain | parts], into: <<>>, do: <<byte_size(part)::32, part::binary>>)},
      else: {:error, :invalid_audit_context}
  end

  defp aad(_context), do: {:error, :invalid_audit_context}
end
