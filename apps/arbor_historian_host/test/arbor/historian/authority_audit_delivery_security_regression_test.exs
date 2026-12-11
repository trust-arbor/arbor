defmodule Arbor.Historian.AuthorityAuditDeliverySecurityRegressionTest do
  use Arbor.Persistence.DatabaseCase, async: false

  @moduletag :database
  @moduletag :integration
  @moduletag security: :regression

  alias Arbor.Common.SafePath
  alias Arbor.Historian
  alias Arbor.Historian.AuthorityAuditTestHelpers
  alias Arbor.Persistence.EventLog.Client, as: EventLogClient
  alias Arbor.Persistence.Event
  alias Arbor.Persistence.EventLog.Ecto, as: EctoEventLog
  alias Arbor.Persistence.EventLog.ETS
  alias Arbor.Security
  alias Arbor.Security.AuditJournalOwner
  alias Arbor.Security.AuthorityAuditDelivery
  alias Arbor.Security.AuthorityStore
  alias Arbor.Security.CapabilityStore

  defmodule LostAckBackend do
    @moduledoc false
    alias Arbor.Persistence.EventLog.Ecto, as: EctoEventLog
    def durability_class(opts), do: EctoEventLog.durability_class(opts)
    def read_stream(stream, opts), do: EctoEventLog.read_stream(stream, opts)

    def append(stream, events, opts) do
      {:ok, _} = EctoEventLog.append(stream, events, opts)
      {:error, :lost_ack}
    end
  end

  defmodule JournalOutageBackend do
    @moduledoc false
    alias Arbor.Security.AuditJournalOwner
    alias Arbor.Security.Store.JSONFile
    defdelegate put(key, value, opts), to: JSONFile
    defdelegate get(key, opts), to: JSONFile
    defdelegate delete(key, opts), to: JSONFile
    defdelegate list(opts), to: JSONFile
    defdelegate bounded_list(limit, opts), to: JSONFile
    defdelegate durability_class(opts), to: JSONFile
    defdelegate authoritative_entry(key, opts), to: JSONFile
    defdelegate compare_and_swap(key, expected, value, opts), to: JSONFile
    defdelegate compare_and_delete(key, expected, opts), to: JSONFile

    def compare_and_create(key, expected, value, opts) do
      result = JSONFile.compare_and_create(key, expected, value, opts)

      if match?({:ok, _}, result) do
        :ok = AuditJournalOwner.__test_inject__(AuditJournalOwner, :write_error, :after_store_ack)
      end

      result
    end
  end

  setup ctx do
    AuthorityAuditTestHelpers.isolate_legacy_events!()
    :ok = AuthorityAuditTestHelpers.prepare_manual_puller!()
    :ok = Security.TestBootstrap.start!(audit_consumer: false)
    root = Path.join(System.tmp_dir!(), "historian-audit-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    {:ok, root} = SafePath.resolve_real(root)
    File.chmod!(root, 0o700)
    original = Process.whereis(AuditJournalOwner)
    original_store = if ctx[:journal_restart], do: Process.whereis(:arbor_security_capabilities)
    old_target = Application.fetch_env(:arbor_historian, :durable_event_log_target)
    principal = "agent_delivery_#{System.unique_integer([:positive])}"

    # Register cleanup before the first swap, including failed setup paths.
    # Restore the original journal before restarting CapabilityStore against
    # its original authority store; keep that dependency order in one callback.
    on_exit(fn ->
      if pid = Process.whereis(Arbor.Historian.AuthorityAuditPuller), do: GenServer.stop(pid)
      {:ok, caps} = Security.list_capabilities(principal)
      Enum.each(caps, &Security.revoke_fixture(&1.id))
      :ok = AuditJournalOwner.clear_test_fixture()
      pid = Process.whereis(AuditJournalOwner)
      if is_pid(pid) and pid != original, do: GenServer.stop(pid)
      unless Process.whereis(AuditJournalOwner), do: Process.register(original, AuditJournalOwner)
      restore_authority_store(original_store)

      case old_target do
        {:ok, value} -> Application.put_env(:arbor_historian, :durable_event_log_target, value)
        :error -> Application.delete_env(:arbor_historian, :durable_event_log_target)
      end

      File.rm_rf!(root)
    end)

    true = Process.unregister(AuditJournalOwner)
    {:ok, journal} = AuditJournalOwner.start_link(mode: :durable, root: root)
    Process.unlink(journal)
    :ok = AuditJournalOwner.install_test_fixture(journal)
    install_journal_outage_store(ctx, root)
    Application.put_env(:arbor_historian, :durable_event_log_target, target(EctoEventLog))

    {:ok, cap} =
      Security.grant_fixture(principal: principal, resource: "arbor://memory/read/delivery")

    {:ok, [pending]} = Arbor.Security.AuthorityAuditStatus.pending_operations()
    %{id: pending["operation_id"], cap: cap, journal: journal, root: root}
  end

  test "security regression: real SQL content acknowledgement drains a public grant exactly once",
       ctx do
    start_puller!()
    assert {:ok, %{delivered: 1, pending: 0}} = apply(Historian, :flush_authority_audit, [])
    assert {:ok, []} = Arbor.Security.AuthorityAuditStatus.pending_operations()
    assert {:ok, status} = Arbor.Security.AuthorityAuditStatus.journal_status()
    assert status["capacity"]["retained_operation_count"] == 1
    assert {:ok, [event]} = read(ctx.id)
    assert event.id == ctx.id
    assert event.data["intent"]["audit"]["data"]["capability_id"] == ctx.cap.id
    assert event.data["effect"] == "applied"
    assert event.event_number == 1

    assert EventLogClient.canonical_event_fingerprint(event.stream_id, event) ==
             event.operation_fingerprint

    assert {:ok, %{delivered: 0, pending: 0}} = apply(Historian, :flush_authority_audit, [])
    assert {:ok, [^event]} = read(ctx.id)
  end

  test "security regression: lost append ACK is reconciled from actual SQL content without a duplicate",
       ctx do
    Application.put_env(:arbor_historian, :durable_event_log_target, target(LostAckBackend))
    start_puller!()
    assert {:ok, %{delivered: 1, pending: 0}} = apply(Historian, :flush_authority_audit, [])
    assert {:ok, [_event]} = read(ctx.id)
    assert {:ok, []} = Arbor.Security.AuthorityAuditStatus.pending_operations()
  end

  @tag journal_restart: true
  test "security regression: journal-only restart recovers a known disk effect and delivers once while CapabilityStore stays alive",
       ctx do
    capabilities = Process.whereis(CapabilityStore)

    assert {:ok, %{audit: :degraded, effect: :applied}} =
             apply(Arbor.Security.AuthorityAuditStatus, :mutation_status, [])

    assert {:ok, [%{"status" => "prepared"}]} =
             Arbor.Security.AuthorityAuditStatus.pending_operations()

    assert {:ok, []} = read(ctx.id)
    GenServer.stop(ctx.journal)
    {:ok, journal} = AuditJournalOwner.start_link(mode: :durable, root: ctx.root)
    Process.unlink(journal)
    :ok = AuditJournalOwner.install_test_fixture(journal)

    assert {:ok, [%{"status" => "prepared"}]} =
             Arbor.Security.AuthorityAuditStatus.pending_operations()

    start_puller!()
    assert {:ok, %{delivered: 1, pending: 0}} = apply(Historian, :flush_authority_audit, [])
    assert Process.whereis(CapabilityStore) == capabilities
    assert Process.alive?(capabilities)
    assert {:ok, [%{id: id}]} = Security.list_capabilities(ctx.cap.principal_id)
    assert id == ctx.cap.id
    assert {:ok, []} = Arbor.Security.AuthorityAuditStatus.pending_operations()
    assert {:ok, [event]} = read(ctx.id)
    assert event.id == ctx.id
    assert event.data["intent"]["audit"]["data"]["capability_id"] == ctx.cap.id
    assert {:ok, %{delivered: 0, pending: 0}} = apply(Historian, :flush_authority_audit, [])
    assert {:ok, [^event]} = read(ctx.id)

    assert {:error, :unauthorized_audit_consumer} =
             apply(AuthorityAuditDelivery, :reconcile, [])
  end

  test "security regression: conflicting SQL payload never acknowledges the journal", ctx do
    stream = stream(ctx.id)
    bad = Event.new(stream, "capability_granted", %{"wrong" => "body"}, id: ctx.id)

    assert {:ok, [_]} =
             EventLogClient.append(:historian_durable_event_log, EctoEventLog, stream, bad,
               repo: Repo
             )

    start_puller!()
    assert {:ok, %{delivered: 0, pending: 1}} = apply(Historian, :flush_authority_audit, [])

    assert {:ok, [%{"operation_id" => id, "status" => "effect_applied"}]} =
             Arbor.Security.AuthorityAuditStatus.pending_operations()

    assert id == ctx.id
    assert {:ok, [%{data: %{"wrong" => "body"}}]} = read(ctx.id)
  end

  test "security regression: a volatile target or forged caller ACK cannot erase pending audit",
       ctx do
    name = :authority_audit_volatile_test
    start_supervised!({ETS, name: name})

    Application.put_env(:arbor_historian, :durable_event_log_target, %{
      name: name,
      backend: ETS,
      opts: []
    })

    start_puller!()
    assert {:ok, %{delivered: 0, pending: 1}} = apply(Historian, :flush_authority_audit, [])

    assert {:error, :unauthorized_audit_consumer} =
             apply(AuthorityAuditDelivery, :acknowledge, [ctx.id, String.duplicate("0", 64)])

    assert {:error, :unauthorized_audit_consumer} =
             apply(AuthorityAuditDelivery, :batch, [])

    assert {:ok, []} = EventLogClient.read_stream(name, ETS, stream(ctx.id))
    assert {:ok, [_]} = Arbor.Security.AuthorityAuditStatus.pending_operations()
  end

  defp start_puller! do
    # Manual flush is executed by the real registered production consumer.
    AuthorityAuditTestHelpers.start_manual_puller!()
  end

  defp install_journal_outage_store(%{journal_restart: true}, root) do
    name = :arbor_security_capabilities
    original = Process.whereis(name)
    true = Process.unregister(name)

    {:ok, store} =
      AuthorityStore.start_test_fixture(
        name: name,
        namespace: "historian-journal-recovery",
        backend: JournalOutageBackend,
        backend_opts: [base_dir: Path.join(root, "authority")]
      )

    Process.unlink(store)
    original
  end

  defp install_journal_outage_store(_ctx, _root), do: nil

  defp restore_authority_store(nil), do: :ok

  defp restore_authority_store(original) do
    name = :arbor_security_capabilities
    pid = Process.whereis(name)

    if pid != original do
      if is_pid(pid), do: GenServer.stop(pid)
      true = Process.register(original, name)
      :ok = Supervisor.terminate_child(Security.Supervisor, CapabilityStore)
      {:ok, _} = Supervisor.restart_child(Security.Supervisor, CapabilityStore)
    end
  end

  defp target(backend),
    do: %{name: :historian_durable_event_log, backend: backend, opts: [repo: Repo]}

  defp stream(id), do: "security:authority_mutation:" <> id

  defp read(id),
    do:
      EventLogClient.read_stream(:historian_durable_event_log, EctoEventLog, stream(id),
        repo: Repo
      )
end
