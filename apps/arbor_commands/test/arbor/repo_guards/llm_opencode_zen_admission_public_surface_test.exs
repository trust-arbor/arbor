defmodule Arbor.RepoGuards.LlmOpenCodeZenAdmissionPublicSurfaceTest do
  use ExUnit.Case, async: true

  @moduletag :fast
  @root Path.expand("../../../../..", __DIR__)
  @public Arbor.LLM.OpenCodeZen.Admission
  @private Arbor.LLM.OpenCodeZen.AdmissionCore
  @expected %{
    Arbor.Agent.Eval.OpenCodeZenAdmission => [record: 2, well_formed_tool_call?: 1],
    Arbor.Agent.Eval.OpenCodeZenLive => [admitted_ids: 1, new: 1],
    Mix.Tasks.Arbor.Eval.OpencodeZen => [admitted_ids: 1, rejected: 1]
  }

  test "compiled Agent consumers call the public admission surface" do
    imports = production_imports()

    for {consumer, expected} <- @expected do
      assert {^consumer, consumer_imports} =
               Enum.find(imports, fn {module, _} -> module == consumer end)

      public_calls =
        for {@public, function, arity} <- consumer_imports,
            do: {function, arity}

      assert Enum.sort(public_calls) == Enum.sort(expected),
             "#{inspect(consumer)} does not use the public admission surface"
    end
  end

  test "no external production module imports the private admission core" do
    bypasses =
      for {module, imports} <- production_imports(),
          {@private, function, arity} <- imports,
          do: {module, function, arity}

    assert bypasses == [], "production consumers bypass admission: #{inspect(bypasses)}"
  end

  defp production_imports do
    ebin = Application.app_dir(:arbor_agent, "ebin")
    beam_glob = Path.join(Path.dirname(Path.dirname(ebin)), "*/ebin/Elixir.*.beam")
    beam_paths = Path.wildcard(beam_glob)
    assert beam_paths != [], "missing compiled production modules"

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
  end
end
