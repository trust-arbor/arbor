defmodule Arbor.Dashboard.Live.SignalsLiveFacadeBoundaryTest do
  use ExUnit.Case, async: true

  alias Arbor.Dashboard.Live.SignalsLive
  alias Arbor.Signals
  alias Arbor.Signals.Config

  @moduletag :fast

  test "compiled SignalsLive reads restricted topics through the Signals facade" do
    {:ok, {_module, chunks}} =
      SignalsLive
      |> :code.which()
      |> :beam_lib.chunks([:imports])

    imports = Keyword.fetch!(chunks, :imports)

    assert {Signals, :restricted_topics, 0} in imports
    refute {Config, :restricted_topics, 0} in imports
  end
end
