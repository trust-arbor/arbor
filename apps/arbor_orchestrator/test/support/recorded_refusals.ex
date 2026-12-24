defmodule Arbor.Orchestrator.TestSupport.RecordedRefusals do
  @moduledoc """
  Stands in for the log of security events and tells the test what was refused.
  """
  @behaviour Arbor.Security.Contracts.EventLogAdapter

  def install! do
    previous = Application.fetch_env(:arbor_capabilities, :event_log_adapter)
    :persistent_term.put(__MODULE__, self())
    Application.put_env(:arbor_capabilities, :event_log_adapter, __MODULE__)

    ExUnit.Callbacks.on_exit(fn ->
      case previous do
        {:ok, adapter} -> Application.put_env(:arbor_capabilities, :event_log_adapter, adapter)
        :error -> Application.delete_env(:arbor_capabilities, :event_log_adapter)
      end
    end)
  end

  @doc "What was refused since the last call, as `{principal, resource, reason}`."
  def take do
    receive do
      {__MODULE__, refused} -> [refused | take()]
    after
      0 -> []
    end
  end

  @impl true
  def persist_security_event(:authorization_denied, data) do
    refused = {data.principal_id, data.resource_uri, data.reason}
    send(:persistent_term.get(__MODULE__), {__MODULE__, refused})
    :ok
  end

  def persist_security_event(_type, _data), do: :ok

  @impl true
  def read_security_events(_opts), do: {:ok, []}
end
