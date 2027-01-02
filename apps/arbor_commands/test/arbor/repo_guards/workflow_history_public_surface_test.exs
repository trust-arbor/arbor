defmodule Arbor.RepoGuards.WorkflowHistoryPublicSurfaceTest do
  use ExUnit.Case, async: true

  @moduletag :fast

  test "historical reads expose only the two named operations" do
    assert Code.ensure_loaded?(Arbor.Orchestrator.RunHistory)

    assert Arbor.Orchestrator.RunHistory.__info__(:functions) == [
             list_active: 0,
             list_recent: 0
           ]
  end

  test "Gateway uses the historical read facade without importing the mutable registry" do
    {:ok, {Arbor.Gateway.MCP.Handler, [imports: imports]}} =
      Arbor.Gateway.MCP.Handler
      |> :code.which()
      |> :beam_lib.chunks([:imports])

    assert {Arbor.Orchestrator.RunHistory, :list_active, 0} in imports
    assert {Arbor.Orchestrator.RunHistory, :list_recent, 0} in imports

    refute Enum.any?(imports, fn {module, _function, _arity} ->
             module == Arbor.Orchestrator.JobRegistry
           end)

    # Current lifecycle remains a separate feed with its existing fallback.
    assert {Arbor.Orchestrator.PipelineStatus, :list_active, 0} in imports
    assert {Arbor.Orchestrator.PipelineStatus, :list_recent, 1} in imports
  end

  test "the history facade keeps legacy store access behind its existing adapter" do
    assert Code.ensure_loaded?(Arbor.Orchestrator.RunHistory)

    {:ok, {Arbor.Orchestrator.RunHistory, [imports: imports]}} =
      Arbor.Orchestrator.RunHistory
      |> :code.which()
      |> :beam_lib.chunks([:imports])

    assert {Arbor.Orchestrator.RunLifecycle.LegacyJobAdapter, :list_active, 0} in imports
    assert {Arbor.Orchestrator.RunLifecycle.LegacyJobAdapter, :list_recent, 0} in imports

    refute Enum.any?(imports, fn {module, _function, _arity} ->
             module in [
               Arbor.Orchestrator.JobRegistry,
               Arbor.Persistence.Core,
               Arbor.Persistence.BufferedStore
             ]
           end)
  end
end
