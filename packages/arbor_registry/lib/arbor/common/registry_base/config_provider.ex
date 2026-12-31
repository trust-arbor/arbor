defmodule Arbor.Common.RegistryBase.ConfigProvider do
  @moduledoc """
  Host-owned, late-bound registry options. Getters are called separately on
  every use; their results are never cached by the registry.
  """
  @callback registry_distribution_policy() :: module() | nil
  @callback registry_lock_core_timeout() :: timeout()

  @doc "Validate the optional provider interface before an instance allocates resources."
  @spec validate(term()) :: :ok | {:stop, :invalid_registry_config_provider}
  def validate(nil), do: :ok

  def validate(provider) when is_atom(provider) do
    if Code.ensure_loaded?(provider) and
         function_exported?(provider, :registry_distribution_policy, 0) and
         function_exported?(provider, :registry_lock_core_timeout, 0) do
      :ok
    else
      {:stop, :invalid_registry_config_provider}
    end
  end

  def validate(_), do: {:stop, :invalid_registry_config_provider}

  @doc """
  Read one host getter without caching. Nil has the standalone defaults;
  configured getter faults propagate to the instance's existing fault handling.
  Instances validate the provider before startup; this function does not turn
  an invalid configured provider into an absent one.
  """
  @spec read(term(), :registry_distribution_policy | :registry_lock_core_timeout) :: term()
  def read(nil, :registry_distribution_policy), do: nil
  def read(nil, :registry_lock_core_timeout), do: 60_000

  def read(provider, callback)
      when callback in [:registry_distribution_policy, :registry_lock_core_timeout],
      do: apply(provider, callback, [])
end
