defmodule Arbor.Signals.RedactionWarningTest do
  @moduledoc """
  A signal of a restricted category goes out without its content if that cannot be
  encrypted. The log says so, but not for each signal: there can be a hundred a second.
  """
  use Arbor.Signals.TestSupport.Case

  import ExUnit.CaptureLog

  alias Arbor.Signals
  alias Arbor.Signals.Config.Testing

  @moduletag :fast

  setup do
    Testing.isolate_namespace()
    Testing.put(:restricted_topics, [:security, :identity])
    Testing.delete(:crypto_module)
    Signals.Store.clear()

    # The clocks outlive a test, and would silence a second run.
    for {{Signals, :redacted, _category, _reason} = key, _clock} <- :persistent_term.get(),
        do: :persistent_term.erase(key)

    :ok
  end

  test "missing content is reported once a minute for each category" do
    log =
      capture_log(fn ->
        for _ <- 1..5,
            do: :ok = Signals.emit(:security, :authorization_granted, %{secret: "between us"})

        :ok = Signals.emit(:identity, :identity_registered, %{secret: "between us"})
      end)

    assert occurrences(log, "content of security.authorization_granted left out") == 1
    assert occurrences(log, "content of identity.identity_registered left out") == 1
    refute log =~ "between us"

    assert {:ok, signals} = Signals.query(category: :security)
    assert length(signals) == 5

    for signal <- signals,
        do: assert(%{__redacted__: true, reason: :encryption_failed} = signal.data)
  end

  defp occurrences(text, part), do: length(String.split(text, part)) - 1
end
