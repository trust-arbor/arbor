defmodule Arbor.Actions.Support.ApprovalObservation do
  @moduledoc """
  Stands in for the store that keeps what Trust reports about approvals.

  Each report also goes to the test whose task made the call. `install!/1` decides how the
  store answers when an approval must not take effect without its record.
  """
  @behaviour Arbor.Trust.Contracts.Observation

  def install!(answer \\ :ok) do
    previous = Application.fetch_env(:arbor_trust, :observation)
    Application.put_env(:arbor_trust, :observation, __MODULE__)
    :persistent_term.put(__MODULE__, answer)

    ExUnit.Callbacks.on_exit(fn ->
      case previous do
        {:ok, provider} -> Application.put_env(:arbor_trust, :observation, provider)
        :error -> Application.delete_env(:arbor_trust, :observation)
      end
    end)
  end

  @impl true
  def emit(_category, type, data, opts) do
    for caller <- Process.get(:"$callers", []), do: send(caller, {:observed, type, data})
    if opts[:required], do: :persistent_term.get(__MODULE__), else: :ok
  end
end
