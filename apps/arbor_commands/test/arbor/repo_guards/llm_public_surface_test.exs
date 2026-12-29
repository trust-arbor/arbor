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
  @payload_functions [
    decode_embeddings: 2,
    decode_json: 2,
    decode_json_numbers: 3,
    finite_number?: 1,
    unit_number?: 1,
    validate: 2
  ]
  @retired_payload_functions [
    validate_decoded_term: 2,
    decode_bounded_json: 2,
    decode_bounded_json_numbers: 3,
    exact_unit_number?: 1,
    finite_number?: 1,
    decode_embedding_response: 2
  ]
  @payload_consumers [
    {Arbor.AI.AcpPool.ToolServer, [validate: 2]},
    {Arbor.AI.AcpSession, [finite_number?: 1, validate: 2]},
    {Arbor.AI.AcpSession.RuntimeHome, [decode_json: 2]},
    {Arbor.AI.Eval.Graders.EmbeddingSimilarity, [decode_embeddings: 2]},
    {Arbor.AI.Eval.Graders.IntentConformance,
     [decode_json_numbers: 3, finite_number?: 1, unit_number?: 1]},
    {Arbor.AI.Eval.RetrievalSupport, [decode_json: 2, finite_number?: 1, validate: 2]},
    {Arbor.Memory.HybridSearch, [validate: 2]}
  ]
  @private_payload_calls [
    {Arbor.LLM.ResponseBudget, :validate, 2},
    {Arbor.LLM.ResponseBudget, :decode_json, 2},
    {Arbor.LLM.ResponseBudget, :decode_json_numbers, 3},
    {Arbor.LLM.ResponseBudget, :exact_unit_number?, 1},
    {Arbor.LLM.ResponseBudget, :finite_number?, 1},
    {Arbor.LLM.Boundary, :embedding_response, 2}
  ]

  test "the named bounded payload facade exports exactly its six operations" do
    payloads = Arbor.LLM.Payloads
    assert Code.ensure_loaded?(payloads)
    assert Enum.sort(payloads.__info__(:functions)) == @payload_functions

    [definition] = Keyword.fetch!(Arbor.__info__(:attributes), Boundary)
    assert {LLM.Payloads, []} in definition.opts[:exports]
    refute {LLM.ResponseBudget, []} in definition.opts[:exports]
    refute {LLM.Boundary, []} in definition.opts[:exports]
  end

  test "the inference facade retires the payload helper aliases" do
    assert Code.ensure_loaded?(Arbor.LLM)

    for {function, arity} <- @retired_payload_functions do
      refute function_exported?(Arbor.LLM, function, arity),
             "retired payload alias remains on Arbor.LLM: #{function}/#{arity}"
    end
  end

  test "compiled payload consumers use the named facade without implementation bypasses" do
    production_imports = production_imports()

    for {consumer, calls} <- @payload_consumers do
      assert {^consumer, imports} =
               Enum.find(production_imports, fn {module, _} -> module == consumer end)

      for {function, arity} <- calls do
        assert {Arbor.LLM.Payloads, function, arity} in imports,
               "#{inspect(consumer)} is missing Payloads.#{function}/#{arity}"
      end
    end

    retired_calls =
      Enum.map(@retired_payload_functions, fn {function, arity} ->
        {Arbor.LLM, function, arity}
      end)

    bypasses =
      for {module, imports} <- production_imports,
          import <- imports,
          import in retired_calls or import in @private_payload_calls,
          do: {module, import}

    assert bypasses == [], "production consumers bypass Payloads: #{inspect(bypasses)}"
  end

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
