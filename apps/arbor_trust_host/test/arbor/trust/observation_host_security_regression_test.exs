defmodule Arbor.Trust.ObservationHostSecurityRegressionTest do
  @moduledoc """
  Trust's observation port with the real product adapter and signal bus.

  Circuit-breaker trips carry a stream id and must be stored; approval decisions
  do not and stay realtime. What the bus refuses used to vanish without a trace.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Arbor.Signals.TestSupport.Runtime, as: SignalsRuntime
  alias Arbor.Trust.Observation

  @moduletag :fast
  @moduletag :security_regression

  @dropped [:arbor, :trust, :observation, :dropped]

  setup do
    assert :ok = SignalsRuntime.restore_runtime_fixture()
    assert Application.get_env(:arbor_trust, :observation) == Arbor.Trust.Host.Observation

    handler = {__MODULE__, make_ref()}
    :ok = :telemetry.attach(handler, @dropped, &__MODULE__.forward_drop/4, self())
    on_exit(fn -> :telemetry.detach(handler) end)
  end

  # Handlers run in the emitting process, so a drop elsewhere is not forwarded.
  def forward_drop(_event, _measurements, metadata, test_pid) do
    if self() == test_pid, do: send(test_pid, {:dropped, metadata})
  end

  test "an event reaches the signal bus, marked for storage only if it names a stream" do
    test_pid = self()

    {:ok, subscription} =
      Arbor.Signals.subscribe("trust.observation_probe", fn signal ->
        send(test_pid, {:signal, signal.data})
        :ok
      end)

    on_exit(fn -> Arbor.Signals.unsubscribe(subscription) end)

    assert :ok = Observation.emit(:trust, :observation_probe, %{route: "realtime"})
    assert_receive {:signal, %{route: "realtime"} = realtime}, 1_000
    refute Map.has_key?(realtime, :permanent)

    assert :ok =
             Observation.emit(:trust, :observation_probe, %{route: "durable"},
               stream_id: "trust:events"
             )

    assert_receive {:signal, %{route: "durable", permanent: true}}, 1_000
    refute_received {:dropped, _metadata}
  end

  test "security regression: an event the signal bus will not store is reported, not lost" do
    marker = "marker-that-must-not-be-reported"

    log =
      capture_log(fn ->
        assert :ok =
                 Observation.emit(:security, :approval_denied, %{principal_id: marker},
                   stream_id: "trust:events"
                 )
      end)

    assert_received {:dropped, metadata}

    assert metadata == %{
             provider: Arbor.Trust.Host.Observation,
             reason: :provider_error,
             category: :security,
             type: :approval_denied
           }

    refute log =~ marker
  end
end
