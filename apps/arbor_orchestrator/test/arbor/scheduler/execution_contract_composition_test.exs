defmodule Arbor.Scheduler.ExecutionContractCompositionTest do
  use ExUnit.Case, async: true

  @moduletag :fast

  alias Arbor.Orchestrator
  alias Arbor.Orchestrator.Engine.Outcome

  test "the real facade exposes path, principal, authority, opts in that order" do
    path =
      Path.join(
        System.tmp_dir!(),
        "scheduler-facade-contract-#{System.unique_integer([:positive])}.dot"
      )

    File.write!(path, "digraph facade_contract { start [shape=Mdiamond] }")
    on_exit(fn -> File.rm(path) end)
    facade = Orchestrator

    assert Code.ensure_loaded?(facade)
    assert function_exported?(facade, :run_file_as, 4)

    assert {:error, :invalid_run_credential} =
             apply(facade, :run_file_as, [path, "agent_contract_probe", :not_an_authority, []])
  end

  describe "real execution result classification" do
    test "complete success with a real Engine outcome is admitted" do
      assert {:ok, :success} = Orchestrator.classify_run_result(result(:success))
    end

    for status <- [:partial_success, :retry, :fail, :skipped] do
      test "#{status} with a real Engine outcome is refused" do
        status = unquote(status)

        assert {:error, {:pipeline_outcome, ^status}} =
                 Orchestrator.classify_run_result(result(status))
      end
    end

    test "unknown real Engine outcome status fails closed" do
      assert {:error, :invalid_run_result} = Orchestrator.classify_run_result(result(:unknown))
    end
  end

  defp result(status) do
    %{
      run_id: "scheduler-classifier-composition",
      completed_nodes: ["start", "done"],
      context: %{},
      final_outcome: %Outcome{status: status}
    }
  end
end
