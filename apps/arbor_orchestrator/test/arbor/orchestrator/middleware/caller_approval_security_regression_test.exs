defmodule Arbor.Orchestrator.Middleware.CallerApprovalSecurityRegressionTest do
  @moduledoc """
  Security regression: a run on behalf of somebody else did what that caller may do
  only after approval.

  The run needs the authority of the principal and of the caller. A capability of
  the caller marked `requires_approval` counted as held, although the principal acts
  without a question and nobody was ever asked about the caller.
  """
  use ExUnit.Case, async: false

  alias Arbor.Orchestrator.ActionsExecutor
  alias Arbor.Security

  @moduletag :integration
  @moduletag :security_regression

  setup do
    :ok = Security.TestBootstrap.start!()

    for {app, key, value} <- [
          {:arbor_trust, :approval_guard_enabled, false},
          {:arbor_trust, :policy_enforcer_enabled, false},
          {:arbor_capabilities, :capability_signing_required, false},
          {:arbor_capabilities, :strict_identity_mode, false},
          {:arbor_capabilities, :identity_verification, false}
        ],
        do: put_env(app, key, value)

    {:ok, tmp} = Arbor.Common.SafePath.resolve_real(System.tmp_dir!())
    dir = Path.join(tmp, "caller_approval_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    File.write!(Path.join(dir, "note.txt"), "content")

    %{agent: agent(dir, %{}), dir: dir}
  end

  test "security regression: a node is refused if the caller's capability needs approval", ctx do
    dot = """
    digraph CallerApproval {
      start [shape=Mdiamond]
      work [type=read, path="note.txt"]
      done [shape=Msquare]
      start -> work -> done
    }
    """

    run = fn caller ->
      {:ok, result} =
        Arbor.Orchestrator.run(dot,
          authorization: true,
          agent_id: ctx.agent,
          caller_id: caller,
          workdir: ctx.dir,
          authorizer: fn _principal, _type -> :ok end,
          resumable: false
        )

      result.final_outcome
    end

    assert run.(agent(ctx.dir, %{})).status == :success

    refused = run.(agent(ctx.dir, %{requires_approval: true}))
    assert refused.status == :fail
    assert refused.failure_reason =~ "Caller authority check failed"
  end

  test "security regression: a tool call is refused if the caller's capability needs approval",
       ctx do
    read = fn caller ->
      ActionsExecutor.execute("file_read", %{"path" => "note.txt"}, ctx.dir,
        agent_id: ctx.agent,
        caller_id: caller
      )
    end

    assert {:ok, output} = read.(agent(ctx.dir, %{}))
    assert output =~ "content"

    assert {:error, message} = read.(agent(ctx.dir, %{requires_approval: true}))
    assert message =~ "caller_authority_missing"
  end

  defp agent(dir, constraints) do
    agent_id = "agent_caller_approval_#{System.unique_integer([:positive])}"

    for resource <- ["arbor://fs/read#{dir}/**", "arbor://orchestrator/**"] do
      # Only the right to read differs, so that the rest of the run is the same.
      constraints = if resource =~ "fs/read", do: constraints, else: %{}

      {:ok, _grant} =
        Security.grant_fixture(
          principal: agent_id,
          resource: resource,
          constraints: constraints
        )
    end

    on_exit(fn -> Security.TestCapabilityMutation.revoke_all(agent_id) end)
    agent_id
  end

  defp put_env(app, key, value) do
    previous = Application.fetch_env(app, key)
    Application.put_env(app, key, value)

    on_exit(fn ->
      case previous do
        {:ok, old} -> Application.put_env(app, key, old)
        :error -> Application.delete_env(app, key)
      end
    end)
  end
end
