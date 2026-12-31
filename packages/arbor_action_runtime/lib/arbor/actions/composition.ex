defmodule Arbor.Actions.Composition do
  @moduledoc "Validate the compiled runtime bindings before starting a host's effectful children."
  def validate, do: Arbor.Actions.Runtime.Config.check_all()
end
