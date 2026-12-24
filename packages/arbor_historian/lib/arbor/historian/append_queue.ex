defmodule Arbor.Historian.AppendQueue do
  @moduledoc false
  # The durable log takes one append at a time, for all streams together. It does not
  # queue the others. They sleep a little and try again, and with several writers at once
  # some never get their turn before they must give up. So all of Historian's writers on
  # this node line up here first. The caller does its own append while it has the turn.
  # Other libraries and other nodes that write to the same log still compete with it.

  use GenServer

  def start_link(opts),
    do: GenServer.start_link(__MODULE__, nil, name: Keyword.get(opts, :name, __MODULE__))

  @doc """
  Run `fun` when it is the caller's turn, or give up after `timeout_ms` without running
  it. That time is for the wait alone, `fun` has a limit of its own.

  Without the queue process `fun` runs at once, and the log decides who comes first.
  """
  @spec run(GenServer.server(), pos_integer(), (-> result)) ::
          result | {:error, :append_queue_timeout}
        when result: term()
  def run(server \\ __MODULE__, timeout_ms, fun) do
    turn = make_ref()

    case enter(server, turn, timeout_ms) do
      :ok ->
        try do
          fun.()
        after
          GenServer.cast(server, {:leave, turn})
        end

      :timeout ->
        GenServer.cast(server, {:leave, turn})
        {:error, :append_queue_timeout}

      :unavailable ->
        fun.()
    end
  end

  defp enter(server, turn, timeout_ms) do
    GenServer.call(server, {:enter, turn}, timeout_ms)
  catch
    :exit, {:timeout, _call} -> :timeout
    :exit, _reason -> :unavailable
  end

  @impl true
  def init(nil), do: {:ok, %{current: nil, waiting: :queue.new()}}

  @impl true
  def handle_call({:enter, turn}, {pid, _tag} = from, state) do
    # Somebody who dies must not keep the turn, nor a place in the queue.
    writer = %{turn: turn, monitor: Process.monitor(pid), from: from}
    {:noreply, next(%{state | waiting: :queue.in(writer, state.waiting)})}
  end

  @impl true
  def handle_cast({:leave, turn}, state), do: {:noreply, leave(state, :turn, turn)}

  @impl true
  def handle_info({:DOWN, monitor, :process, _pid, _reason}, state),
    do: {:noreply, leave(state, :monitor, monitor)}

  def handle_info(_message, state), do: {:noreply, state}

  defp leave(state, key, value) do
    if state.current && state.current[key] == value do
      Process.demonitor(state.current.monitor, [:flush])
      next(%{state | current: nil})
    else
      {left, waiting} = state.waiting |> :queue.to_list() |> Enum.split_with(&(&1[key] == value))
      Enum.each(left, &Process.demonitor(&1.monitor, [:flush]))
      %{state | waiting: :queue.from_list(waiting)}
    end
  end

  defp next(%{current: nil} = state) do
    case :queue.out(state.waiting) do
      {{:value, writer}, waiting} ->
        GenServer.reply(writer.from, :ok)
        %{state | current: writer, waiting: waiting}

      {:empty, _waiting} ->
        state
    end
  end

  defp next(state), do: state
end
