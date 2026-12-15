defmodule Arbor.RepoGuards.LlmOpenCodeZenAdmissionPublicSurfaceTest do
  use ExUnit.Case, async: true

  @moduletag :fast
  @root Path.expand("../../../../..", __DIR__)
  @public Arbor.LLM.OpenCodeZen.Admission
  @private Arbor.LLM.OpenCodeZen.AdmissionCore
  @catalog Arbor.LLM.OpenCodeZen.Catalog
  @private_catalog Arbor.LLM.OpenCodeZen
  @private_catalog_calls [
    catalog: 0,
    admitted_ids: 0,
    listing: 0,
    discover_free_candidates: 0,
    persist_admission: 1
  ]
  @prompt Arbor.LLM.OpenCodeZen.DisclosurePrompt
  @private_disclosure Arbor.LLM.OpenCodeZen.Disclosure
  @prompt_expected %{
    Mix.Tasks.Arbor.Agent => [prompt: 0],
    Mix.Tasks.Arbor.Eval.OpencodeZen => [prompt: 0],
    Mix.Tasks.Arbor.Doctor => [prompt: 0]
  }
  @catalog_expected %{
    Arbor.Agent.Eval.OpenCodeZenLive => [load: 0],
    Mix.Tasks.Arbor.Eval.OpencodeZen => [load: 0, discover: 0],
    Mix.Tasks.Arbor.Doctor => [load: 0, discover: 0],
    Mix.Tasks.Arbor.Llm.Free => [load: 0]
  }
  @expected %{
    Arbor.Agent.Eval.OpenCodeZenAdmission => [record: 2, well_formed_tool_call?: 1],
    Arbor.Agent.Eval.OpenCodeZenLive => [admitted_ids: 1, new: 1],
    Mix.Tasks.Arbor.Eval.OpencodeZen => [admitted_ids: 1, rejected: 1, show: 1],
    Mix.Tasks.Arbor.Doctor => [admitted_ids: 1],
    Mix.Tasks.Arbor.Llm.Free => [show: 1]
  }

  test "compiled Agent and Commands consumers call the public admission surface" do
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

  test "catalog consumers import the public I/O surface" do
    imports = production_imports()

    for {consumer, expected} <- @catalog_expected do
      assert {^consumer, consumer_imports} =
               Enum.find(imports, fn {module, _} -> module == consumer end)

      public_calls =
        for {@catalog, function, arity} <- consumer_imports,
            do: {function, arity}

      assert Enum.sort(public_calls) == Enum.sort(expected),
             "#{inspect(consumer)} does not use the public catalog I/O surface"
    end

    bypasses =
      for {module, consumer_imports} <- imports,
          {@private_catalog, function, arity} <- consumer_imports,
          {function, arity} in @private_catalog_calls,
          do: {module, function, arity}

    assert bypasses == [], "production consumers bypass catalog I/O: #{inspect(bypasses)}"
  end

  test "the Agent probe defaults to the public catalog writer" do
    source =
      @root
      |> Path.join("apps/arbor_agent/lib/arbor/agent/eval/opencode_zen_live.ex")
      |> File.read!()
      |> Code.string_to_quoted!()

    {_ast, defaults} =
      Macro.prewalk(source, [], fn
        {{:., _, [{:__aliases__, _, [:Keyword]}, :get]}, _, [_opts, :persist, default]} = node,
        acc ->
          {node, [Macro.to_string(default) | acc]}

        node, acc ->
          {node, acc}
      end)

    assert defaults == ["&Catalog.persist/1"]
  end

  test "CLI consumers import only the public active disclosure prompt" do
    imports = production_imports()

    for {consumer, expected} <- @prompt_expected do
      assert {^consumer, consumer_imports} =
               Enum.find(imports, fn {module, _} -> module == consumer end)

      public_calls =
        for {@prompt, function, arity} <- consumer_imports,
            do: {function, arity}

      assert Enum.sort(public_calls) == Enum.sort(expected),
             "#{inspect(consumer)} does not use the public disclosure prompt"
    end

    bypasses =
      for {module, consumer_imports} <- imports,
          {target, function, arity} <- consumer_imports,
          (target == @private_catalog and function == :prompt_acknowledgement and arity in [0, 1]) or
            (target == @private_disclosure and
               {function, arity} in [prompt: 0, prompt: 1, persist: 1]),
          do: {module, target, function, arity}

    assert bypasses == [], "production consumers bypass active disclosure: #{inspect(bypasses)}"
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
