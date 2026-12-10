defmodule Arbor.RepoGuards.LLMProviderPublicSurfaceTest do
  use ExUnit.Case, async: true

  @moduletag :fast

  @callers [
    Arbor.Actions.AI,
    Arbor.Actions.Agent.SpawnWorker,
    Arbor.AI.Backends.OpenAIEmbedding,
    Arbor.AI.UnifiedBridge
  ]

  test "Actions and AI use the public LLM provider surface" do
    for caller <- @callers do
      assert Code.ensure_loaded?(caller)
      beam_path = :code.which(caller)
      assert is_list(beam_path)

      assert {:ok, {^caller, [atoms: atoms]}} = :beam_lib.chunks(beam_path, [:atoms])

      refute Enum.any?(atoms, fn {_index, atom} ->
               atom == Arbor.LLM.ProviderRegistry
             end),
             "#{inspect(caller)} references private LLM ProviderRegistry"
    end
  end
end
