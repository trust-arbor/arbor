defmodule Arbor.Agent.Eval.TaskEvalCleanupTest do
  @moduledoc """
  TaskEval releases its temporary OpenCode Zen heartbeat binding during
  principal cleanup. The LLM session owner closes the separate session.
  """

  use ExUnit.Case, async: false
  @moduletag :fast

  alias Arbor.Agent.Eval.TaskEval
  alias Arbor.LLM.OpenCodeZen.ProbeAuthorization

  defmodule ProbeHost do
    def authorize_probe_session(_owner, _ids, _evidence),
      do: {:ok, %{ttl_ms: 30_000, liveness_pin: %{fixture: true}}}

    def probe_session_live?(%{fixture: true}), do: :ok
  end

  test "cleanup_eval_principal revokes the heartbeat worker binding" do
    previous = Application.fetch_env(:arbor_llm, :opencode_zen_probe_authorizer)
    Application.put_env(:arbor_llm, :opencode_zen_probe_authorizer, ProbeHost)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:arbor_llm, :opencode_zen_probe_authorizer, value)
        :error -> Application.delete_env(:arbor_llm, :opencode_zen_probe_authorizer)
      end
    end)

    agent_id = "agent_eval_cleanup_#{System.unique_integer([:positive])}"
    candidate = "unadmitted-eval-cleanup-#{System.unique_integer([:positive])}"
    worker = spawn(fn -> Process.sleep(:infinity) end)
    on_exit(fn -> if Process.alive?(worker), do: Process.exit(worker, :kill) end)

    assert {:ok, handle} = ProbeAuthorization.open([candidate], %{})
    assert :ok = ProbeAuthorization.bind_heartbeat(handle, agent_id, self())
    assert :ok = ProbeAuthorization.activate_heartbeat(handle, agent_id)
    assert :ok = ProbeAuthorization.delegate_worker(agent_id, worker)

    assert :ok = TaskEval.cleanup_eval_principal(agent_id, nil, handle)

    assert {:error, :probe_service_not_authorized} =
             ProbeAuthorization.delegate_worker(agent_id, worker)

    assert :ok = ProbeAuthorization.close(handle)
  end
end
