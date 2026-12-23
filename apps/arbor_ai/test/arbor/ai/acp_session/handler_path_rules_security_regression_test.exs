defmodule Arbor.AI.AcpSession.HandlerPathRulesSecurityRegressionTest do
  @moduledoc """
  Security regression: the file callbacks of an ACP session gave an external coding
  agent a file that the trust profile of its owner blocks.

  The handler asked `Arbor.Security.FileGuard`, which knows the grants of the agent
  but not the rules of its profile. For a tool of the same agent, the handler does
  ask the trust policy.
  """
  use ExUnit.Case, async: false

  alias Arbor.AI.AcpSession.Handler

  @moduletag :fast
  @moduletag :security_regression

  defmodule Guard do
    def authorize(_agent_id, path, _operation), do: {:ok, path}
  end

  defmodule FrozenPolicy do
    def confirmation_mode("agent_path_rules", _uri), do: :gated
    def frozen?("agent_path_rules", "arbor://fs/" <> path), do: path =~ "/open/"
  end

  defmodule Policy do
    def confirmation_mode("agent_path_rules", "arbor://fs/" <> path) do
      cond do
        path =~ "/secrets/" -> :deny
        path =~ "/unclear/" -> :unexpected
        path =~ "/asked/" -> :gated
        true -> :auto
      end
    end
  end

  setup do
    put_env(:file_guard_module, Guard)
    put_env(:trust_policy_module, Policy)

    dir = Path.join(System.tmp_dir!(), "acp_path_rules_#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf!(dir) end)

    for name <- ["open", "asked", "secrets", "unclear"] do
      File.mkdir_p!(Path.join(dir, name))
      File.write!(Path.join([dir, name, "note.txt"]), "before")
    end

    {:ok, state} = Handler.init(agent_id: "agent_path_rules", workspace_root: dir)
    %{dir: dir, state: state}
  end

  test "security regression: a file that a rule blocks is neither read nor written", ctx do
    for name <- ["secrets", "unclear"], path = Path.join([ctx.dir, name, "note.txt"]) do
      assert {:error, "access denied: " <> _, _state} = read(ctx, path)
      assert {:error, "access denied: " <> _, _state} = write(ctx, path)
      assert File.read!(path) == "before"
    end
  end

  test "security regression: no file is opened while the trust policy is not available", ctx do
    put_env(:trust_policy_module, __MODULE__)
    path = Path.join(ctx.dir, "open/note.txt")

    assert {:error, "access denied: " <> _, _state} = read(ctx, path)
    assert {:error, "access denied: " <> _, _state} = write(ctx, path)
    assert File.read!(path) == "before"
  end

  # Nobody can be asked about a single file request, so a freeze refuses it.
  test "security regression: no file is opened for an agent whose trust is frozen", ctx do
    put_env(:trust_policy_module, FrozenPolicy)
    frozen = Path.join(ctx.dir, "open/note.txt")

    assert {:error, "access denied: " <> reason, _state} = read(ctx, frozen)
    assert reason =~ "trust_frozen"
    assert {:error, "access denied: " <> _, _state} = write(ctx, frozen)
    assert File.read!(frozen) == "before"

    assert {:ok, "before", _state} = read(ctx, Path.join(ctx.dir, "asked/note.txt"))
  end

  # Nobody can be asked about a single file request, so the grant decides.
  test "a rule that asks leaves the file to the grant", ctx do
    for name <- ["open", "asked"], path = Path.join([ctx.dir, name, "note.txt"]) do
      assert {:ok, "before", _state} = read(ctx, path)
      assert {:ok, _state} = write(ctx, path)
      assert File.read!(path) == "after"
    end
  end

  defp read(ctx, path), do: Handler.handle_file_read("s1", path, %{}, ctx.state)
  defp write(ctx, path), do: Handler.handle_file_write("s1", path, "after", %{}, ctx.state)

  defp put_env(key, value) do
    previous = Application.fetch_env(:arbor_ai, key)
    Application.put_env(:arbor_ai, key, value)

    on_exit(fn ->
      case previous do
        {:ok, old} -> Application.put_env(:arbor_ai, key, old)
        :error -> Application.delete_env(:arbor_ai, key)
      end
    end)
  end
end
