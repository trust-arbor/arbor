defmodule Arbor.Memory.TestSupport.PrivateSupervisedChild do
  @moduledoc false

  import ExUnit.Assertions
  import ExUnit.Callbacks, only: [on_exit: 1, start_supervised!: 1]

  @children [
    Arbor.Memory.IntentStore,
    Arbor.Memory.Provenance,
    Arbor.Memory.Proposal.Store,
    Arbor.Memory.Thinking,
    Arbor.Memory.GoalStore
  ]

  # Keep a crash test's restart budget separate from the Memory test suite's
  # shared application supervisor. ExUnit stops the private supervisor before
  # the on_exit callback restores the original application child.
  def transfer!(module) do
    assert module in @children
    app_supervisor = Process.whereis(Arbor.Memory.Supervisor)
    assert is_pid(app_supervisor)
    assert is_pid(owned_child!(app_supervisor, module))

    assert {:ok,
            %{id: ^module, type: :worker, start: {^module, :start_link, [_opts]}} =
              original_spec} = :supervisor.get_childspec(app_supervisor, module)

    private_supervisor =
      start_supervised!(%{
        id: {__MODULE__, module},
        start: {Supervisor, :start_link, [[], [strategy: :one_for_one]]},
        type: :supervisor
      })

    on_exit(fn ->
      refute Process.alive?(private_supervisor)

      case Supervisor.restart_child(app_supervisor, module) do
        {:ok, restored} -> assert owned_child!(app_supervisor, module) == restored
        {:error, :running} -> assert is_pid(owned_child!(app_supervisor, module))
      end
    end)

    assert :ok = Supervisor.terminate_child(app_supervisor, module)
    assert {^module, :undefined, :worker, _modules} = child!(app_supervisor, module)
    assert Process.whereis(module) == nil

    assert {:ok, isolated_owner} = Supervisor.start_child(private_supervisor, original_spec)
    assert owned_child!(private_supervisor, module) == isolated_owner

    app_supervisor
  end

  defp owned_child!(supervisor, module) do
    assert {^module, pid, :worker, _modules} = child!(supervisor, module)
    assert is_pid(pid) and Process.alive?(pid)
    assert Process.whereis(module) == pid
    pid
  end

  defp child!(supervisor, module) do
    Enum.find(Supervisor.which_children(supervisor), fn {id, _, _, _} -> id == module end)
  end
end
