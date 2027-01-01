defmodule Arbor.Actions.Host.Registry do
  alias Arbor.Common.ActionRegistry, as: CommonActionRegistry

  @moduledoc false
  @behaviour Arbor.Contracts.ActionRuntime.Registry
  def resolve(name) do
    if Process.whereis(Arbor.Common.ActionRegistry),
      do: CommonActionRegistry.resolve(name),
      else: {:error, :not_found}
  end
end
