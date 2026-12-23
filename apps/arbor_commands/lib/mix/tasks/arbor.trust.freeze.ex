defmodule Mix.Tasks.Arbor.Trust.Freeze do
  @shortdoc "Freeze the trust of an agent, or lift the freeze"

  @moduledoc """
  Freeze the trust of an agent on the running Arbor node, or lift the freeze.

  Use it when an agent does something you did not expect. While its trust is frozen,
  the agent asks a person before everything it does. It can still think, use its own
  memory and answer. A step that has no way to ask is refused.

  Its rules and capabilities stay as they are and count again when you lift the freeze.
  Nothing else lifts it, neither time nor a restart.

  A freeze does not stop a command or a coding worker that is running already. Stop the
  agent for that.

  ## Usage

      mix arbor.trust.freeze agent_0123abcd
      mix arbor.trust.freeze agent_0123abcd --lift
  """

  use Mix.Task

  alias Mix.Tasks.Arbor.Helpers, as: ArborServer

  @impl true
  def run(args) do
    case execute(args, &call_server/2) do
      {:ok, message} -> Mix.shell().info(message)
      {:error, message} -> Mix.raise(message)
    end
  end

  @doc false
  @spec execute([String.t()], (atom(), [term()] -> :ok | {:error, term()})) ::
          {:ok, String.t()} | {:error, String.t()}
  def execute(args, call) do
    case OptionParser.parse(args, strict: [lift: :boolean]) do
      {opts, [agent_id], []} -> change(agent_id, Keyword.get(opts, :lift, false), call)
      _ -> {:error, "Usage: mix arbor.trust.freeze AGENT_ID [--lift]"}
    end
  end

  defp change(agent_id, lift?, call) do
    {function, arguments, done} =
      if lift?,
        do: {:unfreeze_trust, [agent_id], "The freeze is lifted"},
        else: {:freeze_trust, [agent_id, :frozen_by_person], "Frozen"}

    case call.(function, arguments) do
      :ok -> {:ok, "#{done}: #{agent_id}"}
      {:error, :not_found} -> {:error, "There is no trust profile for #{agent_id}."}
      other -> {:error, "Nothing is confirmed for #{agent_id}: #{inspect(other)}"}
    end
  end

  defp call_server(function, arguments),
    do: ArborServer.rpc!(ArborServer.require_server!(), Arbor.Trust, function, arguments)
end
