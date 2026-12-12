defmodule Arbor.RepoGuards.LlmFallbackPublicSurfaceTest do
  use ExUnit.Case, async: true

  @moduletag :fast
  @root Path.expand("../../../../..", __DIR__)
  @facade Arbor.LLM.Fallback
  @expected_imports %{
    Arbor.AI.Runtime.Dispatch => [{@facade, :run, 3}, {@facade, :eligible?, 1}],
    Arbor.Orchestrator.Handlers.LlmHandler => [{@facade, :run, 3}]
  }
  @private_imports [
    {Arbor.LLM.FallbackLoop, :run, 3},
    {Arbor.LLM.Retry, :fallback_eligible?, 1}
  ]

  test "compiled production consumers use the LLM fallback facade" do
    ebin = Application.app_dir(:arbor_ai, "ebin")
    beam_glob = Path.join(Path.dirname(Path.dirname(ebin)), "*/ebin/Elixir.*.beam")
    beam_paths = Path.wildcard(beam_glob)
    assert beam_paths != [], "missing compiled production modules"

    production_imports =
      Enum.flat_map(beam_paths, fn path ->
        {:ok, {module, [imports: imports, compile_info: compile_info]}} =
          :beam_lib.chunks(String.to_charlist(path), [:imports, :compile_info])

        source = compile_info |> Keyword.fetch!(:source) |> List.to_string() |> Path.expand()
        relative = Path.relative_to(source, @root)

        if String.match?(relative, ~r{\A(?:apps|packages)/[^/]+/lib/}) and
             not String.starts_with?(relative, "packages/arbor_llm/") do
          [{module, imports}]
        else
          []
        end
      end)

    for {module, expected} <- @expected_imports do
      assert {^module, imports} =
               Enum.find(production_imports, fn {name, _} -> name == module end)

      assert MapSet.subset?(MapSet.new(expected), MapSet.new(imports))
    end

    bypasses =
      for {module, imports} <- production_imports,
          import <- imports,
          import in @private_imports,
          do: {module, import}

    assert bypasses == [], "production consumers bypass LLM fallback facade: #{inspect(bypasses)}"
  end
end
