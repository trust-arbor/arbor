defmodule Arbor.Orchestrator.Middleware.FrozenTrustSecurityRegressionTest do
  @moduledoc """
  Security regression: a freeze of an agent's trust did not reach its pipelines.

  Nobody can be asked before a node runs, except by an action. A node that is not
  an action goes to the security kernel, which knows the capabilities of the agent
  and nothing about its trust profile.
  """
  use ExUnit.Case, async: false

  alias Arbor.Orchestrator.Middleware.CapabilityCheck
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
    dir = Path.join(tmp, "node_frozen_trust_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    File.write!(Path.join(dir, "note.txt"), "content of the note")

    File.write!(
      Path.join(dir, "child.dot"),
      "digraph Child { s [shape=Mdiamond] d [shape=Msquare] s -> d }"
    )

    [agent, caller] = for name <- ["agent", "caller"], do: agent(name, dir)
    %{agent: agent, caller: caller, dir: dir}
  end

  test "security regression: a node that cannot ask does not run for a frozen agent", ctx do
    nodes = [
      ~s(type=read, path="note.txt"),
      ~s(type="file.write", content_key="text", output="new.txt"),
      ~s(type=compose, mode=invoke, graph_file="child.dot")
    ]

    for node <- nodes, do: assert({node, run(ctx, node).status} == {node, :success})
    File.rm!(Path.join(ctx.dir, "new.txt"))

    :ok = Trust.freeze_trust(ctx.agent, :incident)

    for node <- nodes do
      refused = run(ctx, node)
      assert {^node, :fail} = {node, refused.status}
      assert refused.failure_reason =~ "trust_frozen"
    end

    refute File.exists?(Path.join(ctx.dir, "new.txt"))

    :ok = Trust.unfreeze_trust(ctx.agent)
    for node <- nodes, do: assert({node, run(ctx, node).status} == {node, :success})
  end

  test "security regression: nobody runs a node on the authority of a frozen caller", ctx do
    node = ~s(type=read, path="note.txt")
    assert run(ctx, node, ctx.caller).status == :success

    :ok = Trust.freeze_trust(ctx.caller, :incident)
    RecordedRefusals.install!()
    assert run(ctx, node, ctx.caller).failure_reason =~ "trust_frozen"
    assert [{frozen, "arbor://fs/read" <> _path, ":trust_frozen"}] = RecordedRefusals.take()
    assert frozen == ctx.caller

    assert run(ctx, node).status == :success
    assert RecordedRefusals.take() == []
  end

  test "steps that reach nothing outside go on", ctx do
    :ok = Trust.freeze_trust(ctx.agent, :incident)
    assert run(ctx, ~s(type=transform, transform=identity, source_key="text")).status == :success
  end

  # A step that a freeze stops would silence the agent, and nobody could talk to it
  # about what happened. Give such a step an address below arbor://orchestrator, or
  # let the model decide on it as a tool call, which is asked about.
  test "no step of a turn or a heartbeat is stopped by a freeze" do
    {:ok, profile} = Arbor.Contracts.Trust.Profile.new("agent_session_steps")
    frozen = Trust.Authority.freeze(profile, :incident)

    for name <- ["turn", "heartbeat"] do
      {:ok, graph} =
        "../../../../specs/pipelines/session/#{name}.dot"
        |> Path.expand(__DIR__)
        |> File.read!()
        |> Arbor.Orchestrator.compile()

      resources =
        for {id, node} <- graph.nodes,
            resource <- CapabilityCheck.capability_resources(node),
            do: {name, id, resource}

      assert length(resources) >= map_size(graph.nodes)

      assert Enum.filter(resources, fn {_name, _id, resource} ->
               Trust.Authority.frozen_mode(frozen, resource) != :auto
             end) == []
    end
  end

  defp agent(name, dir) do
    agent_id = "agent_node_frozen_#{name}_#{System.unique_integer([:positive])}"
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

  defp run(ctx, node, caller \\ nil) do
    dot = """
    digraph FrozenTrust {
      start [shape=Mdiamond]
      work [#{node}]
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
