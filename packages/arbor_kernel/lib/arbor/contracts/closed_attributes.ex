defmodule Arbor.Contracts.ClosedAttributes do
  @moduledoc """
  Normalizes attributes for contracts whose accepted keys are fixed.

  Accepts atom keys and their string spellings without interning atoms. Rejects
  unknown keys and duplicate spellings instead of silently taking one value.
  """

  @type attribute_error :: :invalid_attrs | :unknown_attribute | :duplicate_attribute

  @doc "Return an atom-keyed map of the supplied attributes from the allowed keys."
  @spec extract(keyword() | map(), [atom()]) :: {:ok, map()} | {:error, attribute_error()}
  def extract(attrs, allowed_keys) when is_list(allowed_keys) do
    with {:ok, pairs} <- attribute_pairs(attrs),
         :ok <- validate_attribute_keys(pairs, allowed_keys) do
      Enum.reduce_while(allowed_keys, {:ok, %{}}, fn key, {:ok, normalized} ->
        matches =
          Enum.filter(pairs, fn {candidate, _value} -> attribute_key?(candidate, key) end)

        case matches do
          [] -> {:cont, {:ok, normalized}}
          [{_source_key, value}] -> {:cont, {:ok, Map.put(normalized, key, value)}}
          _duplicates -> {:halt, {:error, :duplicate_attribute}}
        end
      end)
    end
  end

  defp attribute_pairs(attrs) when is_map(attrs), do: {:ok, Map.to_list(attrs)}

  defp attribute_pairs(attrs) when is_list(attrs) do
    if Enum.all?(attrs, &match?({_key, _value}, &1)) do
      {:ok, attrs}
    else
      {:error, :invalid_attrs}
    end
  end

  defp attribute_pairs(_), do: {:error, :invalid_attrs}

  defp validate_attribute_keys(pairs, allowed_keys) do
    if Enum.all?(pairs, fn {candidate, _value} ->
         Enum.any?(allowed_keys, &attribute_key?(candidate, &1))
       end) do
      :ok
    else
      {:error, :unknown_attribute}
    end
  end

  defp attribute_key?(candidate, key) do
    candidate == key or candidate == Atom.to_string(key)
  end
end
