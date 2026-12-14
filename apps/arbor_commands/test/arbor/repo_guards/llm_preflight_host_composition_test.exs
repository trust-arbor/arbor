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
      {atoms, imports} = beam(module)

      refute @private in atoms
      refute Enum.any?(imports, fn {owner, _function, _arity} -> owner == @private end)

      assert {Arbor.Orchestrator.LLMPreflight, function, 0} in imports
    end
  end

  test "the host preflight uses only public LLM model operations" do
    {atoms, imports} = beam(Arbor.Orchestrator.LLMPreflight)

    refute @private in atoms
    refute Enum.any?(imports, fn {owner, _function, _arity} -> owner == @private end)
    assert @catalog in atoms
    assert {@catalog, :classify, 3} in imports
  end

  defp beam(module) do
    owner = Application.get_application(module)
    assert owner in [:arbor_orchestrator]

    path =
      owner
      |> Application.app_dir("ebin")
      |> Path.join("#{module}.beam")

    assert File.regular?(path), "missing compiled #{module}"

    {:ok, {^module, [atoms: atoms, imports: imports]}} =
      :beam_lib.chunks(String.to_charlist(path), [:atoms, :imports])

    {Enum.map(atoms, &elem(&1, 1)), imports}
  end
end
