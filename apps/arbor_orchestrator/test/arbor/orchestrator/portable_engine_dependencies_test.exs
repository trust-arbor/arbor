defmodule Arbor.Orchestrator.PortableEngineDependenciesTest do
  use ExUnit.Case, async: true

  @moduletag :fast

  alias Arbor.Orchestrator.Engine
  alias Arbor.Orchestrator.Engine.Checkpoint
  alias Arbor.Orchestrator.RecoveryCoordinator
  alias Arbor.Orchestrator.RunJournal

  test "checkpoint store operations use the Persistence library boundary" do
    calls = imports(Checkpoint)

    for {name, arity} <- [delete: 4, durability_class: 3, get: 4, list: 3, put: 5] do
      assert {Arbor.Persistence.Core, name, arity} in calls
    end

    refute Enum.any?(calls, fn {module, _, _} -> module == Arbor.Persistence end)
  end

  test "journal storage and fencing use the Persistence library boundary" do
    calls = imports(RunJournal)

    for {name, arity} <- [
          compare_and_swap: 6,
          delete: 4,
          durability_class: 3,
          get: 4,
          list: 3,
          put: 5,
          supports_compare_and_swap?: 1
        ] do
      assert {Arbor.Persistence.Core, name, arity} in calls
    end

    refute Enum.any?(calls, fn {module, _, _} -> module == Arbor.Persistence end)
  end

  test "handler code identity uses its Support owner without the Runtime facade" do
    calls = imports(Engine)

    assert {Arbor.Common.LoadedModuleIdentity, :sha256, 1} in calls
    refute {Arbor.Common, :loaded_module_sha256, 1} in calls
  end

  test "recovery private state uses its Custody owner without the Runtime facade" do
    calls = imports(RecoveryCoordinator)

    for {name, arity} <- [
          close_process_private_state: 1,
          fetch_process_private_state: 3,
          open_process_private_state: 4,
          replace_process_private_state: 4
        ] do
      assert {Arbor.Custody, name, arity} in calls
      refute {Arbor.Common, name, arity} in calls
    end
  end

  defp imports(module) do
    {:ok, {^module, [imports: calls]}} =
      module |> :code.which() |> :beam_lib.chunks([:imports])

    calls
  end
end
