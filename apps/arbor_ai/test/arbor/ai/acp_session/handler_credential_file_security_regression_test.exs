defmodule Arbor.AI.AcpSession.HandlerCredentialFileSecurityRegressionTest do
  @moduledoc """
  Security regression: the file callbacks of an ACP session must not give an
  external coding agent a credential file from the home directory.

  The handler asks `Arbor.Security.FileGuard`, which ran no reflexes, so a grant
  for the home directory was enough to read or write `~/.aws/credentials`.
  """

  use ExUnit.Case, async: false

  @moduletag :fast

  alias Arbor.AI.AcpSession.Handler
  alias Arbor.Security

  setup_all do
    {:ok, _} = Application.ensure_all_started(:arbor_capabilities)
    :ok = Security.TestBootstrap.start!()
  end

  setup do
    previous_home = System.get_env("HOME")
    previous_guard = Application.get_env(:arbor_ai, :file_guard_module)
    previous_policy = Application.get_env(:arbor_ai, :trust_policy_module)
    previous_reflexes = Application.get_env(:arbor_capabilities, :reflex_checking_enabled)
    unique = System.unique_integer([:positive])
    home = Path.join(System.tmp_dir!(), "acp_credentials_#{unique}")
    agent_id = "agent_acp_credentials_#{unique}"

    on_exit(fn ->
      restore_env(:arbor_capabilities, :reflex_checking_enabled, previous_reflexes)
      restore_env(:arbor_ai, :file_guard_module, previous_guard)
      restore_env(:arbor_ai, :trust_policy_module, previous_policy)
      if previous_home, do: System.put_env("HOME", previous_home), else: System.delete_env("HOME")
      File.rm_rf!(home)
    end)

    Application.put_env(:arbor_capabilities, :reflex_checking_enabled, true)
    Application.delete_env(:arbor_ai, :file_guard_module)
    Application.put_env(:arbor_ai, :trust_policy_module, Arbor.AI.TestSupport.AutoTrustPolicy)
    System.put_env("HOME", home)

    File.mkdir_p!(Path.join(home, ".aws"))

    for name <- [".aws/credentials", "notes.txt"],
        do: File.write!(Path.join(home, name), "before")

    File.ln_s!(Path.join(home, ".aws/credentials"), Path.join(home, "link.txt"))

    for operation <- [:read, :write] do
      {:ok, capability} =
        Security.grant_fixture(
          principal: agent_id,
          resource: "arbor://fs/#{operation}#{home}/**"
        )

      on_exit(fn -> Security.revoke_fixture(capability.id) end)
    end

    {:ok, agent_id: agent_id, home: home}
  end

  test "security regression: a grant for the home directory does not reach a credential file",
       %{agent_id: agent_id, home: home} do
    {:ok, state} = Handler.init(agent_id: agent_id)
    notes = Path.join(home, "notes.txt")

    for operation <- [:read, :write] do
      assert :ok = Handler.authorize_file(agent_id, notes, operation)
    end

    assert {:ok, "before", ^state} = Handler.handle_file_read("s1", notes, %{}, state)

    for name <- [".aws/credentials", "link.txt"], path = Path.join(home, name) do
      for operation <- [:read, :write] do
        assert {:error, {:reflex_blocked, "aws_credentials", _message}} =
                 Handler.authorize_file(agent_id, path, operation)
      end

      assert {:error, "access denied: " <> _, ^state} =
               Handler.handle_file_read("s1", path, %{}, state)

      assert {:error, "access denied: " <> _, ^state} =
               Handler.handle_file_write("s1", path, "after", %{}, state)
    end

    assert File.read!(Path.join(home, ".aws/credentials")) == "before"
  end

  defp restore_env(app, key, nil), do: Application.delete_env(app, key)
  defp restore_env(app, key, value), do: Application.put_env(app, key, value)
end
