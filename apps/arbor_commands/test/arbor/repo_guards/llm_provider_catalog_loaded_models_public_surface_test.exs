defmodule Arbor.RepoGuards.LlmProviderCatalogLoadedModelsPublicSurfaceTest do
  use ExUnit.Case, async: true

  @moduletag :fast
  @doctor Mix.Tasks.Arbor.Doctor
  @public Arbor.LLM.ProviderCatalog
  @private Arbor.LLM.Preflight

  test "Doctor has no compiled reference to the private Preflight module" do
    {atoms, imports} = doctor_beam()
    refute @private in atoms
    refute Enum.any?(imports, fn {module, _function, _arity} -> module == @private end)
  end

  test "Doctor imports the live loaded-model query from ProviderCatalog" do
    {_atoms, imports} = doctor_beam()
    assert {@public, :loaded_models, 2} in imports
  end

  defp doctor_beam do
    path =
      :arbor_commands
      |> Application.app_dir("ebin")
      |> Path.join("Elixir.Mix.Tasks.Arbor.Doctor.beam")

    assert File.regular?(path), "missing compiled Doctor module"

    {:ok, {@doctor, [atoms: atoms, imports: imports]}} =
      :beam_lib.chunks(String.to_charlist(path), [:atoms, :imports])

    {Enum.map(atoms, &elem(&1, 1)), imports}
  end
end
