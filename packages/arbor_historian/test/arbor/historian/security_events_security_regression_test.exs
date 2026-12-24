defmodule Arbor.Historian.SecurityEventsSecurityRegressionTest do
  @moduledoc """
  Security regression: security events are stored sealed, and `:ok` means stored.

  Before, they went into the ordinary stream `security:events` as plain text, or were
  not stored at all, and in both cases the caller could not tell.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Arbor.Historian
  alias Arbor.Historian.{AppendQueue, SecurityEventGaps, SecurityEvents, StreamIds}
  alias Arbor.Persistence.{Event, EventLog}
  alias Arbor.Persistence.EventLog.Client, as: EventLogClient
  alias Arbor.Persistence.EventLog.ETS

  @moduletag :fast

  @log :security_events_regression_log
  @secret "arbor://fs/read/home/someone/private-letter"

  # ETS that reports restart durability, as the database does.
  defmodule Durable do
    def durability_class(_opts), do: :node_restart
    defdelegate append(stream, events, opts), to: ETS
    defdelegate read_stream(stream, opts), to: ETS
    defdelegate read_stream_range(stream, opts), to: ETS
  end

  # The append is stored, but its answer gets lost.
  defmodule LostAnswer do
    def durability_class(_opts), do: :node_restart

    def append(stream, events, opts) do
      {:ok, _committed} = ETS.append(stream, events, opts)
      {:ok, operation} = EventLog.build_operation(stream, events)
      EventLog.indeterminate(operation)
    end

    def reconcile_append(operation, opts), do: ETS.reconcile_append(operation, opts)
    defdelegate read_stream_range(stream, opts), to: ETS
  end

  defmodule Refusing do
    def durability_class(_opts), do: :node_restart
    def append(_stream, _events, _opts), do: {:error, :database_down}
  end

  # The database takes one append at a time. Its short attempts to get the lock often
  # fail under load. Here every attempt fails that comes while another append runs.
  defmodule OneAtATime do
    def durability_class(_opts), do: :node_restart

    def append(stream, events, opts) do
      lock = :persistent_term.get(__MODULE__)

      if :atomics.compare_exchange(lock, 1, 0, 1) == :ok do
        Process.sleep(1)
        result = ETS.append(stream, events, opts)
        :atomics.put(lock, 1, 0)
        result
      else
        {:error, :database_busy}
      end
    end

    defdelegate read_stream(stream, opts), to: ETS
    defdelegate read_stream_range(stream, opts), to: ETS
  end

  defmodule Cipher do
    @behaviour Arbor.Historian.Contracts.AuditCipher

    @impl true
    def seal(content, context) do
      iv = :crypto.strong_rand_bytes(12)
      aad = Jason.encode!(context)
      {ct, tag} = :crypto.crypto_one_time_aead(:aes_256_gcm, key(), iv, content, aad, true)

      {:ok,
       Map.new([iv: iv, tag: tag, ct: ct], fn {k, v} -> {to_string(k), Base.encode64(v)} end)}
    end

    @impl true
    def open(sealed, context), do: if(key(), do: decrypt(sealed, context), else: no_key())

    defp no_key, do: {:error, :audit_key_unavailable}

    defp decrypt(sealed, context) do
      [iv, tag, ct] = Enum.map(["iv", "tag", "ct"], &Base.decode64!(sealed[&1]))
      aad = Jason.encode!(context)

      case :crypto.crypto_one_time_aead(:aes_256_gcm, key(), iv, ct, aad, tag, false) do
        :error -> {:error, :decryption_failed}
        content -> {:ok, content}
      end
    end

    defp key, do: :persistent_term.get(__MODULE__)
  end

  setup do
    :persistent_term.put(Cipher, :crypto.strong_rand_bytes(32))
    start_supervised!({ETS, name: @log, trim_interval_ms: :disabled})
    use_backend(Durable)
    put_env(:audit_cipher, Cipher)
    :ok
  end

  describe "storing" do
    test "security regression: nothing about an event is readable in the store" do
      assert :ok =
               Historian.persist_security_event(
                 :security,
                 :approval_granted,
                 %{principal_id: "agent_alice", resource_uri: @secret},
                 agent_id: "agent_alice",
                 correlation_id: "corr_alice",
                 cause_id: "cause_alice",
                 metadata: %{note: "between us"}
               )

      assert [stored] = stored(:changes)
      assert stored.type == "security.sealed"
      assert stored.metadata == %{}
      assert {nil, nil, nil} = {stored.agent_id, stored.causation_id, stored.correlation_id}

      outside = inspect(stored, limit: :infinity, printable_limit: :infinity)

      for text <- ["alice", @secret, "private-letter", "approval", "between us"] do
        refute outside =~ text
        refute outside =~ Base.encode64(text)
      end

      # The hot projection is a second store. It gets nothing at all.
      refute Enum.any?(Historian.streams(), &String.starts_with?(&1, "security:"))

      assert {:ok, [event]} = Historian.read_security_events([])
      assert event.type == "approval_granted"
      assert event.data == %{"principal_id" => "agent_alice", "resource_uri" => @secret}
      assert event.agent_id == "agent_alice"
      assert event.correlation_id == "corr_alice"
      assert event.causation_id == "cause_alice"
      assert %{"note" => "between us", "category" => "security"} = event.metadata
    end

    test "security regression: none is lost when many are stored at the same time" do
      :persistent_term.put(OneAtATime, :atomics.new(1, []))
      use_backend(OneAtATime)
      unless Process.whereis(AppendQueue), do: start_supervised!(AppendQueue)

      # The other events go into the same log, so they stand in the same queue. By far the
      # most are the records of the calls that agents make.
      store = fn n ->
        case rem(n, 3) do
          0 -> Historian.persist_security_event(:security, :capability_granted, %{number: n})
          1 -> Historian.persist_durable_event("load:test", "tick", %{number: n})
          2 -> with {:ok, _id} <- Historian.persist_security_invocation(invocation()), do: :ok
        end
      end

      log =
        capture_log(fn ->
          answers = 1..60 |> Task.async_stream(store, max_concurrency: 8) |> Enum.to_list()
          send(self(), {:answers, Enum.uniq(answers)})
        end)

      assert_received {:answers, answers}
      assert {answers, log} == {[ok: :ok], ""}

      assert {:ok, events} = Historian.read_security_events(type: :capability_granted)
      assert events |> Enum.map(& &1.data["number"]) |> Enum.sort() == Enum.to_list(3..60//3)
    end

    test "security regression: a time at which nobody would look for it is a failure to store" do
      log =
        capture_log(fn ->
          assert {:error, :persist_failed} = store_at(~U[2026-11-30 23:59:59Z], 1)
        end)

      assert log =~ "security event not stored: security.capability_granted at 2026-11-30"
      assert log =~ "clock_too_early"
    end

    test "an event is stored whatever its data holds" do
      data = %{
        :reason => {:blocked, :policy},
        :at => ~U[2026-12-23 10:00:00Z],
        :pid => self(),
        :bytes => <<255, 0>>,
        :nested => [%{ok: true, span: 1..2}, nil, 1.5],
        {:odd, :key} => :value
      }

      assert :ok = Historian.persist_security_event(:security, :egress_blocked, data)
      assert {:ok, [%{data: stored}]} = Historian.read_security_events([])

      assert stored["reason"] == "{:blocked, :policy}"
      assert stored["at"] == "2026-12-23T10:00:00Z"
      assert stored["bytes"] == "base64:/wA="
      assert [%{"ok" => true, "span" => "1..2"}, nil, 1.5] = stored["nested"]
      assert stored["{:odd, :key}"] == "value"
    end

    test "security regression: an event too large for the log is stored without its data" do
      data = %{resource_uri: String.duplicate("x", 2_000_000)}
      assert :ok = Historian.persist_security_event(:security, :authorization_denied, data)

      assert {:ok, [%{type: "authorization_denied", data: %{"left_out_bytes" => bytes}}]} =
               Historian.read_security_events([])

      assert bytes > 2_000_000
    end

    test "security regression: a lost answer is settled and the event is not stored twice" do
      use_backend(LostAnswer)

      assert :ok =
               Historian.persist_security_event(:security, :identity_revoked, %{agent_id: "a"})

      assert [_one] = stored(:changes)
    end

    test "security regression: without a store the answer is an error and the log shows the gap" do
      cases = [
        fn -> use_backend(Refusing) end,
        # In memory it would be gone after a restart.
        fn -> use_backend(ETS) end,
        fn -> put_env(:durable_event_log_target, nil) end,
        fn -> put_env(:audit_cipher, nil) end,
        fn -> put_env(:audit_cipher, __MODULE__.Missing) end
      ]

      for break <- cases do
        use_backend(Durable)
        put_env(:audit_cipher, Cipher)
        break.()

        log =
          capture_log(fn ->
            assert {:error, :persist_failed} =
                     Historian.persist_security_event(:security, :approval_granted, %{
                       resource_uri: @secret
                     })
          end)

        assert log =~ "security event not stored: security.approval_granted at 20"
        refute log =~ "private-letter"
      end

      assert [] = stored(:changes)
    end

    test "security regression: a gap leaves a record as soon as the store works again" do
      gaps = start_supervised!({SecurityEventGaps, name: :gaps_regression, retry_ms: 20})
      first = ~U[2026-12-23 10:00:00.000000Z]
      last = ~U[2026-12-23 10:05:00.000000Z]

      use_backend(Refusing)
      SecurityEventGaps.missed(gaps, "security.authorization_granted", first)
      SecurityEventGaps.missed(gaps, "security.authorization_granted", first)
      SecurityEventGaps.missed(gaps, "security.approval_granted", last)
      # Tried and refused at least once.
      Process.sleep(60)
      assert [] = stored(:changes)

      use_backend(Durable)
      assert [_record] = eventually(fn -> stored(:changes) end)
      assert {:ok, [event]} = Historian.read_security_events([])
      assert event.type == "security_events_missed"

      assert event.data == %{
               "from" => DateTime.to_iso8601(first),
               "to" => DateTime.to_iso8601(last),
               "missed" => %{
                 "security.authorization_granted" => 2,
                 "security.approval_granted" => 1
               }
             }

      # Once is enough.
      Process.sleep(60)
      assert [_record] = stored(:changes)
    end
  end

  describe "the streams" do
    test "security regression: nobody else can write or delete them" do
      for stream <- [
            "security:events",
            "security:sealed:changes:2026-12-24",
            "security:sealed:checks:2026-12-24"
          ] do
        capture_log(fn ->
          assert {:error, :reserved_stream} =
                   Historian.persist_durable_event(stream, :forged, %{"note" => "planted"}, [])
        end)

        assert {:ok, []} = EventLogClient.read_stream(@log, ETS, stream)
        assert {:error, :delete_not_supported} = Historian.delete_stream_content(stream, [])
      end
    end

    test "checks do not hide the rare changes" do
      :ok = Historian.persist_security_event(:security, :trust_profile_changed, %{agent_id: "a"})

      for n <- 1..30,
          do: :ok = Historian.persist_security_event(:security, :authorization_granted, %{n: n})

      assert {:ok, [%{type: "trust_profile_changed"}]} =
               Historian.read_security_events(type: :trust_profile_changed, max_scan: 5)

      # A type that nobody has heard of is rather kept too long than lost in the mass.
      :ok = Historian.persist_security_event(:security, :something_new, %{})
      assert ["security.sealed", "security.sealed"] = Enum.map(stored(:changes), & &1.type)
      assert length(stored(:checks)) == 30
    end
  end

  describe "reading" do
    test "the newest come first, over both classes and with a limit" do
      for {type, n} <- [
            authorization_granted: 1,
            capability_granted: 2,
            authorization_denied: 3,
            identity_revoked: 4
          ],
          do: :ok = Historian.persist_security_event(:security, type, %{n: n})

      assert {:ok, all} = Historian.read_security_events([])
      assert Enum.map(all, & &1.data["n"]) == [4, 3, 2, 1]

      assert {:ok, two} = Historian.read_security_events(limit: 2)
      assert Enum.map(two, & &1.data["n"]) == [4, 3]
    end

    test "what concerned one agent is found wherever the event names it" do
      persist = &Historian.persist_security_event(:security, &1, &2, &3)
      :ok = persist.(:capability_granted, %{principal_id: "agent_a", n: 1}, [])
      :ok = persist.(:capability_granted, %{principal_id: "agent_b", n: 2}, [])
      :ok = persist.(:trust_profile_changed, %{agent_id: "agent_a", n: 3}, [])
      :ok = persist.(:authorization_denied, %{n: 4}, agent_id: "agent_a")

      assert {:ok, events} = Historian.read_security_events(principal_id: "agent_a")
      assert Enum.map(events, & &1.data["n"]) == [4, 3, 1]
    end

    test "events are found across pages and by time" do
      for n <- 1..1_100,
          do: :ok = Historian.persist_security_event(:security, :authorization_granted, %{n: n})

      assert {:ok, events} = Historian.read_security_events(limit: 1_000)
      assert length(events) == 1_000
      assert Enum.map(Enum.take(events, 2), & &1.data["n"]) == [1_100, 1_099]
      middle = Enum.at(events, 500)

      assert {:ok, [last | _] = older} =
               Historian.read_security_events(to: middle.timestamp, limit: 1_000)

      assert last.id == middle.id
      assert length(older) == 600

      assert {:ok, newer} =
               Historian.read_security_events(from: middle.timestamp, limit: 1_000)

      assert List.last(newer).id == middle.id
      assert length(newer) == 501
    end

    test "a search that is cut off does not look complete" do
      for n <- 1..20,
          do: :ok = Historian.persist_security_event(:security, :authorization_granted, %{n: n})

      assert {:error, {:scan_limit_exceeded, %{max_scan: 10}}} =
               Historian.read_security_events(type: :authorization_denied, max_scan: 10)

      assert {:ok, []} = Historian.read_security_events(type: :authorization_denied, max_scan: 20)
    end

    test "security regression: however much came later, an earlier day can be read" do
      for n <- 1..5, do: :ok = store_at(~U[2026-12-21 10:00:00.000000Z], n)
      for n <- 6..30, do: :ok = store_at(~U[2026-12-22 10:00:00.000000Z], n)

      assert {:ok, events} =
               Historian.read_security_events(to: ~U[2026-12-21 23:00:00Z], max_scan: 10)

      assert Enum.map(events, & &1.data["n"]) == [5, 4, 3, 2, 1]
    end

    test "security regression: an hour can be read, however much came later that day" do
      for n <- 1..5, do: :ok = store_at(~U[2026-12-21 08:00:00.000000Z], n)
      for n <- 6..30, do: :ok = store_at(~U[2026-12-21 10:00:00.000000Z], n)
      hour = [from: ~U[2026-12-21 08:00:00Z], to: ~U[2026-12-21 09:00:00Z]]

      assert {:ok, events} = Historian.read_security_events([max_scan: 5] ++ hour)
      assert Enum.map(events, & &1.data["n"]) == [5, 4, 3, 2, 1]

      # What the time leaves over still counts.
      assert {:error, {:scan_limit_exceeded, %{max_scan: 4}}} =
               Historian.read_security_events([max_scan: 4] ++ hour)
    end

    test "security regression: a clock that was fast for a while hides nothing" do
      # A page of the search holds 500 records.
      :ok = store_at(~U[2026-12-21 15:00:00.000000Z], 0)
      for n <- 1..600, do: :ok = store_at(~U[2026-12-21 10:00:00.000000Z], n)

      assert {:ok, [%{data: %{"n" => 0}}]} =
               Historian.read_security_events(
                 from: ~U[2026-12-21 12:00:00Z],
                 to: ~U[2026-12-21 23:00:00Z]
               )
    end

    test "security regression: an event is found although the clock was wrong" do
      # Set back in the middle of a day, and right again a little later.
      times = [
        ~U[2026-12-22 10:00:00.000000Z],
        ~U[2026-12-22 03:00:00.000000Z],
        ~U[2026-12-22 10:05:00.000000Z]
      ]

      for {time, n} <- Enum.with_index(times, 1), do: :ok = store_at(time, n)

      assert {:ok, events} =
               Historian.read_security_events(
                 from: ~U[2026-12-22 09:00:00Z],
                 to: ~U[2026-12-22 11:00:00Z]
               )

      assert Enum.map(events, & &1.data["n"]) == [3, 1]

      # A few hours fast, as after a start with the local time instead of UTC.
      now = DateTime.utc_now()
      :ok = store_at(DateTime.add(now, 5, :hour), 4)
      assert {:ok, [%{data: %{"n" => 4}}]} = Historian.read_security_events(limit: 1)

      # Fast by a month or by years, which somebody has to ask for.
      for {days, n} <- [{30, 5}, {3_000, 6}] do
        :ok = store_at(DateTime.add(now, days, :day), n)
        later = DateTime.add(now, days + 10, :day)

        assert {:ok, [%{data: %{"n" => ^n}}]} =
                 Historian.read_security_events(to: later, limit: 1)
      end
    end

    test "nobody can make it search through thousands of empty years" do
      assert {:error, {:invalid_query_options, :to}} =
               Historian.read_security_events(to: ~U[9999-01-01 00:00:00Z])
    end

    test "security regression: records that do not open make the answer an error" do
      :ok = Historian.persist_security_event(:security, :identity_revoked, %{n: 1})
      [sealed] = stored(:changes)
      stream = sealed.stream_id

      planted = Event.new(stream, "identity_revoked", %{"n" => 2})
      copied = Event.new(stream, sealed.type, sealed.data)
      {:ok, _} = EventLogClient.append(@log, ETS, stream, [planted, copied], [])
      :ok = Historian.persist_security_event(:security, :identity_revoked, %{n: 3})

      log =
        capture_log(fn ->
          assert {:error, {:records_closed, closed}} = Historian.read_security_events([])

          assert closed == %{
                   count: 2,
                   reasons: %{invalid_audit_record: 1, decryption_failed: 1},
                   first: planted.timestamp,
                   last: copied.timestamp
                 }

          assert {:error, {:records_closed, ^closed}} = Historian.query(category: :security)

          # Whoever knows about them gets the rest.
          assert {:ok, events} = Historian.read_security_events(skip_closed: true)
          assert Enum.map(events, & &1.data["n"]) == [3, 1]
        end)

      assert log =~ "records that do not open"
      assert log =~ "invalid_audit_record: 1"

      # They make no difference to an answer that is full with newer events, nor to one
      # that is about another time.
      assert {:ok, [%{data: %{"n" => 3}}]} = Historian.read_security_events(limit: 1)
      after_them = DateTime.add(closed_until(), 1, :microsecond)
      assert {:ok, [%{data: %{"n" => 3}}]} = Historian.read_security_events(from: after_them)
    end

    test "security regression: without the key it is an error, whatever was asked for" do
      assert {:ok, []} = Historian.read_security_events([])
      :ok = Historian.persist_security_event(:security, :identity_revoked, %{n: 1})
      :persistent_term.put(Cipher, nil)

      for opts <- [[], [skip_closed: true], [limit: 1]],
          do: assert({:error, :audit_key_unavailable} = Historian.read_security_events(opts))
    end

    test "security regression: the taint queries do not say that there was no taint" do
      :ok = Historian.persist_security_event(:security, :taint_blocked, %{agent_id: "agent_a"})

      for answer <- [
            Historian.Taint.events(agent_id: "agent_a"),
            Historian.Taint.summary("agent_a"),
            Historian.Taint.trace("sig_1"),
            Historian.Taint.flow("sig_1")
          ],
          do: assert(answer == {:error, :taint_history_unavailable})

      assert {:ok, [%{type: :taint_blocked, data: %{"agent_id" => "agent_a"}}]} =
               Historian.query(category: :security, type: :taint_blocked)
    end

    test "a store that cannot be read is an error, not an empty answer" do
      use_backend(Refusing)
      assert {:error, _reason} = Historian.read_security_events([])
    end
  end

  describe "authorized reading" do
    defmodule Authorizer do
      def authorize(_agent, resource, :query, _opts) do
        if resource == :persistent_term.get(__MODULE__),
          do: {:ok, :authorized},
          else: {:error, :no_capability}
      end

      def authorize_self_scoped(_, _, _, _, _, _), do: {:error, :no_capability}
    end

    setup do
      put_env(:authorizer, Authorizer)
      :ok = Historian.persist_security_event(:security, :capability_granted, %{n: 1})
    end

    test "security regression: only the right for security records opens them" do
      :persistent_term.put(Authorizer, "arbor://historian/query/general")

      assert {:error, {:unauthorized, :no_capability}} =
               Historian.authorize_query("agent_reader", category: :security)

      # Without a category it is another stream, and the records are not in it.
      assert {:ok, []} = Historian.authorize_query("agent_reader", [])

      :persistent_term.put(Authorizer, "arbor://historian/query/security")

      assert {:ok, [entry]} = Historian.authorize_query("agent_reader", category: :security)
      assert entry.category == :security
      assert entry.type == :capability_granted
      assert entry.data == %{"n" => 1}
    end

    test "security regression: the raw stream gives only the sealed form" do
      stream = StreamIds.for_security_events(:changes, Date.utc_today())
      :persistent_term.put(Authorizer, "arbor://historian/query/" <> stream)

      assert {:ok, [entry]} = Historian.authorize_query("agent_reader", stream: stream)
      refute inspect(entry) =~ "capability_granted"
      refute Map.has_key?(entry.data, "n")
    end
  end

  defp stored(class) do
    {:ok, events} =
      EventLogClient.read_stream(
        @log,
        ETS,
        StreamIds.for_security_events(class, Date.utc_today())
      )

    events
  end

  defp store_at(time, n),
    do: SecurityEvents.persist(:security, :capability_granted, %{n: n}, [], time)

  defp closed_until do
    {:error, {:records_closed, closed}} = Historian.read_security_events([])
    closed.last
  end

  defp invocation do
    id = "inv_" <> Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)

    %{
      "schema" => "arbor.security.invocation.v1",
      "invocation_id" => id,
      "id" => id <> ":attempt:0",
      "sequence" => 0,
      "stage" => "attempt",
      "timestamp" => DateTime.to_iso8601(DateTime.utc_now()),
      "tool" => "synthetic_export",
      "principal_id" => "agent_load"
    }
  end

  defp use_backend(backend),
    do: put_env(:durable_event_log_target, %{name: @log, backend: backend, opts: []})

  defp put_env(key, value) do
    previous = Application.fetch_env(:arbor_historian, key)
    Application.put_env(:arbor_historian, key, value)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:arbor_historian, key, value)
        :error -> Application.delete_env(:arbor_historian, key)
      end
    end)
  end

  defp eventually(fun, left \\ 100) do
    case fun.() do
      [] when left > 0 ->
        Process.sleep(20)
        eventually(fun, left - 1)

      result ->
        result
    end
  end
end
