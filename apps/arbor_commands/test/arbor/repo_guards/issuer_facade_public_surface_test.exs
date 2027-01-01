defmodule Arbor.RepoGuards.IssuerFacadePublicSurfaceTest do
  use ExUnit.Case, async: true

  @moduletag :fast

  @consumer_roots [
    {:arbor_scheduler, "../../../../../packages/arbor_scheduler/lib"},
    {:arbor_scheduler_host, "../../../../../apps/arbor_scheduler_host/lib"}
  ]
  @expected_modules [
    Arbor.Scheduler.CapsFile,
    Mix.Tasks.Arbor.Scheduler.EnrollIssuer,
    Mix.Tasks.Arbor.Scheduler.UpdateIssuerEnvelopes
  ]
  @private_modules [Arbor.Security.IssuerRegistry]
  @root_imports [
    {Arbor.Security, :lookup_issuer, 1},
    {Arbor.Security, :register_issuer, 2},
    {Arbor.Security, :register_issuer, 3},
    {Arbor.Security, :update_issuer_envelopes, 2},
    {Arbor.Security, :update_issuer_envelopes, 3},
    {Arbor.Security, :revoke_issuer, 1},
    {Arbor.Security, :revoke_issuer, 2},
    {Arbor.Security, :revoke_issuer, 3},
    {Arbor.Security, :issuer_mutation_payload_digest, 3},
    {Arbor.Security, :issuer_mutation_payload_digest, 4},
    {Arbor.Security, :prepare_key_file_issuer_mutation, 3}
  ]

  test "compiled consumers use the Issuers facade" do
    production_imports =
      Enum.flat_map(@consumer_roots, fn {app, relative_root} ->
        beam_paths = Path.wildcard(Path.join(Application.app_dir(app, "ebin"), "Elixir.*.beam"))
        assert beam_paths != [], "missing compiled modules for #{app}"
        # Test-support fixtures also compile into ebin in MIX_ENV=test.
        source_root = Path.expand(relative_root, __DIR__) <> "/"

        Enum.flat_map(beam_paths, fn path ->
          {:ok, {module, [imports: imports, compile_info: compile_info]}} =
            :beam_lib.chunks(String.to_charlist(path), [:imports, :compile_info])

          source = compile_info |> Keyword.fetch!(:source) |> List.to_string() |> Path.expand()

          if String.starts_with?(source, source_root) do
            [{module, imports}]
          else
            []
          end
        end)
      end)

    modules = production_imports |> Enum.map(&elem(&1, 0)) |> MapSet.new()
    assert MapSet.subset?(MapSet.new(@expected_modules), modules)

    root_callers =
      for {module, imports} <- production_imports,
          {target, _, _} = import <- imports,
          import in @root_imports or target in @private_modules,
          do: {module, import}

    assert root_callers == [],
           "modules bypass the Issuers facade: #{inspect(root_callers)}"
  end
end
