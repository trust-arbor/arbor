defmodule Arbor.Historian.SealedSecurityEventsDatabaseSecurityRegressionTest do
  @moduledoc """
  Security regression: with the product's own parts and a real database, security events
  can be read after a restart, and neither the database, its log files, a backup nor
  Arbor's own log says what they were about.

  Before, the events of `Arbor.Security.Events` stood in the database as plain text, and
  those that go through Signals were not stored at all.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Arbor.Historian
  alias Arbor.Historian.Host.RestrictedSink
  alias Arbor.Persistence.EventLog.Ecto, as: EctoEventLog
  alias Arbor.Security.{Audit, Events}

  @moduletag :database
  @moduletag :integration

  @agent "agent_whose_name_must_not_show"
  @resource "arbor://fs/read/home/someone/a-folder-that-must-not-show"

  defmodule Repo do
    @moduledoc false
    use Ecto.Repo, otp_app: :arbor_historian, adapter: Ecto.Adapters.SQLite3
  end

  setup do
    dir = Path.join(System.tmp_dir!(), "sealed_events_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)

    key = Path.join(dir, "master.key")
    File.write!(key, :crypto.strong_rand_bytes(32))

    put_env(:arbor_capabilities, :master_key_path, key)
    put_env(:arbor_capabilities, :event_log_adapter, Arbor.Historian.Adapters.SecurityEventLog)
    put_env(:arbor_signals, :restricted_sink_module, RestrictedSink)
    put_env(:arbor_historian, :audit_cipher, Arbor.Historian.Host.AuditCipher)

    put_env(:arbor_historian, :durable_event_log_target, %{
      name: :sealed_events_regression,
      backend: EctoEventLog,
      opts: [repo: Repo]
    })

    database = Path.join(dir, "events.sqlite3")
    start_repo(database)
    migrations = Application.app_dir(:arbor_persistence_sql, "priv/repo/migrations")
    _ = Ecto.Migrator.run(Repo, migrations, :up, all: true, log: false)
    %{dir: dir, database: database, key: key}
  end

  test "security regression: only the installation itself can read an event, also after a restart",
       ctx do
    log =
      capture_log(fn ->
        :ok = Events.record_authorization_denied(@agent, @resource, :policy_denied)

        assert :ok =
                 Arbor.Signals.durable_emit(
                   :security,
                   :approval_granted,
                   %{principal_id: @agent, resource_uri: @resource},
                   correlation_id: @agent,
                   required: true
                 )
      end)

    refute log =~ "must_not_show"
    refute log =~ "must-not-show"

    backup = Path.join(ctx.dir, "backup.sqlite3")
    Repo.query!("VACUUM INTO '#{backup}'")
    %{rows: [[2]]} = Repo.query!("SELECT count(*) FROM events")

    # While it is open, the newest rows stand in the write-ahead log only.
    files = Path.wildcard(Path.join(ctx.dir, "*.sqlite3*"))
    assert length(files) >= 2

    for file <- files, bytes = File.read!(file) do
      for text <- ["must_not_show", "must-not-show", "approval_granted", "authorization_denied"] do
        assert :binary.match(bytes, text) == :nomatch, "#{text} stands in #{Path.basename(file)}"
      end
    end

    stop_supervised!(Repo)
    start_repo(ctx.database)

    assert {:ok, [approved, denied]} = Historian.read_security_events([])
    assert {approved.type, denied.type} == {"approval_granted", "authorization_denied"}

    for event <- [approved, denied] do
      assert event.data["principal_id"] == @agent
      assert event.data["resource_uri"] == @resource
    end

    assert {:ok, [^denied]} = Audit.get_by_type(:authorization_denied)

    # Somebody who has the backup, but not the key, has nothing.
    File.write!(ctx.key, :crypto.strong_rand_bytes(32))

    log =
      capture_log(fn ->
        assert {:error, {:records_closed, closed}} = Historian.read_security_events([])
        assert closed.count == 2
        assert closed.reasons == %{unknown_audit_key: 2}
        assert {closed.first, closed.last} == {denied.timestamp, approved.timestamp}
        # `Audit` says so, too. Whoever knows about them can leave them out.
        assert {:error, {:records_closed, %{count: 1}}} = Audit.get_by_type(:authorization_denied)
        assert {:ok, []} = Historian.read_security_events(skip_closed: true)
      end)

    assert log =~ "unknown_audit_key"

    # Without any key it is not about the records.
    File.rm!(ctx.key)
    assert {:error, :audit_key_unavailable} = Historian.read_security_events(skip_closed: true)
  end

  test "security regression: with the database gone, what needs its record is refused" do
    stop_supervised!(Repo)

    log =
      capture_log(fn ->
        assert {:error, :persist_failed} =
                 Arbor.Signals.durable_emit(
                   :security,
                   :trust_profile_change_requested,
                   %{agent_id: @agent},
                   required: true
                 )

        # Nobody can wait for the record of a check, so only the log knows about it.
        assert :ok = Events.record_authorization_denied(@agent, @resource, :policy_denied)
      end)

    assert log =~ "security event not stored: security.trust_profile_change_requested"
    assert log =~ "security event not stored: security.authorization_denied"
    refute log =~ "must_not_show"
    refute log =~ "must-not-show"
  end

  defp start_repo(database) do
    start_supervised!(
      {Repo,
       database: database,
       pool: DBConnection.ConnectionPool,
       pool_size: 1,
       journal_mode: :wal,
       log: false}
    )
  end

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
