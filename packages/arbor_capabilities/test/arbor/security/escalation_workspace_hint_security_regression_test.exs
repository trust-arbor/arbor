defmodule Arbor.Security.EscalationWorkspaceHintSecurityRegressionTest do
  @moduledoc """
  Security regression: an approval request must not tell the approver that a path
  is inside the workspace when a symlink takes it outside.

  `risk_hints.in_workspace` is shown to the human who decides about a pending
  file operation. When `SafePath.resolve_within/2` reported an escape, the
  escalation asked again by comparing the unresolved path with the workspace
  prefix, which holds for `<workspace>/link/secret` wherever `link` points. An
  agent that can create a symlink could make an operation on any file look like
  routine work inside its own workspace.
  """

  use ExUnit.Case, async: false

  @moduletag :fast
  @moduletag security: :regression

  alias Arbor.Security
  alias Arbor.Security.FileGuard

  defmodule CapturingConsensus do
    @moduledoc false
    def healthy?, do: true

    def submit(proposal, _opts) do
      send(self(), {:proposal, proposal})
      {:ok, "proposal_workspace_hint"}
    end
  end

  setup do
    settings = [
      consensus_escalation_enabled: true,
      consensus_module: CapturingConsensus,
      use_interaction_router_for_approval: false
    ]

    for {key, value} <- settings do
      previous = Application.fetch_env(:arbor_capabilities, key)
      Application.put_env(:arbor_capabilities, key, value)

      on_exit(fn ->
        case previous do
          {:ok, value} -> Application.put_env(:arbor_capabilities, key, value)
          :error -> Application.delete_env(:arbor_capabilities, key)
        end
      end)
    end

    root = Path.join(System.tmp_dir!(), "workspace_hint_#{System.unique_integer([:positive])}")
    workspace = Path.join(root, "workspace")
    outside = Path.join(root, "outside")

    File.mkdir_p!(Path.join(workspace, "src"))
    File.mkdir_p!(Path.join(outside, "nested"))
    on_exit(fn -> File.rm_rf!(root) end)

    File.write!(Path.join(workspace, "src/file.txt"), "inside")
    File.write!(Path.join(outside, "secret"), "outside")

    link(workspace, "to_directory", outside)
    link(workspace, "to_nested", Path.join(outside, "nested"))
    link(workspace, "to_file", Path.join(outside, "secret"))
    link(workspace, "dangling", Path.join(outside, "missing"))
    link(workspace, "to_inside", Path.join(workspace, "src"))
    link(workspace, "loop", Path.join(workspace, "loop"))
    link(root, "workspace_alias", workspace)

    {:ok, root: root, workspace: workspace, outside: outside}
  end

  test "security regression: a path that leaves through a symlink is not labelled inside",
       %{workspace: workspace} do
    for escape <- [
          "to_file",
          "to_directory/secret",
          "to_directory/not_created_yet",
          "dangling",
          # The kernel follows the link first, so this is `outside/secret`.
          "to_nested/../secret"
        ] do
      assert {escape, false} == {escape, hint(Path.join(workspace, escape), workspace)}
    end

    assert File.read!(Path.join(workspace, "to_nested/../secret")) == "outside"
  end

  test "security regression: a path that cannot be resolved is not labelled inside",
       %{workspace: workspace} do
    for unknown <- ["loop", "loop/file.txt", "%2e%2e/file.txt"] do
      assert {unknown, false} == {unknown, hint(Path.join(workspace, unknown), workspace)}
    end
  end

  test "security regression: authorize/4 shows the approver the same label",
       %{workspace: workspace} do
    agent_id = "agent_workspace_hint_#{System.unique_integer([:positive])}"

    {:ok, capability} =
      Security.grant_fixture(
        principal: agent_id,
        resource: FileGuard.resource_uri(:write, workspace) <> "/**",
        constraints: %{requires_approval: true}
      )

    on_exit(fn -> Security.revoke_fixture(capability.id) end)

    for {relative, expected} <- [{"to_directory/secret", false}, {"src/file.txt", true}] do
      path = Path.join(workspace, relative)

      assert {:ok, :pending_approval, "proposal_workspace_hint"} =
               Security.authorize(agent_id, FileGuard.resource_uri(:write, path), :execute,
                 file_path: path,
                 workspace: workspace,
                 verify_identity: false
               )

      assert {relative, expected} == {relative, received_hint()}
    end
  end

  # `Arbor.Actions` passes the workspace like this, with a label of its own.
  test "security regression: a label supplied with the workspace is checked",
       %{workspace: workspace} do
    for {relative, expected} <- [{"to_directory/secret", false}, {"src/file.txt", true}],
        claim <- [true, false] do
      supplied = %{risk_hints: %{workspace: workspace, in_workspace: claim}}
      path = Path.join(workspace, relative)

      assert {relative, claim, expected} ==
               {relative, claim, hint(path, nil, approval_context: supplied)}
    end
  end

  test "what is inside the workspace keeps its label",
       %{root: root, workspace: workspace} do
    for inside <- [
          "src/file.txt",
          "src",
          "",
          "not_created_yet.txt",
          "not/created/yet.txt",
          "src/../src/file.txt",
          "to_inside/file.txt"
        ] do
      assert {inside, true} == {inside, hint(Path.join(workspace, inside), workspace)}
    end

    assert hint("src/file.txt", workspace)
    assert hint("not_created_yet.txt", workspace)
    assert hint(Path.join(workspace, "src/file.txt"), Path.join(root, "workspace_alias"))
  end

  # The gateway's default workspace is spelled like this. The directory does not
  # exist, so nothing in the real home directory is touched.
  test "a workspace below ~ keeps its label" do
    name = "arbor_missing_workspace_#{System.unique_integer([:positive])}"

    assert hint("file.txt", "~/#{name}")
    assert hint("~/#{name}/file.txt", "~/#{name}")
    assert hint(Path.join([System.user_home!(), name, "file.txt"]), "~/#{name}")
    refute hint(Path.join(System.user_home!(), "file.txt"), "~/#{name}")
  end

  test "security regression: a path below ~ is not labelled inside another directory",
       %{workspace: workspace} do
    for path <- ["~", "~/secret", "~/../secret"] do
      assert {path, false} == {path, hint(path, workspace)}
    end
  end

  test "what is outside the workspace is labelled outside",
       %{workspace: workspace, outside: outside} do
    for path <- [
          Path.join(outside, "secret"),
          Path.join(workspace, "../outside/secret"),
          "../outside/secret",
          workspace <> "_sibling/file.txt"
        ] do
      assert {path, false} == {path, hint(path, workspace)}
    end
  end

  test "there is no label without a workspace", %{outside: outside} do
    assert hint(Path.join(outside, "secret"), nil) == nil
  end

  defp link(directory, name, target), do: File.ln_s!(target, Path.join(directory, name))

  defp hint(path, workspace, opts \\ []) do
    capability = %{id: "cap_workspace_hint", constraints: %{requires_approval: true}}

    assert {:ok, :pending_approval, "proposal_workspace_hint"} =
             Security.maybe_escalate(
               capability,
               "agent_hint",
               "arbor://fs/write/hint",
               [file_path: path, workspace: workspace] ++ opts
             )

    received_hint()
  end

  defp received_hint do
    assert_received {:proposal, %{context: context, metadata: metadata}}
    assert metadata[:risk_hints] == context[:risk_hints]
    context[:risk_hints][:in_workspace]
  end
end
