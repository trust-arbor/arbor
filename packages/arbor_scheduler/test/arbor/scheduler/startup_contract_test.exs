defmodule Arbor.Scheduler.StartupContractTest do
  use ExUnit.Case, async: false

  alias Arbor.Scheduler.Test.VM

  @moduletag :fast
  @moduletag timeout: 90_000
  @config_source Path.expand("../../../lib/arbor/scheduler/config.ex", __DIR__)

  @tag :startup_preflight
  test "missing or incomplete execution providers fail before own resources in both profiles" do
    VM.run!("""
    defmodule RunOnly do
      def run_file_as(_, _, _, _), do: raise("must not dispatch")
    end
    defmodule ClassifyOnly do
      def classify_run_result(_), do: raise("must not classify")
    end
    for full? <- [false, true], provider <- [nil, :missing_fixture_provider, %{}, RunOnly, ClassifyOnly] do
      Application.put_env(:arbor_scheduler, :start_children, full?)
      Application.put_env(:arbor_scheduler, :orchestrator_module, provider)
      assert {:error, {:invalid_scheduler_execution_provider, :orchestrator_module}} ==
               Arbor.Scheduler.Application.start(:normal, [])
      for name <- [Arbor.Scheduler.ApplicationSupervisor, Arbor.Scheduler.Supervisor,
                   Arbor.Scheduler.RunLease.JournalOwner, Arbor.Scheduler.Identity] do
        assert Process.whereis(name) == nil
      end
      assert :ets.whereis(Arbor.Scheduler.RunLease.StateOwner) == :undefined
    end
    """)
  end

  @tag :startup_preflight
  test "missing and malformed compiled host data fail before own resources in both profiles" do
    VM.run!("""
    Code.compiler_options(ignore_module_conflict: true)
    for full? <- [false, true], spec <- [nil, %{}, %{identity: %{name: "incomplete"}}] do
      Application.put_env(:arbor_scheduler, :host_spec, spec)
      Code.compile_file(#{inspect(@config_source)})
      Application.put_env(:arbor_scheduler, :start_children, full?)
      assert {:error, {:invalid_scheduler_host_spec, _, _}} =
               Arbor.Scheduler.Application.start(:normal, [])
      assert Process.whereis(Arbor.Scheduler.ApplicationSupervisor) == nil
      assert Process.whereis(Arbor.Scheduler.RunLease.JournalOwner) == nil
      assert :ets.whereis(Arbor.Scheduler.RunLease.StateOwner) == :undefined
    end
    """)
  end

  test "compiled policy and sealed startup profile survive late configuration and owner restart" do
    VM.run!("""
    {:ok, _} = Application.ensure_all_started(:arbor_scheduler, :temporary)
    assert {:ok, owner} = Arbor.Scheduler.validate_running()
    assert GenServer.call(owner, :scheduler_startup_contract_v1) == {:error, :unauthorized}
    {:ok, original} = Arbor.Custody.authenticated_call(owner, :scheduler_startup_contract_v1)
    assert original.profile == :passive

    # Runtime writes cannot replace the literal captured by the compiler.
    Application.put_env(:arbor_scheduler, :host_spec, nil)
    assert {:ok, ^owner} = Arbor.Scheduler.validate_running()

    # Ordinary callback-state fields are not the sealed compatibility record.
    :sys.replace_state(owner, &Map.put(&1, :startup_descriptor, %{version: 999}))
    assert {:ok, ^owner} = Arbor.Scheduler.validate_running()
    assert {:ok, ^original} = Arbor.Custody.authenticated_call(owner, :scheduler_startup_contract_v1)

    Application.put_env(:arbor_scheduler, :start_children, true)
    assert {:error, :scheduler_runtime_contract_mismatch} = Arbor.Scheduler.validate_running()
    monitor = Process.monitor(owner)
    Process.exit(owner, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^owner, :killed}, 5_000
    replacement = Enum.reduce_while(1..500, nil, fn _, _ ->
      case Process.whereis(Arbor.Scheduler.RunLease.JournalOwner) do
        pid when is_pid(pid) and pid != owner -> {:halt, pid}
        _ -> Process.sleep(10); {:cont, nil}
      end
    end)
    assert is_pid(replacement)
    assert {:ok, ^original} = Arbor.Custody.authenticated_call(replacement, :scheduler_startup_contract_v1)
    assert Supervisor.which_children(Arbor.Scheduler.Supervisor) == []
    Application.put_env(:arbor_scheduler, :start_children, false)
    assert {:ok, ^replacement} = Arbor.Scheduler.validate_running()
    """)
  end

  test "loaded code drift fails the public reuse check without dispatch or repinning" do
    VM.run!("""
    {:ok, _} = Application.ensure_all_started(:arbor_scheduler, :temporary)
    assert {:ok, owner} = Arbor.Scheduler.validate_running()
    Code.compiler_options(ignore_module_conflict: true)
    Code.compile_string("defmodule Arbor.Scheduler.Cores.RoutineCore do\n def changed, do: :fixture\nend")
    assert {:error, :scheduler_runtime_contract_unavailable} = Arbor.Scheduler.validate_running()
    assert Process.whereis(Arbor.Scheduler.RunLease.JournalOwner) == owner
    assert Supervisor.which_children(Arbor.Scheduler.Supervisor) == []
    """)
  end
end
