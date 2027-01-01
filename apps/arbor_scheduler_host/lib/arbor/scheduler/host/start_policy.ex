defmodule Arbor.Scheduler.Host.StartPolicy do
  @moduledoc false

  # OTP's :started records describe restart policy, not process liveness.
  # The caller separately validates the same live Core instance on both sides
  # of this observation. Malformed or contradictory records fail closed.
  def compatible?(records, expected) when expected in [:permanent, :transient, :temporary],
    do: records?(records, expected, 0)

  def compatible?(_, _), do: false

  defp records?([], _expected, count), do: count == 1

  defp records?([{:arbor_scheduler, expected} | rest], expected, 0),
    do: records?(rest, expected, 1)

  defp records?([{:arbor_scheduler, _} | _], _expected, _count), do: false

  defp records?([{app, type} | rest], expected, count)
       when is_atom(app) and type in [:permanent, :transient, :temporary],
       do: records?(rest, expected, count)

  defp records?(_, _, _), do: false
end
