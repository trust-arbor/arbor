defmodule Arbor.RepoGuards.TrustGrantOwnerPublicStatusTest do
  use ExUnit.Case, async: false

  @moduletag :fast

  # The command reaches the running server through one function, so what it uses
  # shows in the calls and not in its imports.
  test "operator provisioning takes its capability URI from public Trust status" do
    task = Mix.Tasks.Arbor.Trust.GrantOwner
    test_pid = self()

    remote = fn module, function, args ->
      send(test_pid, {:called, module, function, args})

      %{
        state: :ready,
        principal_id: "agent_owner",
        required_capability: "arbor://from/public/status",
        reason: nil
      }
    end

    shell = Mix.shell()
    Mix.shell(Mix.Shell.Process)
    on_exit(fn -> Mix.shell(shell) end)

    assert :ok = task.execute(:status, remote)
    assert_received {:called, Arbor.Trust, :capability_grant_owner_status, []}
    assert_received {:mix_shell, :info, ["required_capability: arbor://from/public/status"]}

    beam_path = :code.which(task)
    assert is_list(beam_path)
    assert {:ok, {^task, [imports: imports]}} = :beam_lib.chunks(beam_path, [:imports])

    refute Enum.any?(imports, fn {module, _function, _arity} ->
             module == Arbor.Trust.CapabilityGrantOwner
           end)
  end
end
