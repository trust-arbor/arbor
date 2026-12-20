defmodule Arbor.Gateway.Memory.SummarizerSurfaceTest do
  use ExUnit.Case, async: true

  @moduletag :fast

  test "compiled summarize route calls the Memory owner" do
    consumer = Arbor.Gateway.Memory.Router
    Code.ensure_loaded!(consumer)
    beam_path = :code.which(consumer)
    assert is_list(beam_path), "no BEAM for #{inspect(consumer)}"

    assert {:ok, {^consumer, [{:imports, imports}]}} =
             :beam_lib.chunks(beam_path, [:imports])

    refute {Arbor.Memory, :summarize, 2} in imports
    refute {Arbor.Memory, :summarize, 3} in imports
    refute {Arbor.Memory, :assess_complexity, 1} in imports
    refute {Arbor.Memory.SessionOps, :summarize, 2} in imports
    refute {Arbor.Memory.SessionOps, :summarize, 3} in imports
    refute {Arbor.Memory.SessionOps, :assess_complexity, 1} in imports
    assert {Arbor.Memory.Summarizer, :summarize, 2} in imports
  end
end
