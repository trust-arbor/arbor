defmodule Arbor.Trust.TestSupport.Runtime do
  @moduledoc false

  # Cross-application test tooling that restores private Trust children.
  use Boundary,
    top_level?: true,
    check: [in: false, out: false],
    exports: []

  alias Arbor.Trust.CapabilityGrantOwner

  @type runtime_fixture_error ::
          {:application_start_failed, term()}
          | :application_supervisor_unavailable
          | {:child_start_failed, module(), term()}
          | {:child_ownership_mismatch, module()}

  @doc false
  @spec restore_runtime_fixture() :: :ok | {:error, runtime_fixture_error()}
  def restore_runtime_fixture do
    with {:ok, _started} <- ensure_runtime_fixture_application(),
         {:ok, application_supervisor} <- runtime_fixture_application_supervisor(),
         {:ok, trust_supervisor} <-
           ensure_runtime_fixture_child(
             application_supervisor,
             {Arbor.Trust.Supervisor, enabled: false},
             Arbor.Trust.Supervisor
           ),
         {:ok, _store} <-
           ensure_runtime_fixture_child(
             trust_supervisor,
             {Arbor.Trust.Store, []},
             Arbor.Trust.Store
           ),
         {:ok, _manager} <-
           ensure_runtime_fixture_child(
             trust_supervisor,
             {Arbor.Trust.Manager, circuit_breaker: false, decay: false, event_store: false},
             Arbor.Trust.Manager
           ),
         {:ok, _grant_owner} <-
           ensure_runtime_fixture_child(
             trust_supervisor,
             {Arbor.Trust.CapabilityGrantOwner, []},
             Arbor.Trust.CapabilityGrantOwner
           ) do
      :ok
    end
  end

  @doc false
  @spec restart_capability_grant_owner_fixture() ::
          CapabilityGrantOwner.status() | {:error, term()}
  def restart_capability_grant_owner_fixture do
    case Process.whereis(Arbor.Trust.Supervisor) do
      supervisor when is_pid(supervisor) ->
        with :ok <- Supervisor.terminate_child(supervisor, CapabilityGrantOwner),
             {:ok, _pid} <- Supervisor.restart_child(supervisor, CapabilityGrantOwner) do
          Arbor.Trust.capability_grant_owner_status()
        end

      _ ->
        {:error, :trust_supervisor_unavailable}
    end
  end

  defp ensure_runtime_fixture_application do
    case Application.ensure_all_started(:arbor_trust) do
      {:ok, started} -> {:ok, started}
      {:error, reason} -> {:error, {:application_start_failed, reason}}
    end
  end

  defp runtime_fixture_application_supervisor do
    case Process.whereis(Arbor.Trust.ApplicationSupervisor) do
      supervisor when is_pid(supervisor) -> {:ok, supervisor}
      nil -> {:error, :application_supervisor_unavailable}
    end
  end

  defp ensure_runtime_fixture_child(supervisor, child, child_id) do
    spec = Supervisor.child_spec(child, id: child_id)

    result =
      case Supervisor.start_child(supervisor, spec) do
        {:error, :already_present} -> Supervisor.restart_child(supervisor, child_id)
        other -> other
      end

    case result do
      {:ok, _pid} -> verify_runtime_fixture_child(supervisor, child_id)
      {:ok, _pid, _info} -> verify_runtime_fixture_child(supervisor, child_id)
      {:error, {:already_started, _pid}} -> verify_runtime_fixture_child(supervisor, child_id)
      {:error, :running} -> verify_runtime_fixture_child(supervisor, child_id)
      {:error, reason} -> {:error, {:child_start_failed, child_id, reason}}
    end
  catch
    :exit, reason -> {:error, {:child_start_failed, child_id, reason}}
  end

  defp verify_runtime_fixture_child(supervisor, child_id) do
    owned_pid =
      Enum.find_value(Supervisor.which_children(supervisor), fn
        {^child_id, pid, _type, _modules} when is_pid(pid) -> pid
        _other -> nil
      end)

    case {owned_pid, Process.whereis(child_id)} do
      {pid, pid} when is_pid(pid) ->
        if Process.alive?(pid),
          do: {:ok, pid},
          else: {:error, {:child_ownership_mismatch, child_id}}

      _other ->
        {:error, {:child_ownership_mismatch, child_id}}
    end
  catch
    :exit, _reason -> {:error, {:child_ownership_mismatch, child_id}}
  end
end
