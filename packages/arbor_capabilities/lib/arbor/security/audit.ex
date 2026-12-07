defmodule Arbor.Security.Audit do
  @moduledoc """
  Read persisted security events through the host's event-log adapter.

  The four query operations return `{:ok, events}` or the adapter's error.
  An unconfigured adapter returns `{:error, :event_log_unavailable}`.
  Event recording belongs to Security's authority operations and is not part
  of this query interface.

  This event history is separate from the capability mutation audit journal.
  """

  alias Arbor.Security.Events

  @doc "Read security event history with optional `:limit`, `:from` and `:direction`."
  @spec get_history(keyword()) :: {:ok, list()} | {:error, term()}
  def get_history(opts \\ []), do: Events.get_history(opts)

  @doc "Read events of one type, with the same options as `get_history/1`."
  @spec get_by_type(atom(), keyword()) :: {:ok, list()} | {:error, term()}
  def get_by_type(event_type, opts \\ []), do: Events.get_by_type(event_type, opts)

  @doc "Read events for a principal or agent ID."
  @spec get_for_principal(String.t(), keyword()) :: {:ok, list()} | {:error, term()}
  def get_for_principal(principal_id, opts \\ []),
    do: Events.get_for_principal(principal_id, opts)

  @doc "Read up to `limit` recent events in chronological order."
  @spec get_recent(non_neg_integer()) :: {:ok, list()} | {:error, term()}
  def get_recent(limit \\ 20), do: Events.get_recent(limit)
end
