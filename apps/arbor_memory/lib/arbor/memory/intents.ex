defmodule Arbor.Memory.Intents do
  @moduledoc """
  Record, route, and settle agent intents and their outcome percepts.

  Recording persists an item; emitting delivers it through the bridge. These
  are separate operations. Stored intents follow a pending, locked, and
  acknowledged lifecycle. Failures retain the store's retry count and retry
  limit; completed or blocked intents cannot be reopened for execution.

  Reads and writes use the authoritative intent store. Compatibility list
  reads return an empty list on invalid input or store unavailability; tagged
  reads and mutations retain validation, unavailable-store, and unknown-commit
  errors. An unknown commit is not proof that the write failed.

  Subscriptions deliver typed `Intent` or `Percept` values for one agent.
  Keep the returned subscription ID and close it with `unsubscribe/1`.
  Bridge calls retain `{:error, :signals_not_available}` when Signals cannot
  be loaded. Subscription and cleanup errors from the transport pass through.
  """

  alias Arbor.Contracts.Memory.{Intent, Percept}
  alias Arbor.Memory.{Bridge, IntentStore}

  @type mutation_error :: :invalid_request | :store_unavailable | :commit_outcome_unknown

  @doc "Record an intent in the agent's bounded history, retaining its validation and write result."
  @spec record_intent(String.t(), Intent.t()) ::
          {:ok, Intent.t()} | {:error, mutation_error() | :invalid_payload}
  defdelegate record_intent(agent_id, intent), to: IntentStore

  @doc """
  Return recent intents, newest first. Options are `:limit` (default 10),
  `:type`, and `:since` (a DateTime). Invalid or unavailable reads return `[]`.
  """
  @spec recent_intents(String.t(), keyword()) :: [Intent.t()]
  defdelegate recent_intents(agent_id, opts), to: IntentStore

  @doc """
  Record an outcome percept in the agent's bounded history. The store keeps a
  bounded excerpt when its data cannot be stored as a bounded JSON payload.
  """
  @spec record_percept(String.t(), Percept.t()) ::
          {:ok, Percept.t()} | {:error, mutation_error() | :invalid_payload}
  defdelegate record_percept(agent_id, percept), to: IntentStore

  @doc """
  Return recent percepts, newest first. Options are `:limit` (default 10),
  `:type`, and `:since` (a DateTime). Invalid or unavailable reads return `[]`.
  """
  @spec recent_percepts(String.t(), keyword()) :: [Percept.t()]
  defdelegate recent_percepts(agent_id, opts), to: IntentStore

  @doc "Return the goal's routable intents, or `[]` for an invalid or unavailable read."
  @spec pending_intents_for_goal(String.t(), String.t()) :: [Intent.t()]
  defdelegate pending_intents_for_goal(agent_id, goal_id), to: IntentStore

  @doc "Return an intent with its authoritative lifecycle status."
  @spec get_intent(String.t(), String.t()) ::
          {:ok, Intent.t(), map()} | {:error, :invalid_request | :not_found | :store_unavailable}
  defdelegate get_intent(agent_id, intent_id), to: IntentStore

  @doc """
  Return pending intents with status, sorted by urgency. Options are `:limit`
  and `:max_retries` (default 5). Invalid or unavailable reads return `[]`.
  """
  @spec pending_intentions(String.t()) :: [{Intent.t(), map()}]
  defdelegate pending_intentions(agent_id), to: IntentStore

  @doc "Return pending intents with explicit limit/retry options."
  @spec pending_intentions(String.t(), keyword()) :: [{Intent.t(), map()}]
  defdelegate pending_intentions(agent_id, opts), to: IntentStore

  @doc "Lock a pending intent for execution; already locked or terminal intents are not lockable."
  @spec lock_intent(String.t(), String.t()) ::
          {:ok, Intent.t()} | {:error, mutation_error() | :not_found | :not_lockable}
  defdelegate lock_intent(agent_id, intent_id), to: IntentStore

  @doc "Acknowledge completion as a terminal state."
  @spec complete_intent(String.t(), String.t()) ::
          :ok | {:error, mutation_error() | :not_found}
  defdelegate complete_intent(agent_id, intent_id), to: IntentStore

  @doc """
  Increment the failure count and return the intent to pending, or block it
  when automatic retries are exhausted. Never reopen a completed or blocked intent.
  """
  @spec fail_intent(String.t(), String.t(), String.t()) ::
          {:ok, non_neg_integer()} | {:error, mutation_error() | :not_found | :intent_terminal}
  defdelegate fail_intent(agent_id, intent_id, reason), to: IntentStore

  @doc """
  Unlock intents whose locks exceed `timeout_ms`, except those created more
  than `max_age_ms` ago. Use `:infinity` to omit the creation-age limit.
  Returns the number unlocked or the store's admission/error result.
  """
  @spec unlock_stale_intents(String.t(), pos_integer(), pos_integer() | :infinity) ::
          non_neg_integer() | {:error, mutation_error()}
  defdelegate unlock_stale_intents(agent_id, timeout_ms, max_age_ms), to: IntentStore

  @doc """
  Prune stale intents, returning the count or store error. Pending age starts
  at creation; blocked age starts at the block timestamp when present,
  otherwise creation. Locked intents go when their lock is more than a day old.
  """
  @spec prune_stale_intents(String.t(), pos_integer()) ::
          non_neg_integer() | {:error, mutation_error()}
  defdelegate prune_stale_intents(agent_id, max_age_ms), to: IntentStore, as: :prune_stale

  @doc "Emit an intent for the agent without recording it."
  @spec emit_intent(String.t(), Intent.t()) :: :ok | {:error, :signals_not_available}
  defdelegate emit_intent(agent_id, intent), to: Bridge

  @doc "Emit an outcome percept for the agent without recording it."
  @spec emit_percept(String.t(), Percept.t()) :: :ok | {:error, :signals_not_available}
  defdelegate emit_percept(agent_id, percept), to: Bridge

  @doc "Subscribe to typed intent values for one agent; retain the ID for `unsubscribe/1`."
  @spec subscribe_to_intents(String.t(), (Intent.t() -> term())) ::
          {:ok, String.t()} | {:error, term()}
  defdelegate subscribe_to_intents(agent_id, handler), to: Bridge

  @doc "Subscribe to typed percept values for one agent; retain the ID for `unsubscribe/1`."
  @spec subscribe_to_percepts(String.t(), (Percept.t() -> term())) ::
          {:ok, String.t()} | {:error, term()}
  defdelegate subscribe_to_percepts(agent_id, handler), to: Bridge

  @doc "Close an intent or percept subscription, retaining transport errors such as `:not_found`."
  @spec unsubscribe(String.t()) :: :ok | {:error, term()}
  defdelegate unsubscribe(subscription_id), to: Bridge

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
