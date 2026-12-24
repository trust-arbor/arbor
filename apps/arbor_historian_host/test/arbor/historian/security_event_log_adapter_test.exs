defmodule Arbor.Historian.Adapters.SecurityEventLogTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Arbor.Historian.Adapters.SecurityEventLog
  alias Arbor.Historian.StreamIds
  alias Arbor.Persistence.Event
  alias Arbor.Persistence.EventLog.Client, as: EventLogClient
  alias Arbor.Persistence.EventLog.ETS
  alias Arbor.Security
  alias Arbor.Security.Audit

  @moduletag :fast

  # ETS that reports restart durability, as the database does.
  defmodule Durable do
    def durability_class(_opts), do: :node_restart
    defdelegate append(stream, events, opts), to: ETS
    defdelegate read_stream(stream, opts), to: ETS
    defdelegate read_stream_range(stream, opts), to: ETS
  end

  defmodule SpyBackend do
    def durability_class(_opts), do: :node_restart

    def read_stream_range(stream, opts) do
      send(Agent.get(Keyword.fetch!(opts, :repo), & &1), {:read, stream, opts})
      {:ok, []}
    end
  end

  for {name, body} <- [
        ErrorReadBackend: quote(do: {:error, %{secret: "backend payload"}}),
        RaisingReadBackend: quote(do: raise("backend payload")),
        ExitingReadBackend: quote(do: exit(:backend_payload)),
        MalformedReadBackend: quote(do: {:ok, %{secret: "backend payload"}})
      ] do
    defmodule Module.concat(__MODULE__, name) do
      def durability_class(_opts), do: :node_restart
      def read_stream_range(_stream, _opts), do: unquote(body)
    end
  end

  setup do
    suffix = System.unique_integer([:positive])
    # credo:disable-for-lines:2 Credo.Check.Security.UnsafeAtomConversion
    durable = :"security_event_log_durable_#{suffix}"
    hot = :"security_event_log_hot_#{suffix}"
    start_supervised!({ETS, name: durable}, id: durable)
    start_supervised!({ETS, name: hot, mode: :projection}, id: hot)

    key = Path.join(System.tmp_dir!(), "security_event_log_#{suffix}.key")
    File.write!(key, :crypto.strong_rand_bytes(32))
    on_exit(fn -> File.rm(key) end)

    put_env(:arbor_capabilities, :master_key_path, key)
    put_env(:arbor_capabilities, :event_log_adapter, SecurityEventLog)
    configure_target(:durable_event_log_target, durable, Durable)
    configure_target(:hot_event_log_target, hot, ETS)

    %{durable: durable, hot: hot, suffix: suffix}
  end

  test "security regression: an event is stored sealed and read back", ctx do
    assert :ok =
             SecurityEventLog.persist_security_event(:authorization_granted, %{
               principal_id: "agent_001",
               resource_uri: "arbor://fs/read/docs"
             })

    assert {:ok, [event]} = SecurityEventLog.read_security_events([])
    assert event.type == "authorization_granted"

    assert event.data == %{
             "principal_id" => "agent_001",
             "resource_uri" => "arbor://fs/read/docs"
           }

    assert %DateTime{} = event.timestamp
    assert event.metadata["node"] == to_string(node())

    stream = StreamIds.for_security_events(:checks, DateTime.to_date(event.timestamp))
    assert {:ok, [stored]} = EventLogClient.read_stream(ctx.durable, ETS, stream)
    assert stored.id == event.id
    refute inspect(stored, limit: :infinity) =~ "agent_001"

    # Neither the former stream nor the copy in memory has it.
    for {name, stream} <- [{ctx.durable, "security:events"}, {ctx.hot, stream}],
        do: assert({:ok, []} = EventLogClient.read_stream(name, ETS, stream))
  end

  test "security regression: Audit finds an event by type and by person", ctx do
    assert :ok =
             Security.record_orchestration_task_dispatched(
               "human_1",
               "task_123",
               "agent_1",
               task_preview: "write a patch",
               metadata: %{ticket: "A-1"},
               trace_id: "trace_abc"
             )

    for n <- 1..3,
        do:
          :ok =
            SecurityEventLog.persist_security_event(:authorization_denied, %{
              principal_id: "agent_2",
              n: n
            })

    assert :ok = stop_supervised(ctx.hot)

    assert {:ok, [event]} = Audit.get_by_type(:orchestration_task_dispatched)
    assert event.data["actor_id"] == "human_1"
    assert event.data["task_id"] == "task_123"
    assert event.data["agent_id"] == "agent_1"
    assert event.data["task_preview"] == "write a patch"
    assert event.data["metadata"] == %{"ticket" => "A-1"}
    assert event.data["trace_id"] == "trace_abc"

    assert {:ok, [^event]} = Audit.get_for_principal("agent_1")
    assert {:ok, denied} = Audit.get_for_principal("agent_2")
    assert Enum.map(denied, & &1.data["n"]) == [1, 2, 3]
    assert {:ok, recent} = Audit.get_recent(2)
    assert Enum.map(recent, & &1.data["n"]) == [2, 3]
  end

  test "security regression: without a durable log nothing counts as stored", ctx do
    # credo:disable-for-next-line Credo.Check.Security.UnsafeAtomConversion
    writable_hot = :"security_event_log_writable_hot_#{ctx.suffix}"
    start_supervised!({ETS, name: writable_hot}, id: writable_hot)
    configure_target(:hot_event_log_target, writable_hot, ETS)

    event = %{principal_id: "agent_phantom"}

    capture_log(fn ->
      # A log in memory, a copy, and one that has stopped.
      configure_target(:durable_event_log_target, writable_hot, ETS)
      assert {:error, :persist_failed} = persist(event)
      configure_target(:durable_event_log_target, ctx.hot, ETS)
      assert {:error, :persist_failed} = persist(event)
      assert {:error, :event_log_unavailable} = SecurityEventLog.read_security_events([])
      configure_target(:durable_event_log_target, ctx.durable, Durable)
      assert :ok = stop_supervised(ctx.durable)
      assert {:error, :persist_failed} = persist(event)
    end)

    for class <- [:changes, :checks] do
      stream = StreamIds.for_security_events(class, Date.utc_today())
      assert {:ok, []} = EventLogClient.read_stream(writable_hot, ETS, stream)
    end
  end

  test "security regression: the caller cannot choose another store", ctx do
    # credo:disable-for-next-line Credo.Check.Security.UnsafeAtomConversion
    repo = :"security_event_log_spy_#{ctx.suffix}"
    owner = self()
    {:ok, _pid} = Agent.start_link(fn -> owner end, name: repo)

    put_env(:arbor_historian, :durable_event_log_target, %{
      name: ctx.durable,
      backend: SpyBackend,
      opts: [repo: repo]
    })

    assert {:ok, []} =
             SecurityEventLog.read_security_events(
               type: :authorization_denied,
               repo: :caller_repo,
               name: :caller_name,
               backend: __MODULE__.ErrorReadBackend,
               opts: [repo: :caller_nested_repo]
             )

    assert_receive {:read, "security:sealed:checks:" <> _day, read_opts}
    assert read_opts[:name] == ctx.durable
    assert read_opts[:repo] == repo
    refute Keyword.has_key?(read_opts, :backend)
    refute Keyword.has_key?(read_opts, :opts)
  end

  test "security regression: a failed read says nothing about the store", ctx do
    for backend <- [
          :ErrorReadBackend,
          :RaisingReadBackend,
          :ExitingReadBackend,
          :MalformedReadBackend
        ] do
      configure_target(
        :durable_event_log_target,
        ctx.durable,
        Module.concat(__MODULE__, backend)
      )

      assert {:error, :event_log_unavailable} = SecurityEventLog.read_security_events([])
    end

    put_env(:arbor_historian, :durable_event_log_target, %{invalid: true})
    assert {:error, :event_log_unavailable} = SecurityEventLog.read_security_events([])
  end

  test "invalid inputs fail closed" do
    assert {:error, :invalid_event} = SecurityEventLog.persist_security_event("type", %{})
    assert {:error, :invalid_event} = SecurityEventLog.persist_security_event(:type, [])
    assert {:error, :event_log_unavailable} = SecurityEventLog.read_security_events(%{})
  end

  test "the adapter knows only the Historian facade" do
    assert {:ok, {SecurityEventLog, [imports: imports]}} =
             SecurityEventLog
             |> :code.which()
             |> :beam_lib.chunks([:imports])

    assert {Arbor.Historian, :read_security_events, 1} in imports
    assert {Arbor.Historian, :persist_security_event, 3} in imports

    refute Enum.any?(imports, fn {module, _name, _arity} ->
             module in [Arbor.Historian.Config, Arbor.Persistence.EventLog.Client]
           end)
  end

  defp persist(data), do: SecurityEventLog.persist_security_event(:authorization_granted, data)

  defp configure_target(key, name, backend),
    do: put_env(:arbor_historian, key, %{name: name, backend: backend, opts: []})

  defp put_env(app, key, value) do
    previous = Application.fetch_env(app, key)
    Application.put_env(app, key, value)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(app, key, value)
        :error -> Application.delete_env(app, key)
      end
    end)
  end
end
