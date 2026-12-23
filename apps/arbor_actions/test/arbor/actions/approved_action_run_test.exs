defmodule Arbor.Actions.ApprovedActionRunTest do
  @moduledoc """
  A grant marked `requires_approval` is refused wherever it is presented without
  an approval. An action also checks its own address while it runs, so without a
  link between the two an approved file action was refused, or asked about again,
  by its own check.
  """

  use ExUnit.Case, async: false

  alias Arbor.Actions
  alias Arbor.Security
  alias Arbor.Security.ApprovalReceipts
  alias Arbor.Security.TestApprovalReceipts

  @moduletag :fast

  defmodule Router do
    @behaviour Arbor.Security.Contracts.InteractionRouter

    @impl true
    def request(attrs, _opts \\ []) do
      request_id = "irq_" <> Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)
      send(self(), {:asked, request_id, attrs.resource_uri})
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

  # An action of the same agent that starts another one below its own address and
  # hands its context on, as the coding actions do.
  defmodule WriteThrough do
    use Jido.Action,
      name: "test_write_through",
      description: "Starts a file write",
      schema: [path: [type: :string, required: true], content: [type: :string, required: true]]

    def authorization_resource(%{path: path}),
      do: {:ok, "arbor://fs/write" <> Path.dirname(path)}

    @impl true
    def run(params, context) do
      result =
        Arbor.Actions.authorize_and_execute(
          context.agent_id,
          Arbor.Actions.File.Write,
          params,
          context
        )

      {:ok, %{nested: result}}
    end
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
          {:arbor_trust, :approval_guard_enabled, false},
          {:arbor_trust, :policy_enforcer_enabled, false}
        ],
        do: put_env(app, key, value)

    {:ok, tmp} = Arbor.Common.SafePath.resolve_real(System.tmp_dir!())
    dir = Path.join(tmp, "approved_action_run_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)

    agent_id = "agent_approved_run_#{System.unique_integer([:positive])}"

    for operation <- ["read", "write"] do
      {:ok, _grant} =
        Security.grant_fixture(
          principal: agent_id,
          resource: "arbor://fs/#{operation}#{dir}/**",
          constraints: %{requires_approval: true}
        )
    end

    on_exit(fn -> Security.TestCapabilityMutation.revoke_all(agent_id) end)

    %{agent_id: agent_id, dir: dir, note: Path.join(dir, "note.txt")}
  end

  test "an approved write is one question and then writes", ctx do
    params = %{path: ctx.note, content: "approved"}
    uri = "arbor://fs/write#{ctx.note}"

    assert {:ok, :pending_approval, request_id} = run(ctx, Actions.File.Write, params)
    assert_received {:asked, ^request_id, ^uri}
    refute File.exists?(ctx.note)

    context = %{approved_invocation: receipt(ctx, uri, params)}
    assert {:ok, %{path: written}} = run(ctx, Actions.File.Write, params, context)
    assert written == ctx.note
    assert File.read!(ctx.note) == "approved"
    refute_received {:asked, _request_id, _uri}

    # The approval was for that one write.
    assert {:error, :unauthorized} = run(ctx, Actions.File.Write, params, context)
    assert {:ok, :pending_approval, _request_id} = run(ctx, Actions.File.Write, params)
  end

  test "an approved read is one question and then reads", ctx do
    File.write!(ctx.note, "content")
    params = %{path: ctx.note}
    uri = "arbor://fs/read#{ctx.note}"

    assert {:ok, :pending_approval, request_id} = run(ctx, Actions.File.Read, params)
    assert_received {:asked, ^request_id, ^uri}

    context = %{approved_invocation: receipt(ctx, uri, params)}
    assert {:ok, %{content: "content"}} = run(ctx, Actions.File.Read, params, context)
    refute_received {:asked, _request_id, _uri}
  end

  # The grants and the question name the workspace as the caller does. The files are
  # opened under the real path.
  test "an approved file action runs when the workspace is an alias", ctx do
    link = ctx.dir <> "_link"
    File.ln_s!(ctx.dir, link)
    on_exit(fn -> File.rm(link) end)

    for operation <- ["read", "write"] do
      {:ok, _grant} =
        Security.grant_fixture(
          principal: ctx.agent_id,
          resource: "arbor://fs/#{operation}#{link}/**",
          constraints: %{requires_approval: true}
        )
    end

    for {action, operation, params, expected} <- [
          {Actions.File.Write, "write", %{path: "note.txt", content: "one"}, %{bytes_written: 3}},
          {Actions.File.Edit, "write", %{path: "note.txt", old_string: "one", new_string: "two"},
           %{replacements_made: 1}},
          {Actions.File.Read, "read", %{path: "note.txt"}, %{content: "two"}},
          {Actions.File.Exists, "read", %{path: "note.txt"}, %{exists: true}},
          {Actions.File.Search, "read", %{path: ".", pattern: "two"}, %{count: 1}},
          {Actions.File.Glob, "read", %{pattern: "*.txt"}, %{count: 1}}
        ] do
      named = if params[:path] == "note.txt", do: link <> "/note.txt", else: link
      uri = "arbor://fs/#{operation}#{named}"
      context = %{workspace: link}

      assert {:ok, :pending_approval, request_id} = run(ctx, action, params, context)
      assert_received {:asked, ^request_id, ^uri}

      context = Map.put(context, :approved_invocation, receipt(ctx, uri, params))
      assert {:ok, result} = run(ctx, action, params, context)
      assert {action, Map.take(result, Map.keys(expected))} == {action, expected}
      refute_received {:asked, _request_id, _uri}
    end
  end

  test "an action that an approved one starts asks for itself", ctx do
    params = %{path: ctx.note, content: "nobody approved this"}
    outer_uri = "arbor://fs/write#{ctx.dir}"
    {:ok, _grant} = Security.grant_fixture(principal: ctx.agent_id, resource: outer_uri)
    context = %{approved_invocation: receipt(ctx, outer_uri, params)}

    assert {:ok, %{nested: {:ok, :pending_approval, request_id}}} =
             run(ctx, WriteThrough, params, context)

    inner_uri = "arbor://fs/write#{ctx.note}"
    assert_received {:asked, ^request_id, ^inner_uri}
    refute File.exists?(ctx.note)
  end

  defp run(ctx, action, params, context \\ %{}),
    do: Actions.authorize_and_execute(ctx.agent_id, action, params, context)

  defp receipt(ctx, uri, params) do
    {:ok, digest} = ApprovalReceipts.argument_digest(params)
    {:ok, receipt} = TestApprovalReceipts.issue(ctx.agent_id, uri, :execute, digest, "irq_test")
    receipt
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
