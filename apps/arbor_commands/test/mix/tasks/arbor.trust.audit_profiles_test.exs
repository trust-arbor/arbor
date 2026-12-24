defmodule Mix.Tasks.Arbor.Trust.AuditProfilesTest do
  use ExUnit.Case, async: false

  alias Arbor.Signals.TestSupport.Runtime, as: SignalsRuntime
  alias Arbor.Trust
  alias Mix.Tasks.Arbor.Trust.AuditProfiles

  @moduletag :fast
  @moduletag :security_regression

  setup do
    shell = Mix.shell()
    log_level = Logger.level()
    Mix.shell(Mix.Shell.Process)

    on_exit(fn ->
      Mix.shell(shell)
      # `--local` changes the log level of the whole VM.
      Logger.configure(level: log_level)
    end)

    # The host's profile-sync transport subscribes through Security and Signals.
    :ok = Arbor.Security.TestBootstrap.start!()
    :ok = SignalsRuntime.restore_runtime_fixture()
    unless Process.whereis(Trust.Store), do: start_supervised!({Trust.Store, []})

    agent_id = "audit_profiles_task_#{System.unique_integer([:positive])}"
    {:ok, _} = Trust.ensure_trust_profile(agent_id, baseline: :allow, rules: %{})
    on_exit(fn -> if Process.whereis(Trust.Store), do: Trust.delete_trust_profile(agent_id) end)

    {:ok, agent_id: agent_id}
  end

  # The typo used to migrate every legacy profile to :ask and exit 0.
  test "security regression: a mistyped --baseline is refused with a non-zero exit",
       %{agent_id: agent_id} do
    assert catch_exit(AuditProfiles.run(["--local", "--migrate", "--baseline", "blokc"])) ==
             {:shutdown, 1}

    assert_received {:mix_shell, :error, ["Trust profile audit failed: :invalid_baseline"]}
    refute_received {:mix_shell, :info, _output}
    assert {:ok, %{baseline: :allow}} = Trust.Store.get_profile(agent_id)
  end

  test "a documented --baseline migrates the same profile", %{agent_id: agent_id} do
    # A finding about another profile makes the task exit with 1 after the migration.
    # In a run of the whole suite there are such profiles, so this test brings one.
    left = "audit_profiles_left_#{System.unique_integer([:positive])}"
    rules = %{"arbor://code/read" => :auto}
    {:ok, _} = Trust.ensure_trust_profile(left, baseline: :ask, rules: rules)
    on_exit(fn -> if Process.whereis(Trust.Store), do: Trust.delete_trust_profile(left) end)

    assert catch_exit(AuditProfiles.run(["--local", "--migrate", "--baseline", "block"])) ==
             {:shutdown, 1}

    refute_received {:mix_shell, :error, _message}
    assert {:ok, %{baseline: :block}} = Trust.Store.get_profile(agent_id)
  end
end
