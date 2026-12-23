defmodule Arbor.Actions.PathRulesSecurityRegressionTest do
  @moduledoc """
  Security regression: an agent reached a file that its trust profile blocks, or
  holds at `:ask`, by naming it differently.

  The rules were looked up for the path as the call wrote it. A relative path, a
  link, another letter case or a directory further up led to the same file under
  another rule. After that, only the security kernel was asked, which knows the
  capabilities of the agent but not the rules of its profile.
  """
  use ExUnit.Case, async: false

  alias Arbor.Actions
  alias Arbor.Actions.File.{Exists, Glob, List, Read, Search}
  alias Arbor.Security
  alias Arbor.Security.ApprovalReceipts
  alias Arbor.Security.TestApprovalReceipts
  alias Arbor.Trust

  @moduletag :fast
  @moduletag :security_regression

  @ignores_case File.dir?(String.upcase(__DIR__))
  @other_case if @ignores_case, do: ["SECRETS/key.txt", "secrets/KEY.txt"], else: []

  defmodule Router do
    @behaviour Arbor.Security.Contracts.InteractionRouter

    @impl true
    def request(attrs, _opts \\ []) do
      request_id = "irq_" <> Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)
      send(self(), {:asked, attrs.resource_uri})
      {:ok, request_id}
    end
  end

  defmodule Operator do
    @behaviour Arbor.Security.Contracts.OperatorResolver

    @impl true
    def resolve_operator(_principal_id), do: {:ok, "operator_test"}
  end

  defmodule Consensus do
    def submit(_proposal, _opts \\ []), do: {:ok, "proposal_test"}
    def healthy?, do: true
  end

  setup do
    for {app, key, value} <- [
          {:arbor_capabilities, :reflex_checking_enabled, false},
          {:arbor_capabilities, :capability_signing_required, false},
          {:arbor_capabilities, :strict_identity_mode, false},
          {:arbor_capabilities, :uri_registry_enforcement, false},
          {:arbor_capabilities, :consensus_escalation_enabled, true},
          {:arbor_capabilities, :consensus_module, Consensus},
          {:arbor_capabilities, :use_interaction_router_for_approval, true},
          {:arbor_capabilities, :interaction_router, Router},
          {:arbor_capabilities, :operator_resolver, Operator},
          {:arbor_trust, :approval_guard_enabled, true},
          {:arbor_trust, :policy_enforcer_enabled, true}
        ],
        do: put_env(app, key, value)

    for {module, opts} <- [
          {Trust.EventStore, []},
          {Trust.Store, []},
          {Trust.Manager, [circuit_breaker: false, decay: false, event_store: true]}
        ],
        is_nil(Process.whereis(module)),
        do: start_supervised!({module, opts})

    {:ok, tmp} = Arbor.Common.SafePath.resolve_real(System.tmp_dir!())
    ws = Path.join(tmp, "path_rules_#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf!(ws) end)

    for {name, content} <- [
          {"plain.txt", "needle plain"},
          {"private/diary.txt", "needle private"},
          {"secrets/key.txt", "needle secret"}
        ] do
      File.mkdir_p!(Path.dirname(Path.join(ws, name)))
      File.write!(Path.join(ws, name), content)
    end

    File.ln_s!("secrets/key.txt", Path.join(ws, "note.txt"))
    File.ln_s!("secrets", Path.join(ws, "folder"))
    File.ln_s!("private/diary.txt", Path.join(ws, "page.txt"))

    {:ok, identity} = Security.generate_identity()
    :ok = Security.register_identity_fixture(identity)
    agent_id = identity.agent_id
    {:ok, _profile} = Trust.create_trust_profile(agent_id)

    rules = %{
      "arbor://fs/list" => :auto,
      "arbor://fs/read" => :auto,
      "arbor://fs/read#{ws}/private" => :ask,
      "arbor://fs/list#{ws}/secrets" => :block,
      "arbor://fs/read#{ws}/secrets" => :block
    }

    {:ok, _profile} = Trust.Store.update_profile(agent_id, &%{&1 | baseline: :ask, rules: rules})

    for operation <- ["read", "list"] do
      {:ok, _grant} =
        Security.grant_fixture(principal: agent_id, resource: "arbor://fs/#{operation}/**")
    end

    on_exit(fn ->
      Security.TestCapabilityMutation.revoke_all(agent_id)
      Security.deregister_identity_fixture(agent_id)
    end)

    {:ok, agent_id: agent_id, ws: ws}
  end

  test "security regression: a blocked file is refused under every name", ctx do
    assert {:ok, %{content: "needle plain"}} = run(ctx, Read, %{path: "plain.txt"})

    names = ["secrets/key.txt", "./secrets/../secrets/key.txt", "note.txt", "folder/key.txt"]

    for name <- names ++ @other_case, path <- [name, Path.join(ctx.ws, name)] do
      for {action, params} <- [
            {Read, %{path: path}},
            {Exists, %{path: path}},
            {Search, %{path: path, pattern: "needle"}}
          ],
          do: assert({path, action, run(ctx, action, params)} == {path, action, refused()})
    end

    for path <- ["secrets", "folder", Path.join(ctx.ws, "folder")],
        do: assert({path, run(ctx, List, %{path: path})} == {path, refused()})

    refute_received {:asked, _uri}
  end

  test "security regression: a file at :ask is asked about under every name", ctx do
    for name <- ["private/diary.txt", "page.txt"], path <- [name, Path.join(ctx.ws, name)] do
      asked = "arbor://fs/read" <> Path.join(ctx.ws, name)

      assert {^path, {:ok, :pending_approval, _request_id}} =
               {path, run(ctx, Read, %{path: path})}

      assert_received {:asked, ^asked}
    end
  end

  test "security regression: a search leaves out what a rule holds back below it", ctx do
    params = %{path: ".", pattern: "needle"}
    assert {:ok, %{matches: matches}} = run(ctx, Search, params)
    assert names(ctx, Enum.map(matches, & &1.file)) == ["plain.txt"]
  end

  test "security regression: an approved search shows what is at :ask, not what is blocked",
       ctx do
    set_rule(ctx, "arbor://fs/read" <> ctx.ws, :ask)
    params = %{path: ctx.ws, pattern: "needle"}

    assert {:ok, :pending_approval, _request_id} = run(ctx, Search, params)
    assert {:ok, %{matches: matches}} = run(ctx, Search, params, approved(ctx, ctx.ws, params))

    assert names(ctx, Enum.map(matches, & &1.file)) ==
             ["page.txt", "plain.txt", "private/diary.txt"]
  end

  test "security regression: a glob does not list a directory that a rule holds back", ctx do
    for params <- [
          %{pattern: "**/*.txt"},
          %{pattern: "**/*.txt", base_path: "."},
          %{pattern: "**/*.txt", base_path: ctx.ws}
        ] do
      assert {:ok, %{matches: matches, count: count}} = run(ctx, Glob, params)
      assert Enum.uniq(names(ctx, matches)) == ["note.txt", "page.txt", "plain.txt"]
      assert count == length(matches)
    end

    for pattern <- ["secrets/*", "folder/*", "private/*"],
        do: assert({:ok, %{matches: []}} = run(ctx, Glob, %{pattern: pattern}))
  end

  # The facade looked at `path` first, which a glob does not use.
  test "security regression: another path parameter does not stand in for the base", ctx do
    params = %{pattern: "*", base_path: Path.join(ctx.ws, "secrets"), path: ctx.ws}
    assert run(ctx, Glob, params) == refused()
  end

  test "security regression: a block holds for an action that has another address", ctx do
    File.write!(Path.join(ctx.ws, "secrets/data.jsonl"), ~s({"input": "secret"}\n))
    File.write!(Path.join(ctx.ws, "open.jsonl"), ~s({"input": "open"}\n))
    context = %{agent_id: ctx.agent_id}
    load = &Actions.EvalPipeline.LoadDataset.run(%{path: &1, workdir: ctx.ws}, context)

    assert {:ok, %{count: 1}} = load.("open.jsonl")
    assert {:error, message} = load.("secrets/data.jsonl")
    assert message =~ "policy_denied"
  end

  defp run(ctx, action, params, context \\ %{}) do
    context = Map.put(context, :workspace, ctx.ws)
    Actions.authorize_and_execute(ctx.agent_id, action, params, context)
  end

  defp refused, do: {:error, :unauthorized}

  defp approved(ctx, path, params) do
    {:ok, digest} = ApprovalReceipts.argument_digest(params)
    uri = "arbor://fs/read" <> path
    {:ok, receipt} = TestApprovalReceipts.issue(ctx.agent_id, uri, :execute, digest, "irq_test")
    %{approved_invocation: receipt}
  end

  defp set_rule(ctx, prefix, mode) do
    {:ok, _profile} =
      Trust.Store.update_profile(ctx.agent_id, &%{&1 | rules: Map.put(&1.rules, prefix, mode)})
  end

  defp names(ctx, paths),
    do: paths |> Enum.map(&Path.relative_to(Path.expand(&1), ctx.ws)) |> Enum.sort()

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
