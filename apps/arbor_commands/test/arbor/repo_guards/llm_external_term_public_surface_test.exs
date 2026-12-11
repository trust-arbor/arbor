defmodule Arbor.RepoGuards.LLMExternalTermPublicSurfaceTest do
  use ExUnit.Case, async: true

  @moduletag :fast

  @consumer_apps [:arbor_commands, :arbor_orchestrator]

  test "consumer apps inspect external LLM reasons through the public facade" do
    private_callers =
      Enum.flat_map(@consumer_apps, fn app ->
        beam_paths = Path.wildcard(Path.join(Application.app_dir(app, "ebin"), "Elixir.*.beam"))
        assert beam_paths != [], "missing compiled modules for #{app}"

        Enum.flat_map(beam_paths, fn path ->
          {:ok, {module, [imports: imports]}} =
            :beam_lib.chunks(String.to_charlist(path), [:imports])

          if {Arbor.LLM.ExternalTerm, :inspect, 1} in imports, do: [module], else: []
        end)
      end)

    assert private_callers == [],
           "consumer modules call private Arbor.LLM.ExternalTerm.inspect/1: #{inspect(private_callers)}"
  end
end
