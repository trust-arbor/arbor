defmodule Arbor.Contracts.Security.SigningAuthority.Validator do
  @moduledoc false

  alias Arbor.Contracts.ClosedAttributes

  @token_min_bytes 16

  @type principal_id :: String.t()
  @type attribute_error :: ClosedAttributes.attribute_error()

  @doc false
  @spec extract_attributes(keyword() | map(), [atom()]) ::
          {:ok, map()} | {:error, attribute_error()}
  defdelegate extract_attributes(attrs, allowed_keys), to: ClosedAttributes, as: :extract

  @spec validate_token(term()) :: :ok | {:error, :invalid_token | :token_too_short | :zero_token}
  def validate_token(token) when is_binary(token) and byte_size(token) >= @token_min_bytes do
    if token == :binary.copy(<<0>>, byte_size(token)) do
      {:error, :zero_token}
    else
      :ok
    end
  end

  def validate_token(token) when is_binary(token), do: {:error, :token_too_short}
  def validate_token(_), do: {:error, :invalid_token}

  @doc """
  Validate an authority principal id without rewriting accepted bytes.

  Accepts only non-empty binaries in the `agent_` or `human_` namespaces.
  Invalid UTF-8 and embedded NUL bytes fail closed. Accepted values are
  compared and stored byte-for-byte — never trimmed or normalized.
  """
  @spec validate_principal_id(term()) :: :ok | {:error, :invalid_principal_id}
  def validate_principal_id(id) when is_binary(id) and byte_size(id) > 0 do
    cond do
      not String.valid?(id) ->
        {:error, :invalid_principal_id}

      String.contains?(id, <<0>>) ->
        {:error, :invalid_principal_id}

      String.starts_with?(id, "agent_") or String.starts_with?(id, "human_") ->
        :ok

      true ->
        {:error, :invalid_principal_id}
    end
  end

  def validate_principal_id(_), do: {:error, :invalid_principal_id}

  @spec validate_purpose(term()) :: :ok | {:error, :invalid_purpose}
  def validate_purpose(purpose) when is_boolean(purpose), do: {:error, :invalid_purpose}
  def validate_purpose(purpose) when is_atom(purpose) and not is_nil(purpose), do: :ok

  def validate_purpose(purpose) when is_binary(purpose) do
    if String.trim(purpose) == "", do: {:error, :invalid_purpose}, else: :ok
  end

  def validate_purpose(_), do: {:error, :invalid_purpose}
end
