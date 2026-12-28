defmodule Arbor.Memory.Intents do
  @moduledoc """
  Inspect and settle interrupted agent-global intents.

  A locked intent was taken for execution but has no stored outcome yet.
  Blocking prevents it from being locked or routed again; completed intents
  cannot be reopened. Reads and writes use the authoritative intent store and
  retain its validation, unavailable-store, and unknown-commit results.
  """

  alias Arbor.Contracts.Memory.Intent
  alias Arbor.Memory.IntentStore

  @doc "Return locked intents with their status, including the lock timestamp."
  @spec locked_intents(String.t()) ::
          {:ok, [{Intent.t(), map()}]} | {:error, :store_unavailable | :invalid_request}
  defdelegate locked_intents(agent_id), to: IntentStore

  @doc """
  Block an intent without retrying it or reopening a completed intent.

  The reason must be valid UTF-8 and no larger than 4 KiB. An unknown commit
  result does not prove the write failed; callers keep their pending outcome
  until the store can acknowledge it.
  """
  @spec block_intent(String.t(), String.t(), String.t()) ::
          :ok
          | {:error,
             :invalid_request
             | :not_found
             | :intent_terminal
             | :store_unavailable
             | :commit_outcome_unknown}
  defdelegate block_intent(agent_id, intent_id, reason), to: IntentStore
end
