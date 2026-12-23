defmodule Arbor.Trust.ObservationDropSecurityRegressionTest do
  @moduledoc """
  Approval decisions and circuit-breaker trips leave the package through one
  optional port. A configured provider that failed used to lose them without a
  trace, which looks the same as nothing having happened.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Arbor.Trust.Observation

  @moduletag :fast

  @dropped [:arbor, :trust, :observation, :dropped]
  @marker "marker-that-must-not-be-reported"

  defmodule Accepts do
    def emit(category, type, data, opts) do
      send(Keyword.fetch!(opts, :test_pid), {:observed, category, type, data})
      :ok
    end
  end

  defmodule ReturnsError do
    def emit(_category, _type, data, _opts), do: {:error, {:rejected, data}}
  end

  defmodule ReturnsBareError do
    def emit(_category, _type, _data, _opts), do: :error
  end

  defmodule Raises do
    def emit(_category, _type, data, _opts), do: raise("cannot store #{inspect(data)}")
  end

  defmodule Exits do
    def emit(_category, _type, data, _opts), do: exit({:timeout, data})
  end

  defmodule Throws do
    def emit(_category, _type, data, _opts), do: throw(data)
  end

  defmodule WithoutEmit do
    def something_else, do: :ok
  end

  defmodule Flooded do
    def emit(_category, _type, _data, _opts), do: {:error, :down}
  end

  setup do
    previous = Application.fetch_env(:arbor_trust, :observation)
    handler = {__MODULE__, make_ref()}
    :ok = :telemetry.attach(handler, @dropped, &__MODULE__.forward_drop/4, self())

    # The once-a-minute clocks outlive a test, and would silence a second run.
    for {{Observation, _provider, _reason} = key, _clock} <- :persistent_term.get(),
        do: :persistent_term.erase(key)

    on_exit(fn ->
      :telemetry.detach(handler)

      case previous do
        {:ok, provider} -> Application.put_env(:arbor_trust, :observation, provider)
        :error -> Application.delete_env(:arbor_trust, :observation)
      end
    end)
  end

  # Handlers run in the emitting process, so a drop elsewhere is not forwarded.
  def forward_drop(_event, measurements, metadata, test_pid) do
    if self() == test_pid, do: send(test_pid, {:dropped, measurements, metadata})
  end

  for {label, provider, reason} <- [
        {"returns {:error, _}", ReturnsError, :provider_error},
        {"returns :error", ReturnsBareError, :provider_error},
        {"raises", Raises, :provider_raised},
        {"exits", Exits, :provider_raised},
        {"throws", Throws, :provider_raised},
        {"does not export emit/4", WithoutEmit, :provider_unavailable},
        {"is not loadable", Arbor.Trust.NoSuchObservationProvider, :provider_unavailable},
        {"is not a module", true, :provider_unavailable}
      ] do
    test "security regression: an event is not lost silently when the provider #{label}" do
      provider = unquote(provider)
      reason = unquote(reason)
      Application.put_env(:arbor_trust, :observation, provider)

      log = emit_and_capture(:approval_denied)

      assert_received {:dropped, %{count: 1}, metadata}

      assert metadata == %{
               provider: provider,
               reason: reason,
               category: :security,
               type: :approval_denied
             }

      assert log =~ "dropped :security/:approval_denied: #{reason}"
      refute log =~ @marker
    end
  end

  test "security regression: a configured value of any other shape is reported, not its content" do
    Application.put_env(:arbor_trust, :observation, {Accepts, @marker})

    log = emit_and_capture(:approval_denied)

    assert_received {:dropped, %{count: 1}, %{provider: :not_a_module} = metadata}
    assert metadata.reason == :provider_unavailable
    assert log =~ "provider_unavailable"
    refute log =~ @marker
  end

  test "every loss is counted, and the log gets one line for each reason" do
    Application.put_env(:arbor_trust, :observation, Flooded)

    log =
      capture_log(fn ->
        for _ <- 1..50, do: assert(:ok = Observation.emit(:trust, :profile_changed, %{}))
      end)

    for _ <- 1..50, do: assert_received({:dropped, %{count: 1}, _metadata})
    refute_received {:dropped, _measurements, _metadata}
    assert length(String.split(log, "Trust observation dropped")) == 2
  end

  test "a provider that takes the event gets it whole, and nothing is reported" do
    Application.put_env(:arbor_trust, :observation, Accepts)

    log = emit_and_capture(:approval_auto)

    assert_received {:observed, :security, :approval_auto, %{principal_id: @marker}}
    refute_received {:dropped, _measurements, _metadata}
    refute log =~ "Trust observation dropped"
  end

  test "without a provider nothing is reported" do
    Application.put_env(:arbor_trust, :observation, nil)

    log = emit_and_capture(:approval_auto)

    refute_received {:dropped, _measurements, _metadata}
    refute log =~ "Trust observation dropped"
  end

  defp emit_and_capture(type) do
    capture_log(fn ->
      assert :ok =
               Observation.emit(:security, type, %{principal_id: @marker}, test_pid: self())
    end)
  end
end
