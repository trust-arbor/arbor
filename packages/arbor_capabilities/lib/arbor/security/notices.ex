defmodule Arbor.Security.Notices do
  @moduledoc """
  Local authority for native conversation notice publication.

  A live session or heartbeat owner opens a source with its signing authority,
  delegates one worker, and passes the one-use bootstrap to that worker. The
  worker claims it before handling notice data. Its opaque custody remains in
  worker-private storage and is never a transferable publication credential.

  The worker prepares and activates a publication, then reads the exact scope
  and value. A store calls `authorize_commit/2` before writing, or
  `mark_reconciled/2` when it has verified an existing write. Both require the
  claimed worker and exact active scope and value. `finish/2` retires a known
  result; an uncertain result keeps the reservation uncertain so a later worker
  cannot blindly replay it. `discard/0` has the same conservative behavior
  during a write. Call `close_worker/0` when the worker exits.

  A profile mutation owner can use `begin_profile_mutation/1` and
  `finish_profile_mutation/1` to fence native sources while changing a profile.
  Invalid, unavailable, or stale authority is denied by the private broker.
  """

  alias Arbor.Security.{NativeConversationNotices, NativeNoticeBroker}

  @type failure :: {:error, term()}

  @doc "Begins an owner-bound profile mutation and returns its fencing ticket."
  @spec begin_profile_mutation(term()) :: {:ok, reference()} | failure()
  defdelegate begin_profile_mutation(principal), to: NativeNoticeBroker

  @doc "Finishes the profile mutation identified by the caller's ticket."
  @spec finish_profile_mutation(reference()) :: :ok | failure()
  defdelegate finish_profile_mutation(ticket), to: NativeNoticeBroker

  @doc "Opens a source from the calling owner's session or heartbeat authority."
  @spec open_source(term()) :: {:ok, reference()} | failure()
  defdelegate open_source(authority), to: NativeConversationNotices

  @doc "Delegates a source to one live local worker and returns a one-use bootstrap."
  @spec delegate_worker(reference(), pid()) :: {:ok, reference()} | failure()
  defdelegate delegate_worker(source, worker), to: NativeConversationNotices

  @doc "Claims a bootstrap in the designated worker before notice processing."
  @spec claim_worker(reference()) :: :ok | failure()
  defdelegate claim_worker(bootstrap), to: NativeConversationNotices

  @doc "Returns the authorization resource for a claimed worker's notice."
  @spec resource(map()) :: {:ok, String.t()} | failure()
  defdelegate resource(params), to: NativeConversationNotices

  @doc "Prepares one notice from parameters and source taints."
  @spec prepare(map(), term()) :: {:ok, map()} | failure()
  defdelegate prepare(params, taints), to: NativeConversationNotices

  @doc "Activates a prepared notice while its source and capability remain live."
  @spec activate(reference()) :: :ok | failure()
  defdelegate activate(prepared), to: NativeConversationNotices

  @doc "Reads the exact scope and value of the worker's active notice."
  @spec value(map()) :: {:ok, %{scope: map(), value: map()}} | failure()
  defdelegate value(params), to: NativeConversationNotices, as: :peek

  @doc "Consumes the active capability and authorizes the exact store commit."
  @spec authorize_commit(map(), map()) :: :ok | failure()
  defdelegate authorize_commit(scope, value), to: NativeConversationNotices, as: :consume_value

  @doc "Marks an exact active notice reconciled after a store verifies an existing write."
  @spec mark_reconciled(map(), map()) :: :ok | failure()
  defdelegate mark_reconciled(scope, value), to: NativeConversationNotices, as: :reconcile_value

  @doc "Retires a publication after a stored, refused, or uncertain outcome."
  @spec finish(map(), :stored | :refused | :uncertain) :: :ok | failure()
  defdelegate finish(params, outcome), to: NativeConversationNotices

  @doc "Closes the calling worker and clears its private custody."
  @spec close_worker() :: :ok | failure()
  defdelegate close_worker(), to: NativeConversationNotices

  @doc "Discards the current publication without permitting an uncertain replay."
  @spec discard() :: :ok | failure()
  defdelegate discard(), to: NativeConversationNotices
end
