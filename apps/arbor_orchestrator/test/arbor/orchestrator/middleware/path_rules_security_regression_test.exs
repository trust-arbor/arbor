defmodule Arbor.Orchestrator.Middleware.PathRulesSecurityRegressionTest do
  @moduledoc """
  Security regression: a pipeline node opened a file that the trust profile of the
  agent blocks.

  A node that is not an action asks the security kernel, which knows the
  capabilities of the agent but not the rules of its profile.
  """
  use ExUnit.Case, async: false

  alias Arbor.Orchestrator.TestSupport.RecordedRefusals
  alias Arbor.Security
  alias Arbor.Trust

  @moduletag :integration
  @moduletag :security_regression

  setup do
    :ok = Security.TestBootstrap.start!()

    for {module, opts} <- [
          {Trust.EventStore, []},
          {Trust.Store, []},
          {Trust.Manager, [circuit_breaker: false, decay: false, event_store: true]}
        ],
        is_nil(Process.whereis(module)),
        do: start_supervised!({module, opts})

    for {app, key, value} <- [
          {:arbor_trust, :approval_guard_enabled, true},
          {:arbor_trust, :policy_enforcer_enabled, false},
          {:arbor_capabilities, :capability_signing_required, false},
          {:arbor_capabilities, :strict_identity_mode, false},
          {:arbor_capabilities, :identity_verification, false}
        ],
        do: put_env(app, key, value)

    {:ok, tmp} = Arbor.Common.SafePath.resolve_real(System.tmp_dir!())
    dir = Path.join(tmp, "node_path_rules_#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf!(dir) end)
    child = "digraph Child { s [shape=Mdiamond] d [shape=Msquare] s -> d }"

    for name <- ["open", "secrets"] do
      File.mkdir_p!(Path.join(dir, name))
      File.write!(Path.join([dir, name, "note.txt"]), "content of #{name}")
      File.write!(Path.join([dir, name, "child.dot"]), child)
    end

    File.ln_s!("secrets/note.txt", Path.join(dir, "link.txt"))

    [agent, caller] = for name <- ["agent", "caller"], do: agent(name, dir)
    %{agent: agent, caller: caller, dir: dir}
  end

  test "security regression: a node does not open a file that a rule blocks", ctx do
    set_rules(ctx.agent, ctx.dir)

    for {node, file} <- [
          {~s(type=read, path="FILE"), "note.txt"},
          {~s(type="file.write", content_key="text", output="FILE"), "new.txt"},
          {~s(type=compose, mode=invoke, graph_file="FILE"), "child.dot"}
        ] do
      assert {^node, :success} = {node, run(ctx, node, "open/" <> file).status}

      refused = run(ctx, node, "secrets/" <> file)
      assert {^node, :fail} = {node, refused.status}
      assert refused.failure_reason =~ "policy_denied"
    end

    assert run(ctx, ~s(type=read, path="FILE"), "link.txt").failure_reason =~ "policy_denied"
    refute File.exists?(Path.join(ctx.dir, "secrets/new.txt"))
  end

  test "security regression: a rule of the caller holds as well", ctx do
    set_rules(ctx.caller, ctx.dir)
    node = ~s(type=read, path="FILE")

    assert run(ctx, node, "secrets/note.txt").status == :success
    assert run(ctx, node, "open/note.txt", ctx.caller).status == :success
    assert run(ctx, node, "secrets/note.txt", ctx.caller).failure_reason =~ "policy_denied"
  end

  test "security regression: what a rule refuses is recorded for the one it belongs to", ctx do
    RecordedRefusals.install!()
    set_rules(ctx.caller, ctx.dir)

    for {node, operation, file} <- [
          {~s(type=read, path="FILE"), "read", "note.txt"},
          {~s(type="file.write", content_key="text", output="FILE"), "write", "new.txt"}
        ] do
      assert run(ctx, node, "open/" <> file, ctx.caller).status == :success
      assert RecordedRefusals.take() == []

      assert run(ctx, node, "secrets/" <> file, ctx.caller).status == :fail
      uri = "arbor://fs/" <> operation <> Path.join([ctx.dir, "secrets", file])
      assert RecordedRefusals.take() == [{ctx.caller, uri, ":policy_denied"}]
    end
  end

  defp agent(name, dir) do
    agent_id = "agent_node_rules_#{name}_#{System.unique_integer([:positive])}"
    {:ok, _profile} = Trust.create_trust_profile(agent_id)

    for resource <- [
          "arbor://fs/read#{dir}/**",
          "arbor://fs/write#{dir}/**",
          "arbor://orchestrator/**",
          "arbor://pipeline/run",
          "arbor://action/pipeline/run"
        ] do
      {:ok, _grant} = Security.grant_fixture(principal: agent_id, resource: resource)
    end

    on_exit(fn -> Security.TestCapabilityMutation.revoke_all(agent_id) end)
    agent_id
  end

  defp set_rules(agent_id, dir) do
    rules = %{
      "arbor://fs/read" => :auto,
      "arbor://fs/read#{dir}/secrets" => :block,
      "arbor://fs/write#{dir}/secrets" => :block
    }

    {:ok, _profile} = Trust.Store.update_profile(agent_id, &%{&1 | rules: rules})
  end

  defp run(ctx, node, file, caller \\ nil) do
    dot = """
    digraph PathRules {
      start [shape=Mdiamond]
      work [#{String.replace(node, "FILE", file)}]
      done [shape=Msquare]
      start -> work -> done
    }
    """

    {:ok, result} =
      Arbor.Orchestrator.run(dot,
        authorization: true,
        agent_id: ctx.agent,
        caller_id: caller || ctx.agent,
        workdir: ctx.dir,
        initial_values: %{"text" => "new"},
        authorizer: fn _principal, _type -> :ok end,
        resumable: false
      )

    result.final_outcome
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
