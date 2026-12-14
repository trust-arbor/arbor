defmodule Arbor.RepoGuards.LlmPreflightHostCompositionTest do
  use ExUnit.Case, async: true

  @moduletag :fast
  @private Arbor.LLM.Preflight
  @catalog Arbor.LLM.ProviderCatalog

  test "Orchestrator startup and CLI call their host preflight, not the private LLM helper" do
    for {module, function} <- [
          {Arbor.Orchestrator.Application, :check_and_log},
          {Mix.Tasks.Arbor.CheckModels, :check}
        ] do
      {atoms, imports, _forms} = beam(module)

      refute @private in atoms
      refute Enum.any?(imports, fn {owner, _function, _arity} -> owner == @private end)

      assert {Arbor.Orchestrator.LLMPreflight, function, 0} in imports
    end
  end

  test "the host preflight uses only public LLM model operations" do
    {atoms, imports, forms} = beam(Arbor.Orchestrator.LLMPreflight)

    refute @private in atoms
    refute Enum.any?(imports, fn {owner, _function, _arity} -> owner == @private end)
    assert @catalog in atoms
    assert {@catalog, :classify, 3} in imports
    assert defaults_to_bounded_catalog_lookup?(forms)
  end

  defp defaults_to_bounded_catalog_lookup?(forms) do
    Enum.any?(forms, fn
      {:function, _, :check, 0,
       [
         {:clause, _, [], [],
          [
            {:call, _, {:atom, _, :check},
             [
               {:fun, _,
                {:function, {:atom, _, owner}, {:atom, _, :loaded_models}, {:integer, _, 2}}}
             ]}
          ]}
       ]} ->
        owner == @catalog

      _ ->
        false
    end)
  end

  defp beam(module) do
    owner = Application.get_application(module)
    assert owner in [:arbor_orchestrator]

    path =
      owner
      |> Application.app_dir("ebin")
      |> Path.join("#{module}.beam")

    assert File.regular?(path), "missing compiled #{module}"

    {:ok, {^module, [atoms: atoms, imports: imports, abstract_code: {:raw_abstract_v1, forms}]}} =
      :beam_lib.chunks(String.to_charlist(path), [:atoms, :imports, :abstract_code])

    {Enum.map(atoms, &elem(&1, 1)), imports, forms}
  end
end
