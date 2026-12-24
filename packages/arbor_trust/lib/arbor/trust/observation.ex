defmodule Arbor.Trust.Observation do
  @moduledoc """
  Optional trusted observation adapter, with no implicit product provider.

  `emit/4` always returns `:ok`: a decision must not change because nobody could
  observe it. Without a configured provider there is nothing to report. `record/3`
  is for the few events without which a decision must not take effect.

  A configured provider that does not take an event loses it, so every loss
  executes `[:arbor, :trust, :observation, :dropped]` with `%{count: 1}` and
  `:provider`, `:reason`, `:category` and `:type` as metadata. The log gets one
  warning a minute for each provider and reason. The reasons are

    * `:provider_unavailable` - not a loadable module that exports `emit/4`
    * `:provider_error` - the provider returned `:error` or `{:error, _}`
    * `:provider_raised` - the provider raised, threw or exited

  Neither the event data nor what the provider returned or raised is reported,
  because either can hold what the event was about.
  """
  require Logger

  @dropped_event [:arbor, :trust, :observation, :dropped]
  @warning_interval_ms 60_000

  def emit(category, type, data, opts \\ []) do
    provider = Application.get_env(:arbor_trust, :observation)

    with {:dropped, reason} <- deliver(provider, category, type, data, opts) do
      report_drop(provider, reason, category, type)
    end

    :ok
  end

  @doc """
  Report what must not take effect without a record.

  `:ok` means that the host stored it, or that it keeps no such records. That
  is so without a provider and for the provider's answer `:unstored`. Every other
  answer is an error, and the caller refuses what it was about to do.
  """
  @spec record(atom(), atom(), map()) :: :ok | {:error, :observation_not_stored}
  def record(category, type, data) do
    provider = Application.get_env(:arbor_trust, :observation)

    case deliver(provider, category, type, data, required: true) do
      :ok ->
        :ok

      {:dropped, reason} ->
        report_drop(provider, reason, category, type)
        {:error, :observation_not_stored}
    end
  end

  defp deliver(nil, _category, _type, _data, _opts), do: :ok

  defp deliver(provider, category, type, data, opts) do
    if is_atom(provider) and Code.ensure_loaded?(provider) and
         function_exported?(provider, :emit, 4) do
      case provider.emit(category, type, data, opts) do
        :error -> {:dropped, :provider_error}
        {:error, _reason} -> {:dropped, :provider_error}
        answer when answer in [:ok, :unstored] -> :ok
        _unknown -> if opts[:required], do: {:dropped, :provider_error}, else: :ok
      end
    else
      {:dropped, :provider_unavailable}
    end
  rescue
    _ -> {:dropped, :provider_raised}
  catch
    _, _ -> {:dropped, :provider_raised}
  end

  defp report_drop(provider, reason, category, type) do
    # A value that is not a module name is a configuration mistake of any shape.
    provider = if is_atom(provider), do: provider, else: :not_a_module

    :telemetry.execute(@dropped_event, %{count: 1}, %{
      provider: provider,
      reason: reason,
      category: category,
      type: type
    })

    if warning_due?(provider, reason) do
      Logger.warning(
        "Trust observation dropped #{inspect(category)}/#{inspect(type)}: " <>
          "#{reason} (#{inspect(provider)}). Further drops for this reason are " <>
          "logged at most once a minute."
      )
    end
  end

  # A broken provider drops the events of every agent, so the warnings share one
  # clock per provider and reason. The atomic lets one of several emitters log.
  defp warning_due?(provider, reason) do
    clock = warning_clock({__MODULE__, provider, reason})
    now = System.monotonic_time(:millisecond)
    last = :atomics.get(clock, 1)

    (last == 0 or now - last >= @warning_interval_ms) and
      :atomics.compare_exchange(clock, 1, last, now) == :ok
  end

  defp warning_clock(key) do
    with nil <- :persistent_term.get(key, nil) do
      clock = :atomics.new(1, [])
      :persistent_term.put(key, clock)
      clock
    end
  end
end
