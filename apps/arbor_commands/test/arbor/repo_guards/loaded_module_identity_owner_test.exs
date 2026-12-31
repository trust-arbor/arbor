defmodule Arbor.RepoGuards.LoadedModuleIdentityOwnerTest do
  use ExUnit.Case, async: false

  @moduletag :fast
  @identity Arbor.Common.LoadedModuleIdentity

  test "loaded-code identity has one passive Support source and BEAM owner" do
    apps = Path.wildcard(Path.join(Mix.Project.build_path(), "lib/*/ebin/*.app"))
    assert length(apps) > 30

    owners =
      for path <- apps,
          {:ok, [{:application, app, properties}]} = :file.consult(String.to_charlist(path)),
          @identity in Keyword.fetch!(properties, :modules),
          do: app

    assert owners == [:arbor_support]
    beams = Path.wildcard(Path.join(Mix.Project.build_path(), "lib/*/ebin/#{@identity}.beam"))
    assert length(beams) == 1
    assert hd(beams) |> Path.dirname() |> Path.dirname() |> Path.basename() == "arbor_support"
    assert Code.ensure_loaded?(@identity)
    source = @identity.module_info(:compile) |> Keyword.fetch!(:source) |> List.to_string()
    assert String.contains?(source, "/packages/arbor_support/lib/")
  end

  test "the shared helper exposes only sha256 and imports no first-party host" do
    assert Code.ensure_loaded?(@identity)
    public = @identity.module_info(:exports) |> Keyword.drop([:__info__, :module_info])
    assert public == [sha256: 1]

    {:ok, {@identity, [imports: imports]}} =
      @identity |> :code.which() |> :beam_lib.chunks([:imports])

    refute Enum.any?(imports, fn {module, _, _} ->
             String.starts_with?(Atom.to_string(module), "Elixir.Arbor.")
           end)
  end
end
