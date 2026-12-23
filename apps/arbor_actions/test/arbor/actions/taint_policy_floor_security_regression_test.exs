defmodule Arbor.Actions.TaintPolicyFloorSecurityRegressionTest do
  @moduledoc """
  Security regression: nothing enforced a `taint_policy` constraint on a
  capability, and a call could lower the configured taint policy.

  A capability granted with `taint_policy: :strict` ran under the configured
  default, and a caller's own `taint_policy` replaced that default even when it
  was laxer.
  """
  use ExUnit.Case, async: false

  alias Arbor.Contracts.Security.Taint
  alias Arbor.Security

  @moduletag :fast
  @moduletag :security

  setup do
    default = Application.fetch_env(:arbor_actions, :default_taint_policy)
    unique = System.unique_integer([:positive])
    workspace = Path.join(Path.expand(System.tmp_dir!()), "arbor_taint_floor_#{unique}")
    File.mkdir_p!(workspace)

    on_exit(fn ->
      File.rm_rf!(workspace)

      case default do
        {:ok, policy} -> Application.put_env(:arbor_actions, :default_taint_policy, policy)
        :error -> Application.delete_env(:arbor_actions, :default_taint_policy)
      end
    end)

    Application.put_env(:arbor_actions, :default_taint_policy, :permissive)
    %{principal: "agent_taint_floor_#{unique}", workspace: workspace}
  end

  # A caps file is JSON, so its policy arrives as a string.
  for policy <- [:strict, "strict"], uses <- [nil, 1] do
    test "security regression: #{inspect(policy)} on a capability with max_uses #{inspect(uses)} is enforced",
         ctx do
      grant(ctx, constraints: %{taint_policy: unquote(policy)}, max_uses: unquote(uses))

      assert write(ctx, %{taint_policy: :permissive}) == blocked()
      refute File.exists?(target(ctx))
    end
  end

  test "security regression: a call cannot lower the configured policy", ctx do
    Application.put_env(:arbor_actions, :default_taint_policy, :strict)
    grant(ctx)

    for policy <- [:permissive, :audit_only, nil, "permissive", :no_such_policy] do
      assert write(ctx, %{taint_policy: policy}) == blocked()
    end

    refute File.exists?(target(ctx))
  end

  test "a call can raise the policy", ctx do
    grant(ctx, constraints: %{taint_policy: :audit_only})

    assert write(ctx, %{taint_policy: :strict}) == blocked()
    refute File.exists?(target(ctx))
  end

  test "a policy on a capability for something else does not apply", ctx do
    grant(ctx)
    grant(%{ctx | workspace: ctx.workspace <> "_other"}, constraints: %{taint_policy: :strict})

    assert {:ok, _written} = write(ctx, %{})
    assert File.read!(target(ctx)) == "content"
  end

  defp grant(ctx, opts \\ []) do
    {:ok, capability} =
      Security.grant_fixture(
        [principal: ctx.principal, resource: "arbor://fs/write#{ctx.workspace}/**"] ++ opts
      )

    on_exit(fn -> Security.revoke_fixture(capability.id) end)
  end

  # `:derived` is what the permissive policy lets through and the strict one stops.
  defp write(ctx, context) do
    traversal_checked = Map.fetch!(Taint.sanitization_bits(), :path_traversal)

    Arbor.Actions.authorize_and_execute(
      ctx.principal,
      Arbor.Actions.File.Write,
      %{path: target(ctx), content: "content"},
      Map.merge(
        %{
          workspace: ctx.workspace,
          taint: %Taint{level: :derived, sanitizations: traversal_checked}
        },
        context
      )
    )
  end

  defp blocked, do: {:error, {:taint_blocked, :path, :derived, :control}}
  defp target(ctx), do: Path.join(ctx.workspace, "written.txt")
end
