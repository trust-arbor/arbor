defmodule Arbor.RepoGuards.AuthorityAuditDeliveryPublicSurfaceTest do
  use ExUnit.Case, async: true

  @moduletag :fast

  @consumer_app :arbor_historian_host
  @expected_module Arbor.Historian.Host.AuthoritySource
  @private_modules [Arbor.Security.AuditJournalOwner, Arbor.Security.CapabilityStore]
  @retired_root_imports [
    {Arbor.Security, :authority_audit_delivery_batch, 0},
    {Arbor.Security, :reconcile_authority_audit, 0},
    {Arbor.Security, :acknowledge_authority_audit, 2}
  ]
  @facade_imports [
    {Arbor.Security.AuthorityAuditDelivery, :batch, 0},
    {Arbor.Security.AuthorityAuditDelivery, :reconcile, 0},
    {Arbor.Security.AuthorityAuditDelivery, :acknowledge, 2}
  ]

  test "compiled Historian Host consumer uses the authority-audit delivery facade" do
    beam_paths =
      Path.wildcard(Path.join(Application.app_dir(@consumer_app, "ebin"), "Elixir.*.beam"))

    assert beam_paths != [], "missing compiled modules for #{@consumer_app}"
    # Test-support fixtures also compile into ebin in MIX_ENV=test.
    source_root = Path.expand("../../../../#{@consumer_app}/lib", __DIR__) <> "/"

    production_imports =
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

    assert {@expected_module, source_imports} =
             Enum.find(production_imports, fn {module, _} -> module == @expected_module end)

    assert MapSet.subset?(MapSet.new(@facade_imports), MapSet.new(source_imports))

    bypasses =
      for {module, imports} <- production_imports,
          {target, _, _} = import <- imports,
          import in @retired_root_imports or target in @private_modules,
          do: {module, import}

    assert bypasses == [],
           "Historian Host bypasses authority-audit delivery facade: #{inspect(bypasses)}"
  end
end
