defmodule Arbor.Signals.TestSupport.Runtime do
  @moduledoc false

  # Cross-application test tooling that drives private Signals children.
  use Boundary,
    top_level?: true,
    check: [in: false, out: false],
    exports: []

  alias Arbor.Signals.{Bus, Config, Relay, Signal}

  if Application.compile_env(:arbor_signals, :expose_test_fixtures, false) do
    @runtime_fixture_children [
      {Arbor.Signals.Store, []},
      {Arbor.Signals.TopicKeys, []},
      {Arbor.Signals.Channels, []},
      {Arbor.Signals.SubscriptionRegistry, []},
      {Arbor.Signals.TelemetryBridge, []},
      {Arbor.Signals.Bus, []},
      {Arbor.Signals.Relay, []}
    ]

    @doc false
    def build_signal_fixture(category, type, data, opts \\ []),
      do: Signal.new(category, type, data, opts)

    @doc false
    def receive_relay_batch_fixture(signals, from_node),
      do: Relay.receive_batch_fixture(signals, from_node)

    @doc false
    def list_subscriptions_fixture, do: Bus.list_subscriptions()

    @doc false
    def bus_pid_fixture do
      with supervisor when is_pid(supervisor) <- Process.whereis(Arbor.Signals.Supervisor),
           {:ok, bus} <- runtime_fixture_child_pid(supervisor, Bus) do
        bus
      else
        _unavailable_or_unowned -> nil
      end
    catch
      :exit, _reason -> nil
    end

    @doc false
    def restart_bus_fixture do
      supervisor = Process.whereis(Arbor.Signals.Supervisor)

      with true <- is_pid(supervisor),
           {:ok, old_bus} <- runtime_fixture_child_pid(supervisor, Bus),
           :ok <- Supervisor.terminate_child(supervisor, Bus),
           restart_result <- Supervisor.restart_child(supervisor, Bus),
           {:ok, new_bus} <- normalize_fixture_restart(restart_result),
           {:ok, ^new_bus} <- runtime_fixture_child_pid(supervisor, Bus) do
        {:ok, old_bus, new_bus}
      else
        false -> {:error, :signals_bus_unavailable}
        {:error, reason} -> {:error, reason}
      end
    catch
      :exit, _reason -> {:error, :signals_bus_unavailable}
    end

    @doc false
    def restore_runtime_fixture do
      with {:ok, _apps} <- ensure_runtime_fixture_owner(),
           supervisor when is_pid(supervisor) <- Process.whereis(Arbor.Signals.Supervisor),
           :ok <- restore_runtime_fixture_children(supervisor, @runtime_fixture_children),
           :ok <- await_relay_registration(System.monotonic_time(:millisecond) + 5_000),
           ^supervisor <- Process.whereis(Arbor.Signals.Supervisor) do
        :ok
      else
        nil -> {:error, :signals_supervisor_unavailable}
        supervisor when is_pid(supervisor) -> {:error, :signals_supervisor_replaced}
        {:error, reason} -> {:error, reason}
      end
    catch
      :exit, _reason -> {:error, :signals_supervisor_unavailable}
    end

    # A restarted bus does not know the relay. The relay registers again by itself some
    # milliseconds later, and until then a batch from another node reaches no subscriber.
    defp await_relay_registration(deadline) do
      relay = Process.whereis(Relay)

      cond do
        is_pid(relay) and Bus.registered_relay_pid() == relay ->
          :ok

        System.monotonic_time(:millisecond) >= deadline ->
          {:error, {Relay, :not_registered_with_bus}}

        true ->
          Process.sleep(5)
          await_relay_registration(deadline)
      end
    end

    defp ensure_runtime_fixture_owner do
      case Config.supervision_root() do
        {:application, application}
        when is_atom(application) and application not in [nil, true, false] ->
          Application.ensure_all_started(application)

        _invalid ->
          {:error, :invalid_signals_supervision_root}
      end
    end

    defp restore_runtime_fixture_children(_supervisor, []), do: :ok

    defp restore_runtime_fixture_children(supervisor, [{module, _opts} = child | rest]) do
      with :ok <- start_runtime_fixture_child(supervisor, module, child),
           :ok <- verify_runtime_fixture_child(supervisor, module) do
        restore_runtime_fixture_children(supervisor, rest)
      end
    end

    defp start_runtime_fixture_child(supervisor, module, child) do
      case Supervisor.start_child(supervisor, child) do
        {:ok, _pid} ->
          :ok

        {:error, {:already_started, _pid}} ->
          :ok

        {:error, :already_present} ->
          case Supervisor.restart_child(supervisor, module) do
            {:ok, _pid} -> :ok
            {:ok, _pid, _info} -> :ok
            {:error, :running} -> :ok
            {:error, reason} -> {:error, {module, reason}}
          end

        {:error, reason} ->
          {:error, {module, reason}}
      end
    end

    defp verify_runtime_fixture_child(supervisor, module) do
      case runtime_fixture_child_pid(supervisor, module) do
        {:ok, _pid} -> :ok
        {:error, reason} -> {:error, {module, reason}}
      end
    end

    defp runtime_fixture_child_pid(supervisor, module) do
      child_pid =
        Enum.find_value(Supervisor.which_children(supervisor), fn
          {^module, pid, :worker, _modules} when is_pid(pid) -> pid
          _other -> nil
        end)

      case {child_pid, Process.whereis(module)} do
        {pid, pid} when is_pid(pid) ->
          if Process.alive?(pid), do: {:ok, pid}, else: {:error, :not_alive}

        {nil, registered} when is_pid(registered) ->
          {:error, :foreign_registered_name}

        {_owned, _registered} ->
          {:error, :ownership_mismatch}
      end
    end

    defp normalize_fixture_restart({:ok, pid}) when is_pid(pid), do: {:ok, pid}
    defp normalize_fixture_restart({:ok, pid, _info}) when is_pid(pid), do: {:ok, pid}
    defp normalize_fixture_restart({:error, reason}), do: {:error, reason}

    @doc false
    # Test config leaves Arbor.Signals.Supervisor empty. A bus started under
    # the ExUnit supervisor is registered, but publication only accepts the
    # application-supervised child. Start the real local tree there.
    @spec ensure_supervised_local_runtime!() :: :ok
    def ensure_supervised_local_runtime! do
      supervisor = Process.whereis(Arbor.Signals.Supervisor)

      unless is_pid(supervisor) and Process.alive?(supervisor) do
        raise "Arbor.Signals.Supervisor is not running"
      end

      Enum.each(@runtime_fixture_children, fn {module, _opts} = child ->
        case Supervisor.start_child(supervisor, child) do
          {:ok, _pid} ->
            :ok

          {:ok, _pid, _info} ->
            :ok

          {:error, {:already_started, pid}} ->
            unless supervised_child?(supervisor, module, pid) do
              raise "#{inspect(module)} is registered outside Arbor.Signals.Supervisor"
            end

          {:error, :already_present} ->
            :ok = Supervisor.delete_child(supervisor, module)
            {:ok, _pid} = Supervisor.start_child(supervisor, child)

          {:error, reason} ->
            raise "failed to start #{inspect(module)}: #{inspect(reason)}"
        end
      end)

      true = Arbor.Signals.healthy?()
      :ok
    end

    defp supervised_child?(supervisor, child_id, pid) do
      Enum.any?(Supervisor.which_children(supervisor), fn
        {^child_id, ^pid, _type, _modules} -> true
        _other -> false
      end)
    end
  end
end
