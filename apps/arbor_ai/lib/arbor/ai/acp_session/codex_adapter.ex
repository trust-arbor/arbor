defmodule Arbor.AI.AcpSession.CodexAdapter do
  @moduledoc """
  ExMCP's Codex adapter, held to the mode in which Codex asks Arbor for approval.

  The adapter keeps a mode for each session and sends it with every turn. It takes the
  mode over from what the Codex server reports, and there "Codex asks the client" can look
  like "Codex answers its own requests". So the mode is set again when a session starts
  and in front of every prompt. A change in between has no effect on what Codex is told.

  A refusal goes to Codex as `decline`: the command or edit is not done and the turn goes
  on. For some requests the adapter offers `cancel` as the only refusal, and that ends the
  turn. `cancel` remains the answer when the prompt itself is cancelled. An approval that
  Codex would keep as a rule for later requests is a refusal, too: Arbor decides each one.

  Each start of a session tells Codex whether to trust its folder
  (`Arbor.AI.AcpSession.CodexHome.trust_level/1`). Left to itself, Codex trusts every one.
  """

  @behaviour ExMCP.ACP.Adapter

  alias Arbor.AI.AcpSession.CodexHome
  alias ExMCP.ACP.Adapters.Codex

  @mode "read-only"
  @session_starts ["session/new", "session/resume"]

  # The bridge looks which callbacks an adapter has, so this one has the same.
  for {name, arity} <- ExMCP.ACP.Adapter.behaviour_info(:callbacks),
      {name, arity} != {:translate_outbound, 2},
      {name, arity} in Codex.__info__(:functions) do
    @impl true
    defdelegate unquote(name)(unquote_splicing(Macro.generate_arguments(arity, __MODULE__))),
      to: Codex
  end

  # To load a session, the adapter also asks for its old turns, in a way that Codex refuses
  # to this client. Arbor has no use for them.
  @impl true
  def translate_outbound(%{"method" => "session/load"} = message, state),
    do: translate_outbound(%{message | "method" => "session/resume"}, state)

  def translate_outbound(%{"method" => method, "params" => params} = message, state)
      when method in @session_starts do
    message = %{message | "params" => Map.put(params, "modeId", @mode)}

    with {:ok, data, state} <- Codex.translate_outbound(message, state) do
      {:ok, rewrite(data, &set_trust/1), state}
    end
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
      {:ok, rewrite(data, &decline/1), state}
    end
  end

  def translate_outbound(message, state), do: Codex.translate_outbound(message, state)

  defp set_trust(%{"params" => %{"cwd" => folder} = params} = request) do
    trust = %{"projects" => %{folder => %{"trust_level" => CodexHome.trust_level(folder)}}}
    config = Map.merge(params["config"] || %{}, trust)
    put_in(request, ["params", "config"], config)
  end

  # A decision that is a map carries the rule that Codex would keep.
  defp decline(%{"result" => %{"decision" => decision}} = reply)
       when decision == "cancel" or is_map(decision),
       do: put_in(reply, ["result", "decision"], "decline")

  defp decline(reply), do: reply

  defp rewrite(data, change) do
    [data |> IO.iodata_to_binary() |> Jason.decode!() |> change.() |> Jason.encode!(), "\n"]
  end
end
