defmodule Arbor.Actions.Observations do
  @moduledoc "Optional safe action observations; unavailable or invalid projections emit nothing."
  alias Arbor.Actions.Runtime.{Config, Payload}

  def emit_started(module, params), do: emit_projected(:started, module, params)
  def emit_completed(module, result), do: emit_projected(:completed, module, result)
  def emit_failed(module, error), do: emit_projected(:failed, module, error)

  def emit_event(type, data) when is_atom(type) and is_map(data) do
    with {:ok, signals} <- Config.module(:signals) do
      signals.emit(Config.topic!(:action), type, data)
    else
      _ -> :ok
    end
  rescue
    _ -> :ok
  catch
    _, _ -> :ok
  end

  defp emit_projected(type, module, value) do
    with {:ok, projector} <- Config.module(:observation_payload),
         {:ok, data} when is_map(data) <-
           projector.project(type, module, value, fn -> ordinary(type, module, value) end) do
      emit_event(type, data)
    else
      _ -> :ok
    end
  rescue
    _ -> :ok
  catch
    _, _ -> :ok
  end

  defp ordinary(:started, module, params),
    do: %{action: module.name(), params: Payload.sanitize_params(params)}

  defp ordinary(:completed, module, result),
    do: %{action: module.name(), result: Payload.sanitize_result(result)}

  defp ordinary(:failed, module, error), do: %{action: module.name(), error: inspect(error)}
end
