defmodule Arbor.Memory.SourceIdentities do
  @moduledoc false

  @spec prefixes() ::
          {:ok, %{memory: String.t(), bridge: String.t()}}
          | {:error, :invalid_signal_source_prefixes}
  def prefixes do
    case Application.get_env(:arbor_memory, :signal_source_prefixes) do
      %{memory: memory, bridge: bridge} = prefixes when map_size(prefixes) == 2 ->
        if valid_prefix?(memory) and valid_prefix?(bridge),
          do: {:ok, prefixes},
          else: {:error, :invalid_signal_source_prefixes}

      _ ->
        {:error, :invalid_signal_source_prefixes}
    end
  end

  @spec resolve(term()) :: %{memory: String.t(), bridge: String.t()}
  def resolve(agent_id) do
    suffix = "#{agent_id}"

    case prefixes() do
      {:ok, prefixes} ->
        %{memory: prefixes.memory <> suffix, bridge: prefixes.bridge <> suffix}

      {:error, :invalid_signal_source_prefixes} ->
        raise ArgumentError,
              "explicit valid memory and bridge signal source prefixes are required"
    end
  end

  defp valid_prefix?(prefix) when is_binary(prefix) and byte_size(prefix) > 0,
    do: String.valid?(prefix) and not String.contains?(prefix, <<0>>)

  defp valid_prefix?(_prefix), do: false
end
