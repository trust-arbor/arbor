defmodule Arbor.Memory.AIProvider do
  @moduledoc false

  @type operation :: :generate_text | :embed | :egress_tier_for

  @spec resolve(operation()) :: {:ok, module()} | {:error, :ai_provider_unavailable}
  def resolve(operation) when operation in [:generate_text, :embed, :egress_tier_for] do
    provider = Application.get_env(:arbor_memory, :ai_provider_module)

    if is_atom(provider) and Code.ensure_loaded?(provider) and
         function_exported?(provider, operation, 2) do
      {:ok, provider}
    else
      {:error, :ai_provider_unavailable}
    end
  end

  def resolve(_operation), do: {:error, :ai_provider_unavailable}
end
