defmodule Arbor.Actions.Composition do
  alias Arbor.Actions.Runtime.Config, as: RuntimeConfig

  @moduledoc "Validate the compiled runtime bindings before starting a host's effectful children."
  def validate, do: RuntimeConfig.check_all()
end
