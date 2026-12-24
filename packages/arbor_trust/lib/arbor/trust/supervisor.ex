defmodule Arbor.Trust.Supervisor do
  @moduledoc """
  Supervisor for the progressive trust system components.

  Manages the lifecycle of all trust-related processes:
  - Trust.Store - ETS-cached trust profile storage
  - Trust.Manager - Main trust coordination GenServer
  - Trust.EventHandler - PubSub event subscriber
  - Trust.CircuitBreaker - Anomaly detection
  - Trust.EventStore - Process-local event cache with optional append logging
  - Trust.CapabilitySync - Trust↔capability bridge

  ## Startup Order

  Components are started in dependency order:
  1. Store (no dependencies)
  2. EventStore (appends through a configured event-log provider when present)
  3. Manager (depends on Store)
  4. CircuitBreaker (depends on Manager)
  5. EventHandler (depends on Manager)
  6. CapabilitySync (depends on Manager)

  ## Configuration

  The supervisor accepts the following options:

  - `:enabled` - Enable/disable the trust system (default: true)
  - `:decay_enabled` - Enable trust decay (default: true)
  - `:circuit_breaker_enabled` - Enable circuit breaker (default: true)
  - `:event_handler_enabled` - Enable event handler (default: true)
  - `:capability_sync_enabled` - Enable capability sync (default: true)
  - `:event_store_enabled` - Enable Manager recording to EventStore (default: true;
    the cache process starts either way)

  ## Usage

      # Start with defaults
      {:ok, pid} = Trust.Supervisor.start_link()

      # Start with custom options
      {:ok, pid} = Trust.Supervisor.start_link(decay_enabled: false)
  """

  use Supervisor

  alias Arbor.Trust.{
    CapabilitySync,
    CapabilityGrantOwner,
    CircuitBreaker,
    ConfirmationTracker,
    EventHandler,
    EventStore,
    Manager,
    ProfileStore,
    Store
  }

  require Logger

  @doc """
  Start the trust supervisor.
  """
  @spec start_link(keyword()) :: Supervisor.on_start()
  def start_link(opts \\ []) do
    if Keyword.get(opts, :enabled, true) do
      with {:ok, _children} <- ProfileStore.child_specs() do
        Supervisor.start_link(__MODULE__, opts, name: __MODULE__)
      end
    else
      Supervisor.start_link(__MODULE__, opts, name: __MODULE__)
    end
  end

  @doc """
  Check if the trust system is running.
  """
  @spec running?() :: boolean()
  def running? do
    case Process.whereis(__MODULE__) do
      nil -> false
      _pid -> true
    end
  end

  @doc """
  Get the status of all trust components.
  """
  @spec status() :: %{
          supervisor: :stopped | {:running, pid()},
          store: :stopped | {:running, pid()},
          event_store: :stopped | {:running, pid()},
          manager: :stopped | {:running, pid()},
          event_handler: :stopped | {:running, pid()},
          circuit_breaker: :stopped | {:running, pid()},
          capability_sync: :stopped | {:running, pid()},
          capability_grant_owner: :stopped | {:running, pid()}
        }
  def status do
    %{
      supervisor: process_status(__MODULE__),
      store: process_status(Store),
      event_store: process_status(EventStore),
      manager: process_status(Manager),
      event_handler: process_status(EventHandler),
      circuit_breaker: process_status(CircuitBreaker),
      capability_sync: process_status(CapabilitySync),
      capability_grant_owner: process_status(CapabilityGrantOwner)
    }
  end

  @doc false
  @spec restart_capability_grant_owner() ::
          {:ok, CapabilityGrantOwner.status()} | {:error, term()}
  def restart_capability_grant_owner do
    with :ok <- Supervisor.terminate_child(__MODULE__, CapabilityGrantOwner),
         {:ok, _owner} <- Supervisor.restart_child(__MODULE__, CapabilityGrantOwner) do
      {:ok, CapabilityGrantOwner.status()}
    end
  catch
    :exit, _reason -> {:error, :trust_supervisor_unavailable}
  end

  @impl true
  def init(opts) do
    enabled = Keyword.get(opts, :enabled, true)

    if enabled do
      case ProfileStore.child_specs() do
        {:ok, profile_children} ->
          children = build_children(opts, profile_children)
          Logger.info("Starting Trust.Supervisor with #{length(children)} children")
          Supervisor.init(children, strategy: :one_for_one)

        {:error, reason} ->
          exit(reason)
      end
    else
      Logger.info("Trust system disabled, not starting children")
      Supervisor.init([], strategy: :one_for_one)
    end
  end

  # Private functions

  defp build_children(opts, profile_children) do
    decay_enabled = Keyword.get(opts, :decay_enabled, true)
    circuit_breaker_enabled = Keyword.get(opts, :circuit_breaker_enabled, true)
    event_handler_enabled = Keyword.get(opts, :event_handler_enabled, true)
    capability_sync_enabled = Keyword.get(opts, :capability_sync_enabled, true)
    event_store_enabled = Keyword.get(opts, :event_store_enabled, true)

    # Core components (always started)
    children =
      profile_children ++
        [
          {EventStore, []},
          {Manager,
           [
             circuit_breaker: circuit_breaker_enabled,
             decay: decay_enabled,
             event_store: event_store_enabled
           ]}
        ]

    # Confirmation tracker (confirm-then-automate)
    children = children ++ [{ConfirmationTracker, []}, {CapabilityGrantOwner, []}]

    # Optional components
    children =
      if circuit_breaker_enabled do
        children ++ [{CircuitBreaker, []}]
      else
        children
      end

    children =
      if event_handler_enabled do
        children ++ [{EventHandler, [enabled: true]}]
      else
        children
      end

    children =
      if capability_sync_enabled do
        children ++ [{CapabilitySync, [enabled: true]}]
      else
        children
      end

    children
  end

  defp process_status(name) do
    case Process.whereis(name) do
      nil -> :stopped
      pid -> {:running, pid}
    end
  end
end
