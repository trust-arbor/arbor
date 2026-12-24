defmodule Arbor.Signals do
  @moduledoc """
  Core signal infrastructure for the Arbor platform.

  Arbor.Signals provides the foundational primitives for emitting, storing,
  and subscribing to signals. Other libraries (arbor_shell, arbor_security,
  arbor_core) build domain-specific APIs on top of this core.

  ## Quick Start

      # Emit a signal
      :ok = Arbor.Signals.emit(:activity, :agent_started, %{agent_id: "agent_001"})

      # Subscribe to signals
      {:ok, sub_id} = Arbor.Signals.subscribe("activity.*", fn signal ->
        IO.inspect(signal, label: "Activity")
        :ok
      end)

      # Query recent signals
      {:ok, signals} = Arbor.Signals.recent(limit: 10, category: :activity)

  ## Subscription Patterns

  - `"activity.*"` - All signals with category :activity
  - `"*.agent_started"` - All signals with type :agent_started
  - `"activity.agent_started"` - Specific category and type
  - `"*"` - All signals

  ## Architecture

  Signals flow through:
  1. **Emission** - `emit/3,4` creates and dispatches signals
  2. **Storage** - In-memory buffer with TTL and size limits
  3. **Bus** - Pub/sub delivery to subscribers
  4. **Telemetry** - Integration with Erlang telemetry

  ## Building On Top

  Other libraries should create their own domain-specific helpers:

      # In arbor_shell
      def emit_command_executed(cmd, result, opts \\\\ []) do
        Arbor.Signals.emit(:shell, :command_executed, %{
          command: cmd,
          result: result
        }, opts)
      end
  """

  if Mix.env() == :test do
    use Boundary,
      top_level?: true,
      deps: [Arbor.Contracts, Jason, Logger, {Mix, :compile}, TypedStruct],
      exports: [
        Adapters.CapabilityAuthorizer,
        Application,
        Bus,
        Channels,
        Config,
        Contracts.Authorization,
        Contracts.AuthorizationContext,
        Contracts.Crypto,
        Contracts.DurableSink,
        Contracts.IdentityKeys,
        Relay,
        Store,
        Taint,
        TopicKeys
      ]
  else
    use Boundary,
      top_level?: true,
      deps: [Arbor.Contracts, Jason, Logger, {Mix, :compile}, TypedStruct],
      exports: [
        Adapters.CapabilityAuthorizer,
        Application,
        Bus,
        Channels,
        Contracts.Authorization,
        Contracts.AuthorizationContext,
        Contracts.Crypto,
        Contracts.DurableSink,
        Contracts.IdentityKeys,
        Taint
      ]
  end

  @behaviour Arbor.Signals.Contracts.API

  require Logger

  alias Arbor.Signals.{
    Bus,
    Config,
    DurableSink,
    Relay,
    Signal,
    Store,
    Taint,
    Telemetry,
    TopicKeys
  }

  @warning_interval_ms 60_000

  @doc """
  Return the enforced trust model for cluster signal transport.

  Every node that possesses the Erlang distribution cookie is a cluster root.
  Signal origin fields are attribution, not proof of a less-privileged peer.
  """
  @spec cluster_trust_boundary() :: :distribution_cookie_root
  def cluster_trust_boundary, do: Config.cluster_trust_boundary()

  @doc "Return the currently configured topics that require authorization."
  @spec restricted_topics() :: [atom()]
  def restricted_topics, do: Config.restricted_topics()

  @doc "Whether the configured host starts Signals runtime children."
  @spec start_children?() :: boolean() | nil
  def start_children?, do: Config.start_children?()

  @doc "The raw durable sink configuration; a valid host supplies a module or nil."
  @spec durable_sink_module() :: term()
  def durable_sink_module, do: Config.durable_sink_module()

  @doc "The raw configuration of the sink for restricted categories; a module or nil."
  @spec restricted_sink_module() :: term()
  def restricted_sink_module, do: Config.restricted_sink_module()

  @doc "The configured subscription authorizer module."
  @spec authorizer() :: module()
  def authorizer, do: Config.authorizer()

  @doc "Whether the configured cross-node relay is enabled."
  @spec relay_enabled?() :: boolean() | nil
  def relay_enabled?, do: Config.relay_enabled?()

  # ===========================================================================
  # Public API
  # ===========================================================================

  @doc """
  Emit a signal with the given category, type, and data.

  ## Options

  - `:source` - Identifier of the signal source
  - `:cause_id` - ID of the signal that caused this one
  - `:correlation_id` - ID for correlating related signals
  - `:metadata` - Additional metadata map
  - `:async` - When false, wait until the signal is stored before returning
    (default: true). Subscriber delivery remains bus-scheduled.

  ## Examples

      :ok = Arbor.Signals.emit(:activity, :agent_started, %{agent_id: "agent_001"})
  """
  @impl true
  @spec emit(atom(), atom(), map(), keyword()) :: :ok | {:error, term()}
  def emit(category, type, data \\ %{}, opts \\ []) do
    signal = Signal.new(category, type, data, opts)
    # Set emitter_pid and origin_node server-side so they can't be spoofed
    signal = %{signal | emitter_pid: self(), origin_node: node()}
    emit_preconstructed_signal(signal, Keyword.get(opts, :async, true))
  end

  @doc """
  Emit a durable signal — real-time bus plus the configured durable sink.

  Use this for events that must survive restarts and be queryable later:
  LLM call traces, worker lifecycle, security audit events.

  Same API as `emit/4` but additionally dispatches the original data to
  the configured durable sink. Dispatch waits for the sink callback; a
  ready sink's `:ok` means persist was observed, not fire-and-forget.
  Best-effort at this layer: this function still returns `:ok` after a
  sink persist failure so the bus emit is not rolled back. Standalone
  and test default is no sink.

  ## Restricted categories

  Events of a restricted category never reach that sink. They go to the
  `Arbor.Signals.Contracts.RestrictedSink` of the host, which protects them
  before they are stored, and here the answer is about the store:

  - `:ok` - the event is stored, whatever the bus said
  - `{:error, :persist_failed}` - the bus may have it, the store does not
  - `{:error, :restricted_durable_encryption_unavailable}` - the host has no
    such sink

  An operation that must not happen without its record passes `required: true`,
  so that the sink waits for a busy store, and goes on only after `:ok`.

  Lineage options are forwarded as Signals-shaped primitives:
  `:correlation_id`, `:agent_id`, `:metadata`, and `:cause_id`. Absent
  optional values stay nil — no empty sentinels. The sink stamps a
  system-owned `source_node` after dropping any caller atom/string
  `source_node` keys so JSON admission cannot emit duplicate names;
  system value wins.
  """
  @spec durable_emit(atom(), atom(), map(), keyword()) ::
          :ok
          | {:error, :persist_failed | :restricted_durable_encryption_unavailable | term()}
  def durable_emit(category, type, data, opts \\ []) do
    if category in Config.restricted_topics() do
      # Stored first: the record is what counts, and the bus can refuse a signal.
      # The signal is not marked permanent. Topic keys are process-local and
      # cannot make a restart-safe checkpoint.
      stored = DurableSink.dispatch_restricted(category, type, data, opts)
      emitted = emit(category, type, data, opts)

      case stored do
        {:error, :restricted_durable_encryption_unavailable} ->
          with :ok <- emitted, do: stored

        result ->
          result
      end
    else
      case emit(category, type, Map.put(data, :permanent, true), opts) do
        :ok ->
          stream_id = Keyword.get(opts, :stream_id, "#{category}_events")
          DurableSink.dispatch(stream_id, type, data, opts)
          :ok

        error ->
          error
      end
    end
  end

  @doc """
  Emit a signal with taint metadata attached.

  This is like `emit/4` but automatically adds taint tracking metadata to the signal.
  Use this when emitting signals that carry data with known provenance.

  ## Options

  All options from `emit/4` are supported, plus:
  - `:taint_source` - Identifier of the taint source (e.g., "external_api", "llm_output")
  - `:taint_chain` - List of signal IDs in the taint propagation chain

  ## Examples

      :ok = Arbor.Signals.emit_tainted(:activity, :data_received, %{content: "..."},
        :untrusted,
        taint_source: "external_api"
      )
  """
  @spec emit_tainted(atom(), atom(), map(), Taint.level(), keyword()) :: :ok | {:error, term()}
  def emit_tainted(category, type, data, taint_level, opts \\ []) do
    taint_source = Keyword.get(opts, :taint_source)
    taint_chain = Keyword.get(opts, :taint_chain, [])
    taint_meta = Taint.to_metadata(taint_level, taint_source, taint_chain)

    merged_opts =
      Keyword.update(opts, :metadata, taint_meta, fn existing ->
        Taint.merge_metadata(existing, taint_meta)
      end)

    emit(category, type, data, merged_opts)
  end

  @doc "Emit a pre-constructed signal."
  @impl true
  @spec emit_signal(Signal.t()) :: :ok | {:error, term()}
  def emit_signal(%Signal{} = signal), do: emit_preconstructed_signal(signal, true)

  @doc """
  Subscribe to signals matching a pattern.

  ## Patterns

  - `"activity.*"` - All activity signals
  - `"*.agent_started"` - Agent started from any category
  - `"*"` - All signals
  """
  @impl true
  @spec subscribe(String.t(), (Signal.t() -> :ok | {:error, term()}), keyword()) ::
          {:ok, String.t()} | {:error, term()}
  def subscribe(pattern, handler, opts \\ []),
    do: Bus.subscribe(pattern, handler, opts)

  @doc false
  @spec subscribe_security_sync(atom(), atom()) ::
          {:ok, String.t(), pid(), reference()} | {:error, :unauthorized}
  def subscribe_security_sync(role, event),
    do: Bus.subscribe_security_sync(role, event)

  @doc false
  @spec security_sync_transport_configured?() :: boolean()
  def security_sync_transport_configured?, do: Config.security_sync_transport_configured?()

  @doc false
  @spec security_sync_role_configured?(atom()) :: boolean()
  def security_sync_role_configured?(role), do: Config.security_sync_role_configured?(role)

  @doc """
  Whether remote-origin security-sync mutations may be applied.

  False until an authenticated cluster transport exists. A configured
  `security_sync_subscribers` map is not authenticated transport.
  """
  @spec authenticated_security_sync_transport?() :: boolean()
  def authenticated_security_sync_transport?,
    do: Config.authenticated_security_sync_transport?()

  @doc """
  Whether a remote-origin security mutation of `type` may be applied.

  Authority-reducing mutations (revocation, suspension, deregistration) are
  always admitted; authority-granting ones require an authenticated sync
  transport. See `Arbor.Signals.Config.admit_remote_security_mutation?/1`.
  """
  @spec admit_remote_security_mutation?(atom()) :: boolean()
  def admit_remote_security_mutation?(type),
    do: Config.admit_remote_security_mutation?(type)

  @doc "Unsubscribe from signals."
  @impl true
  @spec unsubscribe(String.t()) :: :ok | {:error, :not_found}
  def unsubscribe(subscription_id), do: Bus.unsubscribe(subscription_id)

  @doc "Get a signal by ID."
  @impl true
  @spec get_signal(String.t()) :: {:ok, Signal.t()} | {:error, :not_found}
  def get_signal(signal_id), do: Store.get(signal_id)

  @doc "Query signals with filters."
  @impl true
  @spec query(keyword()) :: {:ok, [Signal.t()]} | {:error, term()}
  def query(filters \\ []), do: Store.query(filters)

  @doc "Get recent signals."
  @impl true
  @spec recent(keyword()) :: {:ok, [Signal.t()]} | {:error, term()}
  def recent(opts \\ []), do: Store.recent(opts)

  @doc """
  Attach a logging handler for selected telemetry event paths.

  Each event path is a list of atoms. The handler logs each event and its
  duration when present. Pass `:id` to name the handler; otherwise the shared
  Signals logger id is used. Reattaching the same id replaces the old handler.
  Call `detach/1` with the returned id to remove it.
  """
  @spec attach_logger([[atom()]], keyword()) :: {:ok, binary()}
  def attach_logger(events, opts \\ []), do: Telemetry.attach_logger(events, opts)

  @doc """
  Attach a handler that re-emits selected telemetry events as signals.

  Each event path is a list of atoms. Options are `:id` (handler id),
  `:category` (signal category, default `:telemetry`), `:durable` (use durable
  emission, default `false`), and `:sample` (fraction from 0.0 through 1.0,
  default 1.0). Event metadata can override `:signal_category`,
  `:signal_type`, `:signal_data`, `:signal_opts`, and `:signal_durable`.
  Reattaching the same id replaces the old handler. Call `detach/1` with the
  returned id to remove it.
  """
  @spec attach_bridge([[atom()]], keyword()) :: {:ok, binary()}
  def attach_bridge(events, opts \\ []), do: Telemetry.attach_bridge(events, opts)

  @doc "Detach a telemetry logging or signal bridge handler by id."
  @spec detach(binary()) :: :ok
  def detach(id), do: Telemetry.detach(id)

  @doc """
  Delete retained `:memory` signal content for exactly one agent id.

  Success confirms deletion from the live store and any configured checkpoint.
  Post-dispatch uncertainty returns `{:error, {:delete_indeterminate, agent_id}}`.
  """
  @impl true
  @spec delete_memory_agent_content(String.t(), keyword()) ::
          Arbor.Signals.Contracts.API.retained_memory_signal_delete_result()
  def delete_memory_agent_content(agent_id, opts \\ []),
    do: Store.delete_memory_agent_content(agent_id, opts)

  @doc """
  Read-only check that retained `:memory` signal content for one agent is absent.

  `{:ok, true}` confirms absence from the live store and any configured checkpoint.
  Post-dispatch uncertainty returns `{:error, {:absence_indeterminate, agent_id}}`.
  """
  @impl true
  @spec memory_agent_content_absent?(String.t(), keyword()) ::
          Arbor.Signals.Contracts.API.retained_memory_signal_absence_result()
  def memory_agent_content_absent?(agent_id, opts \\ []),
    do: Store.memory_agent_content_absent?(agent_id, opts)

  defp emit_preconstructed_signal(%Signal{} = signal, async?) do
    # Event identity and attribution are owned by this boundary. A caller may
    # preserve lineage and metadata, but cannot inject an old/future timestamp,
    # collide with an existing ID, or impersonate another process/node.
    signal = restamp_local_signal(signal)

    if healthy?() do
      # Encrypt restricted-topic signals BEFORE storing to prevent
      # plaintext sensitive data in the Store. Bus.publish will skip
      # re-encryption if already encrypted (__encrypted__: true marker).
      protected = protect_restricted_signal(signal)

      case Bus.publish_canonical(protected) do
        {:ok, canonical} ->
          store_signal(canonical, async?)

          :telemetry.execute(
            [:arbor, :signals, :emitted],
            %{count: 1},
            %{category: canonical.category, type: canonical.type}
          )

          :ok

        {:error, _reason} = error ->
          error
      end
    else
      {:error, :signal_system_not_ready}
    end
  end

  defp store_signal(signal, false), do: Store.put_sync(signal)
  defp store_signal(signal, _async), do: Store.put(signal)

  # Encrypt signal data for restricted topics before storage.
  # This prevents plaintext sensitive payloads from sitting in the Store.
  defp protect_restricted_signal(%Signal{category: category, data: data} = signal) do
    restricted_topics = Config.restricted_topics()

    if category in restricted_topics and data != %{} and not already_encrypted?(data) and
         not portable_security_sync_signal?(signal) do
      try do
        with {:ok, json} <- Jason.encode(data),
             {:ok, encrypted} <- TopicKeys.encrypt(category, json) do
          %{signal | data: %{__encrypted__: true, payload: encrypted}}
        else
          {:error, _reason} ->
            # If encryption fails, redact data rather than store plaintext
            redact(signal, :encryption_failed)
        end
      catch
        :exit, _ ->
          # TopicKeys process not running — redact rather than crash
          redact(signal, :encryption_unavailable)
      end
    else
      signal
    end
  end

  # Subscribers get a signal without content. Say so, or nobody finds out. While the
  # encryption fails it fails for every signal, so once a minute has to be enough.
  defp redact(%Signal{} = signal, reason) do
    if warning_due?({__MODULE__, :redacted, signal.category, reason}) do
      Logger.warning(
        "[Signals] content of #{signal.category}.#{signal.type} left out of the signal: " <>
          "#{reason}. More #{signal.category} signals like this are logged at most once a minute."
      )
    end

    %{signal | data: %{__redacted__: true, reason: reason}}
  end

  # The atomic lets one of several emitters log.
  defp warning_due?(key) do
    clock = warning_clock(key)
    now = System.monotonic_time(:millisecond)
    last = :atomics.get(clock, 1)

    (last == 0 or now - last >= @warning_interval_ms) and
      :atomics.compare_exchange(clock, 1, last, now) == :ok
  end

  defp warning_clock(key) do
    with nil <- :persistent_term.get(key, nil) do
      clock = :atomics.new(1, [])
      :persistent_term.put(key, clock)
      clock
    end
  end

  defp already_encrypted?(%{__encrypted__: true}), do: true
  defp already_encrypted?(_), do: false

  # TopicKeys are deliberately node-local. Encrypting the monotonic security
  # mutations that must cross the cluster makes them undecryptable on every
  # peer and silently defeats revocation. These events carry identifiers and
  # state transitions rather than secrets; cluster admission remains enforced
  # by Relay and the security consumers. Authority-adding events stay encrypted
  # and are rejected remotely while authenticated sync transport is absent.
  defp portable_security_sync_signal?(%Signal{category: category, type: type}) do
    Config.portable_security_sync_event?(category, type)
  end

  defp restamp_local_signal(%Signal{} = signal) do
    Signal.new(signal.category, signal.type, signal.data,
      source: signal.source,
      cause_id: signal.cause_id,
      correlation_id: signal.correlation_id,
      metadata: signal.metadata,
      scope: signal.scope
    )
    |> Map.put(:emitter_pid, self())
    |> Map.put(:origin_node, node())
  end

  # System API

  @doc """
  Start the signals system.

  Normally started automatically by the application supervisor.
  """
  @impl true
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    Arbor.Signals.Application.start(:normal, opts)
  end

  @doc """
  Check if the signals system is healthy.
  """
  @impl true
  @spec healthy?() :: boolean()
  def healthy? do
    Process.whereis(Store) != nil and bus_running?()
  end

  @doc "Return whether the signal bus process is registered, independently of the store."
  @impl true
  @spec bus_running?() :: boolean()
  def bus_running?, do: Process.whereis(Bus) != nil

  @doc """
  Get system statistics.

  Returns combined stats from store and bus.
  """
  @spec stats() :: map()
  def stats do
    store_stats = Store.stats()
    bus_stats = Bus.stats()

    relay_stats = Relay.stats()

    %{
      store: store_stats,
      bus: bus_stats,
      relay: relay_stats,
      healthy: healthy?()
    }
  end

  @doc """
  Return the signal bus statistics without querying the store or relay.

  The snapshot includes publication and delivery counters and the current
  active subscription count.
  """
  @spec bus_stats() :: map()
  def bus_stats, do: Bus.stats()

  # ============================================================================
  # Interrupt Protocol
  # ============================================================================

  @doc """
  Signal an interrupt to a target.

  Bodies check for interrupts periodically during long-running operations.

  ## Options

  - `:replacement_intent_id` — ID of new intent that should take over
  - `:allow_resume` — Whether interrupted work can resume (default: false)
  """
  @impl true
  @spec interrupt(String.t(), atom(), keyword()) :: :ok
  def interrupt(target_id, reason, opts \\ []) do
    Store.interrupt(target_id, reason, opts)
  end

  @doc """
  Check if a target has been interrupted.

  Returns the interrupt data map if interrupted, `false` otherwise.
  """
  @impl true
  @spec interrupted?(String.t()) :: map() | false
  def interrupted?(target_id) do
    Store.interrupted?(target_id)
  end

  @doc """
  Clear an interrupt for a target, allowing normal operation to resume.
  """
  @impl true
  @spec clear_interrupt(String.t()) :: :ok
  def clear_interrupt(target_id) do
    Store.clear_interrupt(target_id)
  end
end
