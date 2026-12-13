defmodule Arbor.RepoGuards.LLMDeadlinePublicSurfaceTest do
  use ExUnit.Case, async: true

  @moduletag :fast
  @root Path.expand("../../../../..", __DIR__)
  @consumer Arbor.Agent.Eval.SecurityJourney
  @public_call {Arbor.LLM, :run_with_deadline, 3}
  @private_calls [
    {Arbor.LLM.Deadline, :receipt, 1},
    {Arbor.LLM.Deadline, :receipt, 2},
    {Arbor.LLM.Deadline, :run, 3},
    {Arbor.LLM.Deadline, :run, 4}
  ]

  test "compiled production consumers use the public LLM deadline wrapper" do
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

    assert {@consumer, imports} =
             Enum.find(production_imports, fn {module, _} -> module == @consumer end)

    assert @public_call in imports

    bypasses =
      for {module, imports} <- production_imports,
          import <- imports,
          import in @private_calls,
          do: {module, import}

    assert bypasses == [], "production consumers bypass LLM deadline: #{inspect(bypasses)}"
  end
end
