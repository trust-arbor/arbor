defmodule Arbor.Memory.SignalProvenance do
  @moduledoc false

  alias Arbor.Contracts.Security.Taint
  alias Arbor.Memory.SignalProviders

  def bind_durable_provenance(payload, taint) do
    with {:ok, provider} <- SignalProviders.provenance(),
         do: provider.bind_durable_provenance(payload, taint)
  end

  def resolve_durable_provenance(persisted, payload) do
    result =
      with {:ok, provider} <- SignalProviders.provenance(),
           do: provider.resolve_durable_provenance(persisted, payload)

    case result do
      {:ok, %Taint{}, status} = resolved
      when status in [:verified, :legacy_unlabeled, :invalid_durable_provenance] ->
        resolved

      _ ->
        {:ok, Taint.invalid_durable_provenance(), :invalid_durable_provenance}
    end
  end
end
