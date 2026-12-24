defmodule Arbor.Historian.AppendQueueTest do
  use ExUnit.Case, async: true

  alias Arbor.Historian.AppendQueue

  @moduletag :fast

  setup do
    name = :"append_queue_#{System.unique_integer([:positive])}"
    %{queue: start_supervised!({AppendQueue, name: name})}
  end

  test "the writers take turns in the order in which they came", %{queue: queue} do
    [first, second, third] = for name <- [:first, :second, :third], do: writer(queue, name)

    assert_receive {:turn, :first}
    refute_received {:turn, _name}
    send(first.pid, :done)
    assert Task.await(first) == :first

    assert_receive {:turn, :second}
    refute_received {:turn, _name}
    send(second.pid, :done)
    assert Task.await(second) == :second

    assert_receive {:turn, :third}
    send(third.pid, :done)
    assert Task.await(third) == :third
  end

  test "a writer that dies keeps neither its turn nor its place", %{queue: queue} do
    [holding, waiting, last] = for name <- [:holding, :waiting, :last], do: writer(queue, name)
    assert_receive {:turn, :holding}

    Task.shutdown(waiting, :brutal_kill)
    Task.shutdown(holding, :brutal_kill)

    assert_receive {:turn, :last}
    refute_received {:turn, :waiting}
    send(last.pid, :done)
    assert Task.await(last) == :last
  end

  test "a writer that waited too long writes nothing and holds nobody up", %{queue: queue} do
    holding = writer(queue, :holding)
    assert_receive {:turn, :holding}

    assert {:error, :append_queue_timeout} =
             AppendQueue.run(queue, 20, fn -> flunk("this ran without its turn") end)

    send(holding.pid, :done)
    assert Task.await(holding) == :holding
    assert AppendQueue.run(queue, 1_000, fn -> :next end) == :next
  end

  test "an append that raises ends its turn", %{queue: queue} do
    assert_raise RuntimeError, fn -> AppendQueue.run(queue, 1_000, fn -> raise "log" end) end
    assert AppendQueue.run(queue, 1_000, fn -> :next end) == :next
  end

  test "without the queue the append runs at once" do
    assert AppendQueue.run(:no_such_queue, 1_000, fn -> :ran end) == :ran
  end

  # Returns when the writer stands in the queue or has its turn.
  defp writer(queue, name) do
    test = self()
    before = standing(queue)

    task =
      Task.async(fn ->
        AppendQueue.run(queue, 5_000, fn ->
          send(test, {:turn, name})

          receive do
            :done -> name
          end
        end)
      end)

    Process.unlink(task.pid)
    wait_until(fn -> standing(queue) == before + 1 end)
    task
  end

  defp standing(queue) do
    state = :sys.get_state(queue)
    :queue.len(state.waiting) + if(state.current, do: 1, else: 0)
  end

  defp wait_until(check, tries \\ 500) do
    cond do
      check.() ->
        :ok

      tries == 0 ->
        flunk("the writer never came to the queue")

      true ->
        Process.sleep(2)
        wait_until(check, tries - 1)
    end
  end
end
