defmodule Arbor.AI.AcpSession.CodexAdapter do
  @moduledoc """
  ExMCP's Codex adapter, held to the mode in which Codex asks Arbor for approval.

  The adapter keeps a mode for each session and sends it with every turn. It takes the
  mode over from what the Codex server reports, and there "Codex asks the client" can look
  like "Codex answers its own requests". So the mode is set again when a session starts
  and in front of every prompt. A change in between has no effect on what Codex is told.

  A refusal goes to Codex as `decline`: the command or edit is not done and the turn goes
  on. For some requests the adapter offers `cancel` as the only refusal, and that ends the
  turn. `cancel` remains the answer when the prompt itself is cancelled.
  """

  @behaviour ExMCP.ACP.Adapter

  alias ExMCP.ACP.Adapters.Codex

  @mode "read-only"
  @session_starts ["session/new", "session/load", "session/resume"]

  # The bridge looks which callbacks an adapter has, so this one has the same.
  for {name, arity} <- ExMCP.ACP.Adapter.behaviour_info(:callbacks),
      {name, arity} != {:translate_outbound, 2},
      {name, arity} in Codex.__info__(:functions) do
    @impl true
    defdelegate unquote(name)(unquote_splicing(Macro.generate_arguments(arity, __MODULE__))),
      to: Codex
  end

  @impl true
  def translate_outbound(%{"method" => method, "params" => params} = message, state)
      when method in @session_starts do
    Codex.translate_outbound(%{message | "params" => Map.put(params, "modeId", @mode)}, state)
  end

  def translate_outbound(%{"method" => "session/prompt", "params" => params} = message, state) do
    set_mode = %{
      "method" => "session/set_mode",
      "params" => %{"sessionId" => params["sessionId"], "modeId" => @mode}
    }

    case Codex.translate_outbound(set_mode, state) do
      {:messages_and_reply, _messages, _result, state} -> Codex.translate_outbound(message, state)
      {:error, _reason, _state} = error -> error
    end
  end

  def translate_outbound(
        %{"result" => %{"outcome" => %{"outcome" => "selected"}}} = answer,
        state
      ) do
    with {:ok, data, state} when data != :skip <- Codex.translate_outbound(answer, state) do
      {:ok, decline(data), state}
    end
  end

  def translate_outbound(message, state), do: Codex.translate_outbound(message, state)

  defp decline(data) do
    case data |> IO.iodata_to_binary() |> Jason.decode!() do
      %{"result" => %{"decision" => "cancel"}} = reply ->
        [Jason.encode!(put_in(reply, ["result", "decision"], "decline")), "\n"]

      _other ->
        data
    end
  end
end
