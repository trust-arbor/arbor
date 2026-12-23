defmodule Arbor.Historian.AuditStreamAppendSecurityRegressionTest do
  @moduledoc """
  Security regression: the generic durable signal sink cannot write into the
  reserved audit streams.

  `persist_durable_event/4` appends to the durable target that also holds the
  invocation and authority-mutation audit streams, and it took any stream id.
  A signal emitted with a chosen `:stream_id` therefore became an audit record:
  it decided the outcome an invocation reported, or wedged the delivery of an
  authority mutation as a permanent content conflict. Deleting those streams
  was already refused.

  Roadmap item: historian-durable-sink-appends-into-reserved-audit-streams.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Arbor.Historian
  alias Arbor.Historian.AuthorityAuditPuller
  alias Arbor.Persistence.EventLog.Client, as: EventLogClient
  alias Arbor.Persistence.EventLog.ETS

  @moduletag :fast

  # ETS that reports restart durability, which both audit writers require.
  defmodule NodeRestartETS do
    def durability_class(_opts), do: :node_restart
    defdelegate append(stream_id, events, opts), to: ETS
    defdelegate read_stream(stream_id, opts), to: ETS
  end

  # Security's side of audit delivery: one applied operation waiting for its
  # acknowledgement.
  defmodule AuthoritySource do
    def reconcile_authority_audit, do: :ok

    def authority_audit_delivery_batch,
      do: {:ok, [:persistent_term.get(__MODULE__)]}

    def acknowledge_authority_audit(_id, _digest), do: {:ok, :committed}
  end

  setup do
    durable = :audit_append_regression_durable
    hot = :audit_append_regression_hot

    start_supervised!({ETS, name: durable, trim_interval_ms: :disabled}, id: durable)
    start_supervised!({ETS, name: hot, mode: :projection, trim_interval_ms: :disabled}, id: hot)

    put_env(:durable_event_log_target, %{name: durable, backend: NodeRestartETS, opts: []})
    put_env(:hot_event_log_target, %{name: hot, backend: ETS, opts: []})

    %{durable: durable, hot: hot}
  end

  for prefix <- ["security:authority_mutation:", "security:invocation:"] do
    @prefix prefix
    test "security regression: an append to #{@prefix} audit streams is refused and stores nothing",
         %{durable: durable, hot: hot} do
      for stream <- [@prefix, @prefix <> "agent_regression"] do
        log =
          capture_log(fn ->
            assert {:error, :reserved_stream} =
                     Historian.persist_durable_event(stream, :forged, %{"note" => "planted"}, [])
          end)

        assert {:ok, []} = EventLogClient.read_stream(durable, ETS, stream)
        assert {:ok, []} = EventLogClient.read_stream(hot, ETS, stream)

        assert log =~ "reason=reserved_stream"
        refute log =~ "planted"

        # The same streams that cannot be deleted.
        assert {:error, :delete_not_supported} = Historian.delete_stream_content(stream, [])
      end
    end
  end

  test "security regression: a signal emitted ahead of an invocation cannot decide its outcome" do
    id = "inv_" <> Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)

    capture_log(fn ->
      Historian.persist_durable_event(
        "security:invocation:" <> id,
        :"security.invocation.outcome",
        %{"outcome" => "refused"},
        []
      )
    end)

    attempt = record(id, "attempt", 0, %{})
    outcome = record(id, "outcome", 1, %{"outcome" => "completed"})
    assert {:ok, _} = Historian.persist_security_invocation(attempt)
    assert {:ok, _} = Historian.persist_security_invocation(outcome)

    assert {:ok, %{outcome: "completed", events: events}} = Historian.security_invocation(id)
    assert Enum.map(events, & &1.data) == [attempt, outcome]

    # The dedicated writer uses a stream that the generic path refuses.
    assert Enum.all?(events, &(&1.stream_id == "security:invocation:" <> id))
  end

  test "security regression: a signal emitted ahead of an authority mutation cannot wedge its delivery",
       %{durable: durable} do
    operation = String.duplicate("ab", 32)
    stream = "security:authority_mutation:" <> operation

    capture_log(fn ->
      Historian.persist_durable_event(stream, :capability_granted, %{"effect" => "none"}, [])
    end)

    :persistent_term.put(AuthoritySource, delivery_item(operation, stream))
    on_exit(fn -> :persistent_term.erase(AuthoritySource) end)
    put_env(:authority_source, AuthoritySource)
    start_supervised!({AuthorityAuditPuller, poll_interval_ms: 60_000})

    capture_log(fn ->
      assert {:ok, %{delivered: 1, pending: 0}} = Historian.flush_authority_audit()
    end)

    assert {:ok, [%{id: ^operation, data: %{"effect" => "applied"}}]} =
             EventLogClient.read_stream(durable, ETS, stream)
  end

  test "ordinary streams and the Security host's event stream still append", %{
    durable: durable,
    hot: hot
  } do
    for stream <- ["session:audit_append_regression", "security:events", "security:invocations"] do
      assert :ok = Historian.persist_durable_event(stream, :recorded, %{"n" => 1}, [])

      assert {:ok, [%{type: "recorded"}]} = EventLogClient.read_stream(durable, ETS, stream)
      assert {:ok, [%{type: "recorded"}]} = EventLogClient.read_stream(hot, ETS, stream)
    end
  end

  defp record(id, stage, sequence, extra) do
    Map.merge(
      %{
        "schema" => "arbor.security.invocation.v1",
        "invocation_id" => id,
        "id" => "#{id}:#{stage}:#{sequence}",
        "sequence" => sequence,
        "stage" => stage,
        "timestamp" => DateTime.to_iso8601(DateTime.utc_now()),
        "tool" => "synthetic_export",
        "principal_id" => "agent_append_fixture"
      },
      extra
    )
  end

  defp delivery_item(operation, stream) do
    %{
      "operation_id" => operation,
      "intent_sha256" => String.duplicate("a", 64),
      "event" => %{
        "id" => operation,
        "stream_id" => stream,
        "type" => "capability_granted",
        "timestamp" => "2026-12-22T12:00:00Z",
        "agent_id" => "agent_append_fixture",
        "correlation_id" => nil,
        "causation_id" => nil,
        "data" => %{"intent" => %{"operation_id" => operation}, "effect" => "applied"},
        "metadata" => %{"audit_source" => "security.authority_journal"}
      }
    }
  end

  defp put_env(key, value) do
    previous = Application.fetch_env(:arbor_historian, key)
    Application.put_env(:arbor_historian, key, value)

    on_exit(fn ->
      case previous do
        {:ok, old} -> Application.put_env(:arbor_historian, key, old)
        :error -> Application.delete_env(:arbor_historian, key)
      end
    end)
  end
end
