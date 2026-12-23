defmodule Arbor.Gateway.Signals.Router do
  @moduledoc """
  HTTP router for signal ingestion from external sources.

  Receives signals from Claude Code hooks and other external emitters,
  validates them, and emits them onto the Arbor signal bus.

  Mounted at `/api/signals` by the main Gateway router.

  ## Endpoints

  - `POST /:source/:type` — Emit a signal from an external source

  ## Supported Sources

  - `claude` — Claude Code session hooks (session lifecycle, tool usage, etc.)
  - `sdlc` — SDLC pipeline events (session lifecycle for auto-hand processing)

  ## Callers

  Every signal names who sent it. The authenticated agent or person goes into
  the signal's metadata as `:source_principal`, and a `source_principal` in the
  request body is dropped. The shared API key names nobody, so a request that
  has only that is refused.

  ## Responses

  - `202` — the signal is on the bus
  - `400` — unknown source or type, or `payload_too_deep` (more than 8 levels)
  - `403` — `principal_required`
  - `413` — `payload_too_large` (more than 64 KiB)
  - `503` — `signals_unavailable`: the bus did not take the signal
  """

  use Plug.Router

  require Logger

  plug(:match)
  plug(:dispatch)

  alias Arbor.Common.SafeAtom

  # The signal store keeps up to 10,000 signals in memory, so one signal has to
  # stay well below the size of a request body.
  @max_payload_bytes 65_536
  @max_payload_depth 8

  # Allowed signal types per source — prevents atom exhaustion from untrusted input
  @allowed_claude_types ~w(
    session_start session_end subagent_stop notification
    tool_used idle permission_request pre_compact
    pre_tool_use user_prompt
  )a

  @allowed_sdlc_types ~w(
    session_started session_complete
  )a

  # POST /api/signals/:source/:type — Ingest a signal from an external source
  #
  # Request body: JSON payload (varies by type)
  # Response: 202 Accepted
  post "/:source/:type" do
    with {:ok, principal} <- source_principal(conn),
         {:ok, validated_source} <- validate_source(source),
         {:ok, validated_type} <- validate_type(validated_source, type),
         {:ok, payload} <- validate_payload(conn.body_params),
         :ok <- emit_signal(validated_source, validated_type, payload, principal) do
      respond(conn, 202, %{status: "accepted"})
    else
      {:error, status, reason} ->
        Logger.debug("Signal rejected: #{reason}", source: source, type: type)
        respond(conn, status, %{status: "rejected", reason: reason})
    end
  end

  match _ do
    send_resp(conn, 404, "Not found")
  end

  # Private helpers

  defp source_principal(%{assigns: %{agent_id: principal}})
       when is_binary(principal) and principal != "",
       do: {:ok, principal}

  defp source_principal(_conn), do: {:error, 403, "principal_required"}

  defp validate_source("claude"), do: {:ok, :claude}
  defp validate_source("sdlc"), do: {:ok, :sdlc}
  defp validate_source(source), do: {:error, 400, "unknown source: #{source}"}

  defp validate_type(:claude, type), do: allowed_type(type, @allowed_claude_types)
  defp validate_type(:sdlc, type), do: allowed_type(type, @allowed_sdlc_types)

  defp allowed_type(type, allowed) do
    case SafeAtom.to_allowed(type, allowed) do
      {:ok, atom} -> {:ok, atom}
      {:error, _} -> {:error, 400, "unknown type: #{type}"}
    end
  end

  defp validate_payload(%Plug.Conn.Unfetched{}), do: {:ok, %{}}

  defp validate_payload(params) do
    cond do
      :erlang.external_size(params) > @max_payload_bytes -> {:error, 413, "payload_too_large"}
      not nested_within?(params, @max_payload_depth) -> {:error, 400, "payload_too_deep"}
      true -> {:ok, Map.delete(params, "source_principal")}
    end
  end

  defp nested_within?(%{} = map, levels),
    do: levels > 0 and Enum.all?(Map.values(map), &nested_within?(&1, levels - 1))

  defp nested_within?(list, levels) when is_list(list),
    do: levels > 0 and Enum.all?(list, &nested_within?(&1, levels - 1))

  defp nested_within?(_scalar, _levels), do: true

  defp emit_signal(source, type, payload, principal) do
    case Arbor.Signals.emit(source, type, payload, metadata: %{source_principal: principal}) do
      :ok -> :ok
      {:error, reason} -> emit_failed(source, type, inspect(reason))
    end
  rescue
    e -> emit_failed(source, type, Exception.message(e))
  catch
    :exit, reason -> emit_failed(source, type, "exit: " <> inspect(reason))
  end

  defp emit_failed(source, type, detail) do
    Logger.warning("Failed to emit signal: #{detail}", source: source, type: type)
    {:error, 503, "signals_unavailable"}
  end

  defp respond(conn, status, body) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, Jason.encode!(body))
  end
end
