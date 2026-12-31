defmodule Arbor.Memory.Ports.ModelCatalogue do
  @moduledoc """
  Host-supplied model context sizes for Memory's token budgets.

  Configure `:arbor_memory, :model_catalogue_provider` with a module implementing
  the needed query. An unknown binary model ID still returns an integer, using
  the provider's own default. Memory adds no fallback, result normalization,
  sorting or exception handling. Pure explicit-size operations do not use this
  port, and Memory may start without a provider.
  """

  @callback context_size(String.t()) :: non_neg_integer()
  @callback known_models() ::
              [
                {String.t(),
                 %{required(:context_size) => non_neg_integer(), optional(atom()) => term()}}
              ]
end
