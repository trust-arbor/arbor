defmodule Arbor.RepoGuards.RegistryLibraryOwnershipTest do
  use ExUnit.Case, async: false

  @modules [
    Arbor.Common.RegistryBase,
    Arbor.Common.RegistryBase.ConfigProvider,
    Arbor.Contracts.Handler.Registry
  ]

  test "the shared registry has one source and BEAM owner in its passive library" do
    apps = Path.wildcard(Path.join(Mix.Project.build_path(), "lib/*/ebin/*.app"))
    assert length(apps) > 30, "ownership requires the composed build"

    for module <- @modules do
      owners =
        for path <- apps,
            {:ok, [{:application, app, properties}]} = :file.consult(String.to_charlist(path)),
            module in Keyword.fetch!(properties, :modules),
            do: app

      assert owners == [:arbor_registry],
             "#{inspect(module)} must have the single canonical registry library owner; got #{inspect(owners)}"

      beams =
        Path.wildcard(Path.join(Mix.Project.build_path(), "lib/*/ebin/#{module}.beam"))

      assert length(beams) == 1
      assert hd(beams) |> Path.dirname() |> Path.dirname() |> Path.basename() == "arbor_registry"
      assert Code.ensure_loaded?(module)

      source = module.module_info(:compile) |> Keyword.fetch!(:source) |> List.to_string()
      assert String.contains?(source, "/packages/arbor_registry/lib/")
    end
  end

  test "an unbound generated registry has no compiled host configuration call or startup effect" do
    module = Arbor.RepoGuards.RegistryLibraryProbe
    table = :arbor_repo_guard_registry_library_probe

    on_exit(fn ->
      :code.purge(module)
      :code.delete(module)
    end)

    compiled =
      Code.compile_quoted(
        quote do
          defmodule unquote(module) do
            use Arbor.Common.RegistryBase, table_name: unquote(table)
          end
        end
      )

    {^module, binary} = List.keyfind(compiled, module, 0)
    {:ok, {^module, [imports: imports]}} = :beam_lib.chunks(binary, [:imports])

    refute Enum.any?(imports, fn {target, _, _} -> target == Arbor.Common.Config end),
           "the generic registry must receive host configuration through its explicit port"

    assert Process.whereis(module) == nil
    assert :ets.whereis(table) == :undefined
  end
end
