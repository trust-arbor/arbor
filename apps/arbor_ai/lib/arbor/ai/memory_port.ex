defmodule Arbor.AI.MemoryPort do
  @moduledoc """
  Resolve AI's optional Memory provider for one prompt or thinking operation.

  Each caller names the callbacks it needs before making any provider call, so
  a partially configured provider follows that operation's unavailable path.
  Once selected, the same provider serves all callbacks in that operation.
  """

  require Logger

  @config_key :memory_provider_module

  @spec provider_for(atom(), [{atom(), non_neg_integer()}]) :: {:ok, module()} | :unavailable
  def provider_for(operation, callbacks) when is_atom(operation) and is_list(callbacks) do
    case Application.fetch_env(:arbor_ai, @config_key) do
      :error ->
        :unavailable

      {:ok, module} ->
        if is_atom(module) and module != nil and Code.ensure_loaded?(module) and
             Enum.all?(callbacks, fn {name, arity} -> function_exported?(module, name, arity) end) do
          {:ok, module}
        else
          # The diagnostic contains only a fixed operation name, never provider data.
          Logger.warning("configured AI Memory provider unavailable for #{operation}")
          :unavailable
        end
    end
  end
end
