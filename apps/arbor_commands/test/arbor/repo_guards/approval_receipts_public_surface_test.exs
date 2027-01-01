defmodule Arbor.RepoGuards.ApprovalReceiptsPublicSurfaceTest do
  alias Arbor.RepoGuards.RuntimePortAssertions, as: RepoGuardsRuntimePortAssertions

  use ExUnit.Case, async: true

  @moduletag :fast

  @root Path.expand("../../../../..", __DIR__)
  @consumers [
    {:arbor_actions, "apps/arbor_actions/lib"},
    {:arbor_action_runtime, "packages/arbor_action_runtime/lib"},
    {:arbor_trust, "packages/arbor_trust/lib"}
  ]
  @facade Arbor.Security.ApprovalReceipts
  @broker Arbor.Security.ApprovalReceiptBroker
  @expected_imports %{
    Arbor.Actions.Shell => [{@facade, :argument_digest, 1}],
    Arbor.Trust.ApprovalGuard => [
      {@facade, :confirm_consumed, 5},
      {@facade, :running_approved?, 2}
    ],
    Arbor.Trust.ConfirmationTracker => [
      {@facade, :claim_issuer, 1},
      {@facade, :issue, 6}
    ]
  }
  @retired_root_imports [
    {Arbor.Security, :approval_argument_digest, 1},
    {Arbor.Security, :issue_approval_receipt, 5},
    {Arbor.Security, :issue_approval_receipt, 6},
    {Arbor.Security, :claim_approval_receipt_issuer, 0},
    {Arbor.Security, :claim_approval_receipt_issuer, 1},
    {Arbor.Security, :confirm_consumed_approval_receipt, 5}
  ]

  test "compiled Actions and Trust consumers use the approval receipts facade" do
    production_imports =
      Enum.flat_map(@consumers, fn {app, relative_source_root} ->
        beam_paths = Path.wildcard(Path.join(Application.app_dir(app, "ebin"), "Elixir.*.beam"))
        assert beam_paths != [], "missing compiled modules for #{app}"

        source_root = Path.expand(Path.join(@root, relative_source_root)) <> "/"

        Enum.flat_map(beam_paths, fn path ->
          {:ok, {module, [imports: imports, compile_info: compile_info]}} =
            :beam_lib.chunks(String.to_charlist(path), [:imports, :compile_info])

          source = compile_info |> Keyword.fetch!(:source) |> List.to_string() |> Path.expand()

          if String.starts_with?(source, source_root), do: [{module, imports}], else: []
        end)
      end)

    for {module, expected} <- @expected_imports do
      assert {^module, imports} =
               Enum.find(production_imports, fn {name, _} -> name == module end)

      assert MapSet.subset?(MapSet.new(expected), MapSet.new(imports))
    end

    RepoGuardsRuntimePortAssertions.assert_runtime_port(
      Arbor.Actions,
      :approval_receipts,
      @facade,
      argument_digest: 1,
      run_approved: 6,
      run_unapproved: 1
    )

    bypasses =
      for {module, imports} <- production_imports,
          {target, _, _} = import <- imports,
          import in @retired_root_imports or target == @broker,
          do: {module, import}

    assert bypasses == [],
           "Actions or Trust bypasses approval receipt facade: #{inspect(bypasses)}"
  end
end
