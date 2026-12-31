defmodule Arbor.Common.RegistryBase.ConfigProvider do
  @moduledoc """
  Host-owned, late-bound registry options. Getters are called separately on
  every use; their results are never cached by the registry.
  """
  @callback registry_distribution_policy() :: module() | nil
  @callback registry_lock_core_timeout() :: timeout()
end
