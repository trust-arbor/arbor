defmodule Arbor.Agent.Executor.DeliverySecurityRegressionTest do
  @moduledoc """
  M0 security regressions from the 2026-10-07 mind/body review
  (.arbor/decisions/2026-10-07-mind-body-sensorium.md).

  Intent delivery to the Executor is at-least-once:
  `ExecutorIntegration.route_pending_intentions/2` re-routes any IntentStore
  lock older than 60 s, including intents the Executor has parked for human
  approval (up to 15 min) and acts that are still running.

    * D4 — a re-delivered parked intent was re-authorized, hit
      `:still_requires_approval`, and was failed; the human's answer to the
      original approval request was then discarded. A re-delivered finished
      intent was executed again.
    * D5 — refused intents were failed back to `:pending` and retried
      automatically; an unauthorized sender could mutate a stored intent by
      reusing its id.

  The authorizer stub behaves like `Arbor.Trust.authorize/4` for an
  `:ask`-gated resource: it answers `:pending_approval` (with a fresh request
  id per call) until the test marks the action approved, then `:authorized`.
  """

  use ExUnit.Case, async: false

  @moduletag :fast

  alias Arbor.Actions.SessionGoals.StoreDecompositions
  alias Arbor.Actions.SessionLlm.BuildPrompt
  alias Arbor.Agent.{Executor, ExecutorIntegration}
  alias Arbor.Contracts.Memory.{Intent, Percept}
  alias Arbor.Memory
  alias Arbor.Memory.IntentStore

  @mode_key {__MODULE__, :auth_mode}
  @calls_key {__MODULE__, :auth_calls}
  @parent_key {__MODULE__, :parent}

  defmodule TrustLikeAuthorizer do
    alias Arbor.Agent.Executor.DeliverySecurityRegressionTest, as: T

    def authorize(_agent_id, _resource, _action, _opts) do
      calls = :persistent_term.get(T.calls_key(), 0) + 1
      :persistent_term.put(T.calls_key(), calls)

      case :persistent_term.get(T.mode_key(), :ask_until_approved) do
        :ask_until_approved -> {:ok, :pending_approval, "irq_delivery_#{calls}"}
        :approved -> {:ok, :authorized}
        {:deny, reason} -> {:error, reason}
      end
    end
  end

  defmodule HeldComms do
    alias Arbor.Agent.Executor.DeliverySecurityRegressionTest, as: T

    # Parks the approval waiter until the test releases it.
    def await_interaction_response(request_id, _agent_id, _opts) do
      send(:persistent_term.get(T.parent_key()), {:waiter, self(), request_id})

      receive do
        {:release, result} -> result
      after
        5_000 -> {:error, :timeout}
      end
    end
  end

  def mode_key, do: @mode_key
  def calls_key, do: @calls_key
  def parent_key, do: @parent_key

  setup do
    original_authorizer = Application.get_env(:arbor_agent, :executor_authorizer)
    original_await = Application.get_env(:arbor_agent, :executor_interaction_await)

    Application.put_env(:arbor_agent, :executor_authorizer, TrustLikeAuthorizer)
    Application.put_env(:arbor_agent, :executor_interaction_await, HeldComms)
    :persistent_term.put(@parent_key, self())
    :persistent_term.put(@mode_key, :ask_until_approved)
    :persistent_term.put(@calls_key, 0)

    agent_id = "agent_m0_delivery_#{System.unique_integer([:positive])}"

    on_exit(fn ->
      Executor.stop(agent_id)
      IntentStore.clear(agent_id)
      restore_env(:executor_authorizer, original_authorizer)
      restore_env(:executor_interaction_await, original_await)
      for key <- [@mode_key, @calls_key, @parent_key], do: :persistent_term.erase(key)
    end)

    {:ok, agent_id: agent_id}
  end

  test "security regression: re-delivering a parked intent neither fails it nor discards the human's approval",
       %{agent_id: agent_id} do
    {:ok, _pid} = Executor.start(agent_id, approval_timeout_ms: 5_000)
    intent = act_intent("int_m0_parked")

    assert :ok = Executor.execute(agent_id, intent)
    assert_receive {:waiter, waiter, "irq_delivery_1"}, 1_000
    await_stats(agent_id, &(&1.awaiting_count == 1))

    # The stale-lock sweep re-routes the same intent while it is parked.
    assert :ok = Executor.execute(agent_id, intent)
    await_stats(agent_id, &(&1.stats.intents_received == 2))

    {:ok, parked} = Executor.status(agent_id)
    assert parked.awaiting_count == 1
    assert parked.stats.intents_blocked == 0
    refute_received {:waiter, _, _}, "duplicate delivery opened a second approval request"

    # The human approves the ORIGINAL request.
    :persistent_term.put(@mode_key, :approved)
    send(waiter, {:release, {:ok, :approved, %{}}})

    done = await_stats(agent_id, &(&1.awaiting_count == 0 and &1.stats.intents_executed == 1))
    assert done.stats.intents_blocked == 0
    # One authorize when parking, one after the approval — none for the duplicate.
    assert :persistent_term.get(@calls_key) == 2
  end

  test "security regression: re-delivering a completed store-managed intent does not execute it again",
       %{agent_id: agent_id} do
    :persistent_term.put(@mode_key, :approved)
    intent = store_locked_intent!(agent_id, "int_m0_completed")
    assert :ok = Arbor.Memory.Intents.complete_intent(agent_id, intent.id)

    {:ok, _pid} = Executor.start(agent_id)
    assert :ok = Executor.execute(agent_id, intent)
    status = await_stats(agent_id, &(&1.stats.intents_received == 1))

    assert status.stats.intents_executed == 0
    assert :persistent_term.get(@calls_key) == 0

    assert {:ok, _intent, %{status: :completed}} =
             Arbor.Memory.Intents.get_intent(agent_id, intent.id)
  end

  test "security regression: an intent dropped from the store while it ran does not run again",
       %{agent_id: agent_id} do
    :persistent_term.put(@mode_key, :approved)
    intent = store_locked_intent!(agent_id, "int_m0_dropped")

    {:ok, _pid} = Executor.start(agent_id)
    assert :ok = Executor.execute(agent_id, intent)
    await_stats(agent_id, &(&1.stats.intents_executed == 1))

    # The prune drops it once it is old. A second delivery from before can still wait here.
    IntentStore.clear(agent_id)
    assert :ok = Executor.execute(agent_id, intent)

    status = await_stats(agent_id, &(&1.stats.intents_received == 2))
    assert status.stats.intents_executed == 1
  end

  test "a locked store-managed intent is delivered (positive control)", %{agent_id: agent_id} do
    :persistent_term.put(@mode_key, :approved)
    intent = store_locked_intent!(agent_id, "int_m0_locked")

    {:ok, _pid} = Executor.start(agent_id)
    assert :ok = Executor.execute(agent_id, intent)

    await_stats(agent_id, &(&1.stats.intents_executed == 1))
    assert :persistent_term.get(@calls_key) == 1
  end

  test "security regression: a refused intent is blocked in the store, not re-queued for retry",
       %{agent_id: agent_id} do
    :persistent_term.put(@mode_key, {:deny, :unauthorized})
    intent = store_locked_intent!(agent_id, "int_m0_refused")

    {:ok, _pid} = Executor.start(agent_id)
    assert :ok = Executor.execute(agent_id, intent)
    await_stats(agent_id, &(&1.stats.intents_blocked == 1))

    assert {:ok, _intent, status} = Arbor.Memory.Intents.get_intent(agent_id, intent.id)
    assert status.status == :blocked
    assert status.retry_count == 0

    refute Enum.any?(Arbor.Memory.Intents.pending_intentions(agent_id), fn {i, _} ->
             i.id == intent.id
           end)
  end

  test "an oversized refusal reason still blocks the intent", %{agent_id: agent_id} do
    :persistent_term.put(@mode_key, {:deny, {:huge, String.duplicate("x", 10_000)}})
    intent = store_locked_intent!(agent_id, "int_m0_huge_reason")

    {:ok, _pid} = Executor.start(agent_id)
    assert :ok = Executor.execute(agent_id, intent)
    await_stats(agent_id, &(&1.stats.intents_blocked == 1))

    assert {:ok, _intent, %{status: :blocked}} =
             Arbor.Memory.Intents.get_intent(agent_id, intent.id)
  end

  test "security regression: an unauthorized sender cannot mutate a stored intent or prompt an approval",
       %{agent_id: agent_id} do
    stored = act_intent("int_m0_victim")
    assert {:ok, _} = Arbor.Memory.Intents.record_intent(agent_id, stored)

    forged = %{stored | metadata: %{source_agent: "agent_m0_intruder"}}

    {:ok, _pid} = Executor.start(agent_id)
    assert :ok = Executor.execute(agent_id, forged)
    await_stats(agent_id, &(&1.stats.intents_blocked == 1))

    assert {:ok, _intent, status} = Arbor.Memory.Intents.get_intent(agent_id, stored.id)
    assert status.status == :pending
    assert Map.get(status, :retry_count, 0) == 0
    # The forged intent never reached the authorizer (which can open approvals).
    assert :persistent_term.get(@calls_key) == 0
    refute_received {:waiter, _, _}

    # The mind reads the names of commands. This one was chosen by a stranger.
    assert [%Percept{outcome: :blocked, data: data}] =
             Arbor.Memory.Intents.recent_percepts(agent_id, [])

    refute Map.has_key?(data, "action_type")
  end

  test "security regression: a stranger's command does not cancel a waiting one with its ID",
       %{agent_id: agent_id} do
    {:ok, _pid} = Executor.start(agent_id)
    intent = store_locked_intent!(agent_id, "int_m0_waiting")
    assert :ok = Executor.execute(agent_id, intent)
    assert_receive {:waiter, waiter, _request_id}, 1_000

    forged = %{intent | metadata: %{source_agent: "agent_m0_intruder"}}
    assert :ok = Executor.execute(agent_id, forged)
    assert %{awaiting_count: 1} = await_stats(agent_id, &(&1.stats.intents_blocked == 1))

    # Nor does the refusal count as its result.
    assert [%{outcome: :blocked, intent_id: nil}, _waiting] =
             Arbor.Memory.Intents.recent_percepts(agent_id, [])

    assert {:ok, %{outcome: :partial}} =
             Memory.GoalIntentOps.get_percept_for_intent(agent_id, intent.id)

    :persistent_term.put(@mode_key, :approved)
    send(waiter, {:release, {:ok, :approved, %{}}})
    await_stats(agent_id, &(&1.stats.intents_executed == 1))
  end

  test "security regression: of an answer the mind reads the decision and the note, nothing else",
       %{agent_id: agent_id} do
    {:ok, _pid} = Executor.start(agent_id)

    signal = %{channel: :signal, raw: "DENY irq_delivery_1", from: "+15550100"}
    dashboard = %{decision: :rework, note: "use the other file", actor: "human_1"}

    for {{result, words}, n} <-
          Enum.with_index(
            [
              {{:ok, :rejected, signal}, "a person refused it"},
              {{:ok, :rejected, dashboard}, "a person refused it: use the other file"},
              {{:error, :timeout}, "no answer came in time"},
              {{:error, {:await_failed, signal}}, "no answer can come any more"}
            ],
            1
          ) do
      intent = store_locked_intent!(agent_id, "int_m0_refused_#{n}")
      assert :ok = Executor.execute(agent_id, intent)
      assert_receive {:waiter, waiter, _request_id}, 1_000
      send(waiter, {:release, result})
      await_stats(agent_id, &(&1.stats.intents_blocked == n))

      reason = inspect({:approval_denied, words})

      assert [%Percept{outcome: :blocked} = percept | _] =
               Arbor.Memory.Intents.recent_percepts(agent_id, [])

      assert percept.data["reason"] == reason
      assert heartbeat_prompt([percept]) =~ "- park_probe_unknown_action: blocked (#{reason})\n"

      assert {:ok, _intent, %{status: :blocked, last_failure_reason: "blocked: " <> ^reason}} =
               Arbor.Memory.Intents.get_intent(agent_id, intent.id)
    end
  end

  test "a refusal of a stranger's command is not remembered for its ID",
       %{agent_id: agent_id} do
    :persistent_term.put(@mode_key, :approved)
    intent = store_locked_intent!(agent_id, "int_m0_same_id")
    forged = %{intent | metadata: %{source_agent: "agent_m0_intruder"}}

    {:ok, _pid} = Executor.start(agent_id)

    without_intent_store(fn ->
      assert :ok = Executor.execute(agent_id, forged)
      await_stats(agent_id, &(&1.stats.intents_blocked == 1))
    end)

    assert :ok = Executor.execute(agent_id, intent)
    await_stats(agent_id, &(&1.stats.intents_executed == 1))
  end

  test "security regression: an agent that was stopped does not run its old commands", %{
    agent_id: agent_id
  } do
    two_hours_ago = DateTime.add(DateTime.utc_now(), -2, :hour)

    for {id, created_at} <- [{"int_old", two_hours_ago}, {"int_new", DateTime.utc_now()}] do
      intent = %{act_intent(id) | created_at: created_at}
      assert {:ok, _} = Arbor.Memory.Intents.record_intent(agent_id, intent)
    end

    assert ExecutorIntegration.route_pending_intentions(agent_id) == ["int_new"]
    assert {:error, :not_found} = Arbor.Memory.Intents.get_intent(agent_id, "int_old")
  end

  test "security regression: an old command that ran when the agent was stopped does not run again",
       %{agent_id: agent_id} do
    two_hours_ago = DateTime.add(DateTime.utc_now(), -2, :hour)
    store_locked_intent!(agent_id, "int_old", two_hours_ago)
    store_locked_intent!(agent_id, "int_interrupted", DateTime.utc_now())
    Process.sleep(5)

    # Both locks are stale. Only the new command is recovered.
    opts = [stale_timeout_ms: 1]
    assert ExecutorIntegration.route_pending_intentions(agent_id, opts) == ["int_interrupted"]

    # It may still be running, so it stays known: a second delivery must find its result.
    assert {:ok, _intent, %{status: :locked}} =
             Arbor.Memory.Intents.get_intent(agent_id, "int_old")

    assert [] = Arbor.Memory.Intents.pending_intentions(agent_id)
  end

  test "security regression: an old interrupted command does not keep out the next one like it",
       %{agent_id: agent_id} do
    old = store_locked_intent!(agent_id, "int_old", minutes_ago(120), "goal_1")
    store_locked_intent!(agent_id, "int_young", minutes_ago(2), "goal_1")

    {:ok, _pid} = Executor.start(agent_id, store_retry_ms: 5)
    await_stats(agent_id, &(&1.stats.intents_blocked == 1))

    # The mind hears that the result is unknown and can plan the command again.
    assert [%Percept{intent_id: "int_old", outcome: :blocked} = percept] =
             Arbor.Memory.Intents.recent_percepts(agent_id, [])

    assert %{"action_type" => "park_probe_unknown_action", "reason" => reason} = percept.data
    assert reason =~ "the result is unknown"

    prompt = heartbeat_prompt([percept])
    assert prompt =~ "- park_probe_unknown_action: blocked ("
    assert prompt =~ "the result is unknown"

    plan = %{"goal_id" => "goal_1", "intentions" => [%{"action" => to_string(old.action)}]}
    params = %{agent_id: agent_id, decompositions: [plan]}

    # The young one runs again by itself. Until then it stands for the same command.
    assert {:ok, _} = StoreDecompositions.run(params, %{})

    assert [%{id: "int_young"}] =
             Arbor.Memory.Intents.pending_intents_for_goal(agent_id, "goal_1")

    assert :ok = Arbor.Memory.Intents.complete_intent(agent_id, "int_young")
    assert {:ok, _} = StoreDecompositions.run(params, %{})
    assert [%{id: new_id}] = Arbor.Memory.Intents.pending_intents_for_goal(agent_id, "goal_1")
    refute new_id in ["int_old", "int_young"]
  end

  test "security regression: an interrupted command that gets too old to run again is blocked",
       %{agent_id: agent_id} do
    almost = DateTime.add(minutes_ago(30), 300, :millisecond)
    store_locked_intent!(agent_id, "int_almost", almost)
    without_intent_store(fn -> {:ok, _pid} = Executor.start(agent_id, store_retry_ms: 20) end)

    await_stats(agent_id, &(&1.stats.intents_blocked == 1))

    assert {:ok, _intent, %{status: :blocked}} =
             Arbor.Memory.Intents.get_intent(agent_id, "int_almost")
  end

  test "security regression: an old command is reported once while the store takes no changes",
       %{agent_id: agent_id} do
    store_locked_intent!(agent_id, "int_old", minutes_ago(120))
    # As long as this one is young, the Executor goes on looking for interrupted commands.
    store_locked_intent!(agent_id, "int_young", minutes_ago(2))

    with_read_only_store(fn ->
      {:ok, _pid} = Executor.start(agent_id, store_retry_ms: 5)
      await_stats(agent_id, &(&1.stats.intents_blocked == 1))
      Process.sleep(100)
      assert {:ok, %{stats: %{intents_blocked: 1}}} = Executor.status(agent_id)
    end)

    await_stats(agent_id, fn _status ->
      match?({:ok, _, %{status: :blocked}}, Arbor.Memory.Intents.get_intent(agent_id, "int_old"))
    end)

    assert [%Percept{intent_id: "int_old"}] = Arbor.Memory.Intents.recent_percepts(agent_id, [])
  end

  test "a command that the running Executor has taken is not called interrupted",
       %{agent_id: agent_id} do
    store_locked_intent!(agent_id, "int_interrupted", minutes_ago(120))
    without_intent_store(fn -> {:ok, _pid} = Executor.start(agent_id, store_retry_ms: 20) end)
    store_locked_intent!(agent_id, "int_running", minutes_ago(120))

    await_stats(agent_id, &(&1.stats.intents_blocked == 1))

    assert {:ok, [{%{id: "int_running"}, _status}]} =
             Arbor.Memory.Intents.locked_intents(agent_id)
  end

  test "security regression: a command whose success could not be stored does not run twice",
       %{agent_id: agent_id} do
    {:ok, _pid} = Executor.start(agent_id, store_retry_ms: 100)
    intent = store_locked_intent!(agent_id, "int_success")
    assert :ok = Executor.execute(agent_id, intent)
    assert_receive {:waiter, waiter, _request_id}, 1_000
    await_stats(agent_id, &(&1.awaiting_count == 1))

    without_intent_store(fn ->
      :persistent_term.put(@mode_key, :approved)
      send(waiter, {:release, {:ok, :approved, %{}}})
      await_stats(agent_id, &(&1.stats.intents_executed == 1))
    end)

    # It is still locked, so the stale-lock sweep delivers it again.
    assert {:ok, _intent, %{status: :locked}} =
             Arbor.Memory.Intents.get_intent(agent_id, intent.id)

    assert :ok = Executor.execute(agent_id, intent)
    status = await_stats(agent_id, &(&1.stats.intents_dropped == 1))
    assert status.stats.intents_executed == 1

    await_stats(agent_id, fn _status ->
      match?(
        {:ok, _, %{status: :completed}},
        Arbor.Memory.Intents.get_intent(agent_id, intent.id)
      )
    end)

    # The mind hears of it too, and which command it was.
    assert [%Percept{outcome: :success} = done, %Percept{outcome: :partial} = parked] =
             Arbor.Memory.Intents.recent_percepts(agent_id, [])

    assert %{"action_type" => "park_probe_unknown_action"} = done.data
    prompt = heartbeat_prompt([done, parked])
    assert prompt =~ "- park_probe_unknown_action: success\n"
    assert prompt =~ "- park_probe_unknown_action: partial (a person was asked to approve it)\n"
  end

  # As the heartbeat hands them over.
  defp heartbeat_prompt(percepts) do
    percepts = for p <- percepts, do: %{"outcome" => to_string(p.outcome), "data" => p.data}

    assert {:ok, %{heartbeat_prompt: prompt}} =
             BuildPrompt.run(%{mode: "heartbeat", recent_percepts: percepts}, %{})

    prompt
  end

  # Like a store that is restarting: nobody has its name.
  defp without_intent_store(fun) do
    pid = Process.whereis(IntentStore)
    true = Process.unregister(IntentStore)

    try do
      fun.()
    after
      Process.register(pid, IntentStore)
    end
  end

  # Reads go on, and no change is stored.
  defp with_read_only_store(fun) do
    store = Process.whereis(IntentStore)

    without_intent_store(fn ->
      proxy = spawn_link(fn -> answer_reads(store) end)
      Process.register(proxy, IntentStore)

      try do
        fun.()
      after
        Process.unregister(IntentStore)
      end
    end)
  end

  defp answer_reads(store) do
    receive do
      {:"$gen_call", from, message} when elem(message, 0) == :compat_read ->
        GenServer.reply(from, GenServer.call(store, message))

      {:"$gen_call", from, _change} ->
        GenServer.reply(from, {:error, :store_unavailable})
    end

    answer_reads(store)
  end

  defp minutes_ago(minutes), do: DateTime.add(DateTime.utc_now(), -minutes, :minute)

  defp store_locked_intent!(agent_id, id, created_at \\ DateTime.utc_now(), goal_id \\ nil) do
    intent = %{act_intent(id) | created_at: created_at, goal_id: goal_id}
    assert {:ok, _} = Arbor.Memory.Intents.record_intent(agent_id, intent)
    assert {:ok, locked} = Arbor.Memory.Intents.lock_intent(agent_id, intent.id)
    locked
  end

  defp act_intent(id) do
    Intent.action(:park_probe_unknown_action, %{path: "/tmp/m0"},
      id: id,
      created_at: DateTime.utc_now()
    )
  end

  defp await_stats(agent_id, ready?, timeout_ms \\ 1_000) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    await_stats_loop(agent_id, ready?, deadline)
  end

  defp await_stats_loop(agent_id, ready?, deadline) do
    {:ok, status} = Executor.status(agent_id)

    cond do
      ready?.(status) ->
        status

      System.monotonic_time(:millisecond) >= deadline ->
        flunk("timed out waiting for executor state; last status: #{inspect(status)}")

      true ->
        Process.sleep(10)
        await_stats_loop(agent_id, ready?, deadline)
    end
  end

  defp restore_env(key, nil), do: Application.delete_env(:arbor_agent, key)
  defp restore_env(key, value), do: Application.put_env(:arbor_agent, key, value)
end
