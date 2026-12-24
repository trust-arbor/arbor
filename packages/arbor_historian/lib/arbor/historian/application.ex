defmodule Arbor.Historian.Application do
  @moduledoc """
  Supervisor for the Historian subsystem.

  Starts:
  1. Persistence.EventLog.ETS - Disposable in-memory projection for fast queries
  2. StreamRegistry - Tracks stream metadata
  3. AppendQueue - Lets the writers of the durable log take turns
  4. SecurityEventGaps - Records security events that could not be stored

  ## Boot behavior

  The ETS child starts empty in projection mode. It never replays durable
  payloads, metadata, or identities during startup. QueryEngine reads fall
  through to the durable backend when projected rows are absent.
  """

  use Application

  alias Arbor.Historian.Ports.Observation

  @impl true
  def start(_type, _args) do
    children =
      if Application.get_env(:arbor_historian, :start_children, true) do
        [
          {Arbor.Persistence.EventLog.ETS, name: Arbor.Historian.EventLog.ETS, mode: :projection},
          {Arbor.Historian.StreamRegistry, name: Arbor.Historian.StreamRegistry},
          {Arbor.Historian.AppendQueue, []},
          {Arbor.Historian.SecurityEventGaps, []},
          {Arbor.Historian.AuthorityAuditPuller, []}
        ]
      else
        []
      end

    opts = [strategy: :one_for_one, name: Arbor.Historian.Supervisor]

    case Supervisor.start_link(children, opts) do
      {:ok, pid} ->
        if children != [] do
          emit_started()
          {:ok, pid}
        else
          {:ok, pid}
        end

      error ->
        error
    end
  end

  if Mix.env() == :test do
    @doc false
    def audit_puller_test_spec(opts), do: Arbor.Historian.AuthorityAuditPuller.child_spec(opts)
  end

  defp emit_started do
    Observation.emit(:historian, :started, %{})
  end
end
