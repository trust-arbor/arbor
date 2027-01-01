defmodule Arbor.RepoGuards.AuditFacadesPublicSurfaceTest do
  alias Arbor.RepoGuards.RuntimePortAssertions, as: RepoGuardsRuntimePortAssertions

  use ExUnit.Case, async: true

  @moduletag :fast

  @root Path.expand("../../../../..", __DIR__)
  @invocation_facade Arbor.Security.InvocationProvenance
  @expected_imports %{
    Arbor.AI.AcpSession.Handler => [
      {@invocation_facade, :run, 2},
      {@invocation_facade, :admit_effect, 0}
    ]
  }
  @retired_root_imports [
    {Arbor.Security, :with_invocation_audit, 2},
    {Arbor.Security, :current_invocation_id, 0},
    {Arbor.Security, :admit_invocation_effect, 0},
    {Arbor.Security, :audit_journal_status, 0},
    {Arbor.Security, :audit_journal_pending_operations, 0},
    {Arbor.Security, :capability_mutation_audit_status, 0}
  ]
  @private_modules [
    Arbor.Security.InvocationAudit,
    Arbor.Security.AuditJournalOwner,
    Arbor.Security.CapabilityStore
  ]

  test "compiled production consumers use the public audit facades" do
    ebin = Application.app_dir(:arbor_actions, "ebin")
    beam_glob = Path.join(Path.dirname(Path.dirname(ebin)), "*/ebin/Elixir.*.beam")
    beam_paths = Path.wildcard(beam_glob)
    assert beam_paths != [], "missing compiled production modules"

    production_imports =
      Enum.flat_map(beam_paths, fn path ->
        {:ok, {module, [imports: imports, compile_info: compile_info]}} =
          :beam_lib.chunks(String.to_charlist(path), [:imports, :compile_info])

        source = compile_info |> Keyword.fetch!(:source) |> List.to_string() |> Path.expand()
        relative = Path.relative_to(source, @root)

        if String.match?(relative, ~r{\A(?:apps|packages)/[^/]+/lib/}) and
             not String.starts_with?(relative, "packages/arbor_capabilities/") do
          [{module, imports}]
        else
          []
        end
      end)

    for {module, expected} <- @expected_imports do
      assert {^module, imports} =
               Enum.find(production_imports, fn {name, _} -> name == module end)

      assert MapSet.subset?(MapSet.new(expected), MapSet.new(imports))
    end

    RepoGuardsRuntimePortAssertions.assert_runtime_port(
      Arbor.Actions,
      :invocation_audit,
      @invocation_facade,
      run: 2,
      current_id: 0,
      admit_effect: 0
    )

    bypasses =
      for {module, imports} <- production_imports,
          {target, _, _} = import <- imports,
          import in @retired_root_imports or target in @private_modules,
          do: {module, import}

    assert bypasses == [], "production consumers bypass audit facades: #{inspect(bypasses)}"
  end
end
