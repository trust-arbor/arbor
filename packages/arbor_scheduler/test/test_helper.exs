# Run only after the package's :test fixture Execution module has been compiled.
ExUnit.start(exclude: [:isolated_repo])

{:ok, _} = Application.ensure_all_started(:arbor_capabilities)
:ok = Arbor.Security.TestBootstrap.start!()
{:ok, _} = Application.ensure_all_started(:arbor_trust)
:ok = Arbor.Trust.TestSupport.Runtime.restore_runtime_fixture()

scheduler_mutation_token = make_ref()
Application.put_env(:arbor_scheduler, :test_scheduler_mutation_token, scheduler_mutation_token)

case Supervisor.start_child(
       Arbor.Scheduler.Supervisor,
       {Arbor.Scheduler.RunLeaseSupervisor, scheduler_mutation_token: scheduler_mutation_token}
     ) do
  {:ok, _pid} -> :ok
  {:error, {:already_started, _pid}} -> :ok
  {:error, reason} -> raise "run lease fixture failed: #{inspect(reason)}"
end

# Deliberately no Arbor.Signals.TestSupport.Runtime call. Capabilities standalone
# runtime + distributed_signals:false and Trust nil ports supply this topology.
