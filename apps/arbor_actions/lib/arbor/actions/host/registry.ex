defmodule Arbor.Actions.Host.Registry do
  @moduledoc false
  @behaviour Arbor.Contracts.ActionRuntime.Registry
  def resolve(name) do
    if Process.whereis(Arbor.Common.ActionRegistry),
      do: Arbor.Common.ActionRegistry.resolve(name),
      else: {:error, :not_found}
  end
end
