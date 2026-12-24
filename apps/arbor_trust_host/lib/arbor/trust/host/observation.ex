defmodule Arbor.Trust.Host.Observation do
  @moduledoc """
  Trust's reports, delivered through the public Signals facade.

  Events of a restricted category, such as every decision about an approval, are
  stored as well. On a host that has no store for them only the signal goes out, and a
  report with `required: true` is answered with `:unstored`.
  """
  use Boundary, top_level?: true, deps: [Arbor.Trust, Arbor.Signals], exports: []
  @behaviour Arbor.Trust.Contracts.Observation
  @impl true
  def emit(category, type, data, opts) do
    cond do
      Keyword.has_key?(opts, :stream_id) ->
        Arbor.Signals.durable_emit(category, type, data, opts)

      # Security stores every pass as `authorization_granted`. This one adds nothing.
      type == :approval_auto ->
        Arbor.Signals.emit(category, type, data, opts)

      category in Arbor.Signals.restricted_topics() ->
        category |> Arbor.Signals.durable_emit(type, data, opts) |> unstored()

      true ->
        Arbor.Signals.emit(category, type, data, opts)
    end
  end

  defp unstored({:error, :restricted_durable_encryption_unavailable}), do: :unstored
  defp unstored(result), do: result
end
