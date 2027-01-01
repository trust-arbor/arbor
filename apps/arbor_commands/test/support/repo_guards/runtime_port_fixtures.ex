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

defmodule Arbor.RepoGuards.RuntimePortFixtures.ReboundRole do
  alias Arbor.Actions.Runtime.Config, as: RuntimeConfig
  @moduledoc false
  def current(replacement) do
    provider = provider!(:invocation_audit)
    _ = provider
    provider = replacement
    provider.current_id()
  end

  defp provider!(role), do: RuntimeConfig.module!(role)
end

defmodule Arbor.RepoGuards.RuntimePortFixtures.ShadowedRole do
  alias Arbor.Actions.Runtime.Config, as: RuntimeConfig
  @moduledoc false
  def current(replacement) do
    provider = provider!(:invocation_audit)
    _ = provider
    callback = fn provider -> provider.current_id() end
    callback.(replacement)
  end

  defp provider!(role), do: RuntimeConfig.module!(role)
end
