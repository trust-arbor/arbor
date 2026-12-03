defmodule Arbor.Agent.FitnessTest do
  use ExUnit.Case, async: false

  alias Arbor.Agent.Fitness
  alias Arbor.Signals
  alias Arbor.Signals.TestSupport.Runtime, as: SignalsRuntime

  @moduletag :fast

  setup do
    :ok = SignalsRuntime.restore_runtime_fixture()
    :ok
  end

  test "current metrics read a bus snapshot through Signals" do
    before = Signals.bus_stats()
    metrics = Fitness.current_metrics("fitness_bus_stats_#{System.unique_integer([:positive])}")
    after_stats = Signals.bus_stats()

    assert %{total_published: published} = metrics.signal_stats
    assert before.total_published <= published
    assert published <= after_stats.total_published
    assert is_float(metrics.signal_volume) and metrics.signal_volume >= 0.0
  end

  test "compiled Fitness imports the facade instead of Bus.stats/0" do
    {:ok, {_module, chunks}} =
      Fitness
      |> :code.which()
      |> :beam_lib.chunks([:imports])

    imports = Keyword.fetch!(chunks, :imports)

    assert {Signals, :bus_stats, 0} in imports
    refute {Arbor.Signals.Bus, :stats, 0} in imports
  end
end
