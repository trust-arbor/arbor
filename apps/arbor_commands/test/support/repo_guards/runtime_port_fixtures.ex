defmodule Arbor.RepoGuards.RuntimePortFixtures.CorrectRole do
  alias Arbor.Actions.Runtime.Config, as: RuntimeConfig

  @moduledoc false
  def current, do: provider!(:invocation_audit).current_id()
  defp provider!(role), do: RuntimeConfig.module!(role)
end

defmodule Arbor.RepoGuards.RuntimePortFixtures.WrongRole do
  alias Arbor.Actions.Runtime.Config, as: RuntimeConfig

  @moduledoc false
  def current, do: provider!(:trust).current_id()
  defp provider!(role), do: RuntimeConfig.module!(role)
end
