defmodule Mix.Tasks.Arbor.Trust.GrantOwnerTest do
  @moduledoc """
  Runs the command against the real trust and security processes of this VM. The
  only stand-in is the transport: a local call instead of an RPC.
  """

  use ExUnit.Case, async: false

  @moduletag :fast

  alias Arbor.Contracts.Security.Identity
  alias Arbor.Security
  alias Arbor.Signals.TestSupport.Runtime, as: SignalsRuntime
  alias Arbor.Trust.TestSupport.Runtime
  alias Mix.Tasks.Arbor.Trust.GrantOwner

  @required "arbor://security/grant/**"

  setup do
    shell = Mix.shell()
    Mix.shell(Mix.Shell.Process)

    previous = Application.fetch_env(:arbor_capabilities, :uri_registry_enforcement)
    # As in dev and prod. The test config turns it off.
    Application.put_env(:arbor_capabilities, :uri_registry_enforcement, true)

    :ok = Security.TestBootstrap.start!()
    # The host's profile-sync transport subscribes through Security and Signals.
    :ok = SignalsRuntime.restore_runtime_fixture()
    :ok = Runtime.restore_runtime_fixture()
    revoke_right!()
    %{state: :dormant} = Runtime.restart_capability_grant_owner_fixture()

    tmp = Path.join(System.tmp_dir!(), "grant_owner_#{System.unique_integer([:positive])}")
    File.mkdir_p!(tmp)

    on_exit(fn ->
      Mix.shell(shell)
      File.rm_rf!(tmp)
      revoke_right!()

      case previous do
        {:ok, value} -> Application.put_env(:arbor_capabilities, :uri_registry_enforcement, value)
        :error -> Application.delete_env(:arbor_capabilities, :uri_registry_enforcement)
      end

      _ = Runtime.restart_capability_grant_owner_fixture()
    end)

    %{tmp: tmp}
  end

  test "a dormant owner says so, and an administrator's key file starts it", %{tmp: tmp} do
    key_file = operator!(tmp, ["arbor://**"])

    assert :ok = GrantOwner.execute(GrantOwner.parse!(["status"]), &remote/3)
    assert_received {:mix_shell, :info, ["state: dormant"]}
    assert_received {:mix_shell, :info, ["reason: {:grant_owner_capability_not_provisioned" <> _]}

    command = GrantOwner.parse!(["provision", "--key-file", key_file])
    assert :ok = GrantOwner.execute(command, &remote/3)
    assert_received {:mix_shell, :info, ["granted " <> @required]}
    assert_received {:mix_shell, :info, ["state: ready"]}

    %{state: :ready, principal_id: owner_id} = Arbor.Trust.capability_grant_owner_status()
    assert [%{delegation_depth: 0}] = rights(owner_id)

    # A second run finds a working owner and grants nothing more.
    assert :ok = GrantOwner.execute(command, recording_remote())
    assert [{:capability_grant_owner_status, []}] = calls()
    assert [_one] = rights(owner_id)
  end

  test "security regression: a key file without the right to grant changes nothing", %{tmp: tmp} do
    key_file = operator!(tmp, ["arbor://fs/read/**"])

    assert_raise Mix.Error, ~r/provisioning denied/, fn ->
      GrantOwner.execute({:provision, key_file}, &remote/3)
    end

    assert %{state: :dormant, principal_id: owner_id} =
             Arbor.Trust.capability_grant_owner_status()

    assert rights(owner_id) == []
  end

  test "security regression: the private key stays in this process", %{tmp: tmp} do
    key_file = operator!(tmp, ["arbor://**"])
    assert :ok = GrantOwner.execute({:provision, key_file}, recording_remote())

    assert [
             {:capability_grant_owner_status, []},
             {:submit_signed_capability_grant, [_capability, _proof]},
             {:restart_capability_grant_owner, []}
           ] = calls = calls()

    sent = :erlang.term_to_binary(calls)
    assert :nomatch = :binary.match(sent, Process.get(:operator_private_key))
    assert :nomatch = :binary.match(sent, key_file)
  end

  test "an owner that stays dormant after the grant is an error", %{tmp: tmp} do
    key_file = operator!(tmp, ["arbor://**"])

    remote = fn
      Arbor.Trust, :restart_capability_grant_owner, [] ->
        {:ok, %{state: :dormant, reason: :still_refused}}

      module, function, args ->
        remote(module, function, args)
    end

    assert_raise Mix.Error, ~r/still dormant: :still_refused/, fn ->
      GrantOwner.execute({:provision, key_file}, remote)
    end
  end

  test "anything but the two documented forms is refused before any call" do
    for args <- [
          [],
          ["provision"],
          ["provision", "--key-file", ""],
          ["status", "--key-file", "x"],
          ["status", "extra"],
          ["provision", "--key-file", "x", "--force"]
        ] do
      assert_raise Mix.Error, ~r/usage: mix arbor.trust.grant_owner/, fn ->
        GrantOwner.parse!(args)
      end
    end
  end

  defp remote(module, function, args), do: apply(module, function, args)

  defp recording_remote do
    test_pid = self()

    fn module, function, args ->
      send(test_pid, {:called, function, args})
      remote(module, function, args)
    end
  end

  defp calls do
    receive do
      {:called, function, args} -> [{function, args} | calls()]
    after
      0 -> []
    end
  end

  defp operator!(tmp, resources) do
    {:ok, identity} = Identity.generate(name: "grant-owner-operator")
    :ok = Security.register_identity_fixture(identity)
    on_exit(fn -> _ = Security.deregister_identity_fixture(identity.agent_id) end)

    for resource <- resources do
      {:ok, capability} =
        Security.grant_fixture(principal: identity.agent_id, resource: resource)

      on_exit(fn -> _ = Security.revoke_fixture(capability.id) end)
    end

    path = Path.join(tmp, "operator.key")

    {:ok, ^path} =
      Security.OperatorKeyFile.write(path, %{
        agent_id: identity.agent_id,
        private_key: identity.private_key
      })

    Process.put(:operator_private_key, identity.private_key)
    path
  end

  defp rights(owner_id) do
    {:ok, capabilities} = Security.list_capabilities(owner_id)
    Enum.filter(capabilities, &(&1.resource_uri == @required))
  end

  defp revoke_right! do
    case Arbor.Trust.capability_grant_owner_status() do
      %{principal_id: owner_id} when is_binary(owner_id) ->
        for capability <- rights(owner_id), do: Security.revoke_fixture(capability.id)
        :ok

      _status ->
        :ok
    end
  end
end
