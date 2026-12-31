defmodule Arbor.RepoGuards.RuntimePortFixtures.CorrectRole do
  @moduledoc false
  def current, do: provider!(:invocation_audit).current_id()
  defp provider!(role), do: Arbor.Actions.Runtime.Config.module!(role)
end

defmodule Arbor.RepoGuards.RuntimePortFixtures.WrongRole do
  @moduledoc false
  def current, do: provider!(:trust).current_id()
  defp provider!(role), do: Arbor.Actions.Runtime.Config.module!(role)
end
