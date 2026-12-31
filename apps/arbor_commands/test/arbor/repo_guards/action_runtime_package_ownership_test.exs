defmodule Arbor.RepoGuards.ActionRuntimePackageOwnershipTest do
  use ExUnit.Case, async: true

  @moduletag :fast
  @runtime_modules [
    Arbor.Actions,
    Arbor.Actions.Taint,
    Arbor.Actions.TaintEnforcement,
    Arbor.Actions.TaintEvents,
    Arbor.Actions.Egress
  ]
  @root_exports [
    action_namespace_capability_profiles: 0,
    approval_wait_ms: 0,
    asked_resource: 3,
    auth_scope: 1,
    authorization_admission_owner: 1,
    authorize_and_execute: 3,
    authorize_and_execute: 4,
    authorize_and_execute_with_outcome: 3,
    authorize_and_execute_with_outcome: 4,
    authorize_and_execute_with_receipt: 3,
    authorize_and_execute_with_receipt: 4,
    authorize_facade_op: 2,
    authorized_principal: 2,
    batch_call: 1,
    canonical_uri_for: 2,
    capability_uri_prefixes: 0,
    channel_authority_operation: 1,
    execute_action: 2,
    execute_action: 3,
    execute_approved: 4,
    execute_batch: 1,
    execute_batch: 2,
    execution_binding_digest: 1,
    execution_dependencies: 1,
    execution_idempotency: 1,
    execution_idempotency: 2,
    execution_policy_snapshot: 0,
    runtime_descriptor: 1,
    unauthorized_message: 1
  ]

  test "generic runtime modules have exactly one package source and BEAM owner" do
    specs =
      for path <- Path.wildcard(Path.join(Mix.Project.build_path(), "lib/*/ebin/*.app")),
          {:ok, [{:application, app, properties}]} = :file.consult(String.to_charlist(path)),
          do: {app, Keyword.fetch!(properties, :modules)}

    assert length(specs) > 30

    for module <- @runtime_modules do
      assert for({app, modules} <- specs, module in modules, do: app) == [:arbor_action_runtime]
      beams = Path.wildcard(Path.join(Mix.Project.build_path(), "lib/*/ebin/#{module}.beam"))
      assert length(beams) == 1
      assert Code.ensure_loaded?(module)
      source = module.module_info(:compile) |> Keyword.fetch!(:source) |> List.to_string()
      assert source =~ "/packages/arbor_action_runtime/lib/"
    end
  end

  test "the runtime facade has the reviewed small API and explicit Boundary exports" do
    assert Code.ensure_loaded?(Arbor.Actions)
    assert Enum.sort(Arbor.Actions.__info__(:functions)) == Enum.sort(@root_exports)
    [boundary] = Keyword.fetch!(Arbor.Actions.__info__(:attributes), Boundary)
    assert boundary.app == :arbor_action_runtime
    assert boundary.opts[:top_level?] == true
    exports = Keyword.fetch!(boundary.opts, :exports)
    assert is_list(exports)
    assert Arbor.Actions.Catalog in Enum.map(exports, &Module.concat(Arbor.Actions, &1))
    assert Arbor.Actions.Observations in Enum.map(exports, &Module.concat(Arbor.Actions, &1))
    assert Arbor.Actions.Taint in Enum.map(exports, &Module.concat(Arbor.Actions, &1))
  end

  test "the package is passive and imports only its normal lower libraries" do
    assert [_ | _] = modules = Application.spec(:arbor_action_runtime, :modules)
    assert Application.spec(:arbor_action_runtime, :mod) in [nil, []]
    applications = Application.spec(:arbor_action_runtime, :applications)
    assert :arbor_kernel in applications
    assert :arbor_support in applications
    refute :arbor_capabilities in applications

    owners =
      for path <- Path.wildcard(Path.join(Mix.Project.build_path(), "lib/*/ebin/*.app")),
          {:ok, [{:application, app, properties}]} = :file.consult(String.to_charlist(path)),
          module <- Keyword.fetch!(properties, :modules),
          into: %{},
          do: {module, app}

    leaks =
      for module <- modules,
          {:ok, {^module, [imports: imports]}} =
            :beam_lib.chunks(:code.which(module), [:imports]),
          {target, name, arity} <- imports,
          String.starts_with?(Atom.to_string(target), "Elixir.Arbor."),
          Map.get(owners, target) not in [:arbor_action_runtime, :arbor_kernel, :arbor_support],
          do: {module, target, name, arity}

    assert leaks == []
  end
end
