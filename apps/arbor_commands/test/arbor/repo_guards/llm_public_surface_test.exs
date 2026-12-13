defmodule Arbor.RepoGuards.LLMPublicSurfaceTest do
  use ExUnit.Case, async: true

  @moduletag :fast
  @root Path.expand("../../../../..", __DIR__)
  @deadline_consumer Arbor.Agent.Eval.SecurityJourney
  @public_deadline_call {Arbor.LLM, :run_with_deadline, 3}
  @private_deadline_calls [
    {Arbor.LLM.Deadline, :receipt, 1},
    {Arbor.LLM.Deadline, :receipt, 2},
    {Arbor.LLM.Deadline, :run, 3},
    {Arbor.LLM.Deadline, :run, 4}
  ]
  @reset_consumer Arbor.AI.AcpPool
  @public_reset_call {Arbor.LLM, :clear_provider_client, 0}
  @private_reset_call {Arbor.LLM.Client, :clear_default_client, 0}
  @fresh_client_consumers [
    Arbor.Agent.Eval.EffectiveWindowEval,
    Arbor.Agent.Eval.CorpusGenerator,
    Arbor.Agent.Eval.SummarizationEval
  ]
  @public_fresh_completion_call {Arbor.LLM, :complete_with_fresh_client, 2}

  test "compiled production consumers use the public LLM deadline wrapper" do
    production_imports = production_imports()

    assert {@deadline_consumer, imports} =
             Enum.find(production_imports, fn {module, _} -> module == @deadline_consumer end)

    assert @public_deadline_call in imports

    bypasses =
      for {module, imports} <- production_imports,
          import <- imports,
          import in @private_deadline_calls,
          do: {module, import}

    assert bypasses == [], "production consumers bypass LLM deadline: #{inspect(bypasses)}"
  end

  test "compiled production consumers use the public LLM client reset" do
    production_imports = production_imports()

    assert {@reset_consumer, imports} =
             Enum.find(production_imports, fn {module, _} -> module == @reset_consumer end)

    assert @public_reset_call in imports

    bypasses =
      for {module, imports} <- production_imports,
          @private_reset_call in imports,
          do: module

    assert bypasses == [], "production consumers bypass LLM client reset: #{inspect(bypasses)}"
  end

  test "compiled Agent evaluations use the public fresh-client completion" do
    production_imports = production_imports()

    for consumer <- @fresh_client_consumers do
      assert {^consumer, imports} =
               Enum.find(production_imports, fn {module, _} -> module == consumer end)

      assert @public_fresh_completion_call in imports

      refute Enum.any?(imports, fn {module, _function, _arity} ->
               module == Arbor.LLM.Client
             end)
    end
  end

  defp production_imports do
    ebin = Application.app_dir(:arbor_ai, "ebin")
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
