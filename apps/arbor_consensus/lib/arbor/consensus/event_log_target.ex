defmodule Arbor.Consensus.EventLogTarget do
  @moduledoc false

  @type operation :: :append | :read
  @type resolved :: {:ok, atom(), module(), keyword()} | :disabled | {:error, :invalid_event_log}

  @spec resolve(term(), operation()) :: resolved()
  def resolve(nil, _operation), do: :disabled

  def resolve({backend, opts}, operation) when operation in [:append, :read] do
    with true <- valid_keyword?(opts),
         [{:name, name}] <- Enum.filter(opts, fn {key, _value} -> key == :name end),
         true <- is_atom(name) and not is_nil(name),
         true <- valid_backend?(backend, operation) do
      {:ok, name, backend, opts}
    else
      _ -> {:error, :invalid_event_log}
    end
  end

  def resolve(_target, _operation), do: {:error, :invalid_event_log}

  defp valid_keyword?([]), do: true
  defp valid_keyword?([{key, _value} | rest]) when is_atom(key), do: valid_keyword?(rest)
  defp valid_keyword?(_opts), do: false

  defp valid_backend?(backend, :append) when is_atom(backend) do
    Code.ensure_loaded?(backend) and function_exported?(backend, :append, 3)
  end

  defp valid_backend?(backend, :read) when is_atom(backend) do
    Code.ensure_loaded?(backend) and function_exported?(backend, :read_stream, 2)
  end

  defp valid_backend?(_backend, _operation), do: false
end
