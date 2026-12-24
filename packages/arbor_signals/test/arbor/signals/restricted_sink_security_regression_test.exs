defmodule Arbor.Signals.RestrictedSinkSecurityRegressionTest do
  @moduledoc """
  Security regression: an event of a restricted category is stored by the provider that
  protects it, or the caller learns that it is not stored.

  Before, there was no such provider. Every one of these events was refused, and what
  depends on its record, such as changing a trust profile, was refused with it.
  """
  use Arbor.Signals.TestSupport.Case

  import ExUnit.CaptureLog

  alias Arbor.Signals
  alias Arbor.Signals.Config.Testing

  @moduletag :fast

  defmodule Recording do
    @behaviour Arbor.Signals.Contracts.RestrictedSink
    @impl true
    def persist_restricted_event(category, type, data, opts) do
      send(Testing.get(:restricted_sink_test_pid), {:restricted, category, type, data, opts})
      :ok
    end
  end

  defmodule Refusing do
    def persist_restricted_event(_, _, _, _), do: {:error, :persist_failed}
  end

  defmodule Malformed do
    def persist_restricted_event(_, _, _, _), do: {:ok, :perhaps}
  end

  defmodule Raising do
    def persist_restricted_event(_, _, %{secret: secret}, _), do: raise(secret)
  end

  defmodule Exiting do
    def persist_restricted_event(_, _, %{secret: secret}, _), do: exit(secret)
  end

  defmodule Missing do
  end

  # The ordinary sink stores plain text. It must never see one of these events.
  defmodule Plain do
    def persist_durable_event(_stream, _type, _data, _opts) do
      send(Testing.get(:restricted_sink_test_pid), :plain_sink_called)
      :ok
    end
  end

  setup do
    Testing.isolate_namespace()
    Testing.put(:restricted_topics, [:security, :identity])
    Testing.put(:restricted_sink_test_pid, self())
    Testing.put(:durable_sink_module, Plain)
    Testing.delete(:restricted_sink_module)
    Signals.Store.clear()
    :ok
  end

  test "security regression: the protecting sink gets the event, and :ok means stored" do
    Testing.put(:restricted_sink_module, Recording)

    assert :ok =
             Signals.durable_emit(:security, :approval_granted, %{secret: "between us"},
               stream_id: "security:events",
               agent_id: "agent_1",
               cause_id: "cause_1",
               correlation_id: "corr_1",
               metadata: %{reason: "asked"},
               required: true
             )

    assert_received {:restricted, :security, :approval_granted, %{secret: "between us"}, opts}

    assert Enum.sort(opts) == [
             agent_id: "agent_1",
             cause_id: "cause_1",
             correlation_id: "corr_1",
             metadata: %{reason: "asked"},
             required: true
           ]

    refute_received :plain_sink_called

    # The signal still goes out, protected, and stays out of plain checkpoints.
    assert {:ok, [signal]} = Signals.recent(category: :security, type: :approval_granted)
    refute inspect(signal) =~ "between us"
    refute Map.has_key?(signal.data, :permanent)
  end

  test "an event that nobody depends on says so to the sink" do
    Testing.put(:restricted_sink_module, Recording)
    assert :ok = Signals.durable_emit(:identity, :registered, %{})
    assert_received {:restricted, :identity, :registered, %{}, []}
  end

  test "security regression: an event that is not stored is an error, and the signal still goes out" do
    for {provider, n} <-
          Enum.with_index([Refusing, Malformed, Raising, Exiting, Missing, "not a module"]) do
      Testing.put(:restricted_sink_module, provider)
      type = Enum.at([:refused, :malformed, :raised, :exited, :missing, :invalid], n)

      log =
        capture_log(fn ->
          assert {:error, :persist_failed} =
                   Signals.durable_emit(:security, type, %{secret: "between us"}, required: true)
        end)

      assert log =~ "security.#{type}"
      refute log =~ "between us"
      assert {:ok, [_signal]} = Signals.recent(category: :security, type: type)
    end

    refute_received :plain_sink_called
  end

  test "a host without such a sink is told apart from one whose store fails" do
    log =
      capture_log(fn ->
        assert {:error, :restricted_durable_encryption_unavailable} =
                 Signals.durable_emit(:security, :approval_granted, %{secret: "between us"})
      end)

    refute log =~ "between us"
    refute_received :plain_sink_called
    assert {:ok, [_signal]} = Signals.recent(category: :security, type: :approval_granted)
  end

  test "other categories do not go to the protecting sink" do
    Testing.put(:restricted_sink_module, Recording)
    assert :ok = Signals.durable_emit(:activity, :done, %{}, stream_id: "activity:1")
    assert_received :plain_sink_called
    refute_received {:restricted, _, _, _, _}
  end
end
