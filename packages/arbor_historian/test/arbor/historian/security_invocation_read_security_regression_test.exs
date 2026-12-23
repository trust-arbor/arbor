defmodule Arbor.Historian.SecurityInvocationReadSecurityRegressionTest do
  @moduledoc """
  Security regression: reading an invocation's evidence does not take presence
  in its stream as proof that the invocation writer put it there.

  `security_invocation/1` reported the outcome of the first event typed
  `security.invocation.outcome`, whatever that event held, so anything appended
  to the stream ahead of the real outcome replaced it. The events here are
  planted directly in the store, as they would have been before the generic
  sink refused these streams.

  Roadmap item: historian-durable-sink-appends-into-reserved-audit-streams.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Arbor.Historian
  alias Arbor.Persistence.Event
  alias Arbor.Persistence.EventLog.Client, as: EventLogClient
  alias Arbor.Persistence.EventLog.ETS

  @moduletag :fast

  @outcome_type "security.invocation.outcome"
  @marker "PLANTED-MARKER-4d1e"

  # ETS that reports restart durability, which the invocation sink requires.
  defmodule NodeRestartETS do
    def durability_class(_opts), do: :node_restart
    defdelegate append(stream_id, events, opts), to: ETS
    defdelegate read_stream(stream_id, opts), to: ETS
  end

  setup do
    name = :invocation_read_regression_durable
    start_supervised!({ETS, name: name, trim_interval_ms: :disabled})

    previous = Application.fetch_env(:arbor_historian, :durable_event_log_target)

    Application.put_env(:arbor_historian, :durable_event_log_target, %{
      name: name,
      backend: NodeRestartETS,
      opts: []
    })

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:arbor_historian, :durable_event_log_target, value)
        :error -> Application.delete_env(:arbor_historian, :durable_event_log_target)
      end
    end)

    %{name: name}
  end

  # Everything the write side refuses, then what it would never have written
  # under this event id, in this stream or with this type.
  @planted [
    "no invocation envelope": :bare,
    "another schema": {:data, %{"schema" => "arbor.security.invocation.v0"}},
    "a key the writer does not know": {:data, %{"note" => @marker}},
    "an id that is not invocation, stage and sequence": {:data, %{"sequence" => 8}},
    "no timestamp": {:data, %{"timestamp" => nil}},
    "an unreadable timestamp": {:data, %{"timestamp" => @marker}},
    "a well-formed record under another event id": {:event_id, "evt_planted"},
    "another invocation's record": :other_invocation,
    "an attempt typed as an outcome": :mistyped
  ]

  for {label, planted} <- @planted do
    @planted_as planted
    test "security regression: #{label} is not read as an invocation's outcome", %{name: name} do
      id = invocation_id()
      plant(name, id, @planted_as)

      # On its own it proves nothing.
      log =
        capture_log(fn ->
          assert {:ok, %{outcome: "indeterminate", events: []}} =
                   Historian.security_invocation(id)
        end)

      assert log =~ "security:invocation:" <> id
      refute log =~ @marker

      # Nor does it displace what the writer recorded after it.
      attempt = record(id, "attempt", 0, %{})
      outcome = record(id, "outcome", 1, %{"outcome" => "refused"})
      assert {:ok, _} = Historian.persist_security_invocation(attempt)
      assert {:ok, _} = Historian.persist_security_invocation(outcome)

      capture_log(fn ->
        assert {:ok, %{outcome: "refused", events: events}} = Historian.security_invocation(id)
        assert Enum.map(events, & &1.data) == [attempt, outcome]
      end)
    end
  end

  test "an invocation's own records are read back in order and without a warning" do
    id = invocation_id()

    records = [
      record(id, "attempt", 0, %{"destination" => %{"origin" => nil, "digest" => "sha256:00"}}),
      record(id, "authorization", 1, %{"decision" => "allowed", "resource_digest" => nil}),
      record(id, "effect_admitted", 2, %{}),
      record(id, "outcome", 2, %{"outcome" => "completed"})
    ]

    for record <- records,
        do: assert({:ok, _} = Historian.persist_security_invocation(record))

    log =
      capture_log(fn ->
        assert {:ok, %{invocation_id: ^id, outcome: "completed", events: events}} =
                 Historian.security_invocation(id)

        assert Enum.map(events, & &1.data) == records
      end)

    refute log =~ id
  end

  defp plant(name, id, :bare), do: append(name, id, %{"outcome" => "completed"}, [])

  defp plant(name, id, {:data, changes}) do
    data = Map.merge(completed(id), changes)
    # The write side refuses the same data.
    assert {:error, :invocation_audit_unavailable} = Historian.persist_security_invocation(data)
    append(name, id, data, id: data["id"])
  end

  defp plant(name, id, {:event_id, event_id}), do: append(name, id, completed(id), id: event_id)

  defp plant(name, id, :other_invocation) do
    data = completed(invocation_id())
    append(name, id, data, id: data["id"])
  end

  defp plant(name, id, :mistyped) do
    data = record(id, "attempt", 5, %{"outcome" => "completed"})
    append(name, id, data, id: data["id"])
  end

  defp append(name, id, data, opts) do
    stream = "security:invocation:" <> id

    assert {:ok, [_event]} =
             EventLogClient.append(
               name,
               ETS,
               stream,
               Event.new(stream, @outcome_type, data, opts)
             )
  end

  defp completed(id), do: record(id, "outcome", 7, %{"outcome" => "completed"})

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
        "principal_id" => "agent_read_fixture"
      },
      extra
    )
  end

  defp invocation_id,
    do: "inv_" <> Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)
end
