defmodule Arbor.Persistence.EventLog.Snapshots do
  @moduledoc """
  Supervision and on-demand capture for EventLog.ETS snapshots.

  `child_spec/1` returns the worker's child specification. The worker keeps
  its existing module identity and receives the options unchanged.
  """

  alias Arbor.Persistence.EventLog.Snapshotter

  @doc "Return the snapshot worker child specification with the supplied options."
  @spec child_spec(keyword()) :: Supervisor.child_spec()
  def child_spec(opts) when is_list(opts), do: Snapshotter.child_spec(opts)

  @doc "Request a snapshot from the default or named worker."
  @spec take(GenServer.server()) :: :ok | {:error, term()}
  def take(server \\ Snapshotter), do: Snapshotter.snapshot_now(server)
end
