defmodule Arbor.Memory.IntentStoreTerminalStatusRegressionTest do
  @moduledoc """
  M0 regressions from the 2026-10-07 mind/body review
  (.arbor/decisions/2026-10-07-mind-body-sensorium.md):

    * D5 — `fail_intent/3` reopened completed intents, returned refused
      intents to `:pending` for automatic retry, and left retry-exhausted
      intents as hidden `:pending` zombies that stalled goal decomposition.
    * D8 — the store evicted live (non-completed) intents silently.
  """

  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Arbor.Contracts.Memory.{Intent, Percept}
  alias Arbor.Memory.IntentStore
  alias Arbor.Persistence.BufferedStore

  @moduletag :fast

  setup do
    start_supervised!(
      {BufferedStore, name: :arbor_memory_durable, backend: nil, write_mode: :sync}
    )

    agent_id = "terminal_status_agent_#{System.unique_integer([:positive])}"
    on_exit(fn -> IntentStore.clear(agent_id) end)
    %{agent_id: agent_id}
  end

  describe "fail_intent/3 never reopens a terminal intent" do
    test "regression: a late failure does not reopen a completed intent", %{agent_id: agent_id} do
      intent = record!(agent_id, goal_id: "goal_late_failure")
      assert {:ok, _} = IntentStore.lock_intent(agent_id, intent.id)
      assert :ok = IntentStore.complete_intent(agent_id, intent.id)

      assert {:error, :intent_terminal} = IntentStore.fail_intent(agent_id, intent.id, "late")

      assert status_of(agent_id, intent.id) == :completed
      refute routable?(agent_id, intent.id)
    end

    test "a failure does not reopen a blocked intent", %{agent_id: agent_id} do
      intent = record!(agent_id)
      assert :ok = IntentStore.block_intent(agent_id, intent.id, "blocked: :unauthorized")

      assert {:error, :intent_terminal} = IntentStore.fail_intent(agent_id, intent.id, "late")
      assert status_of(agent_id, intent.id) == :blocked
    end
  end

  describe "what cannot be read back" do
    # It was stored, and from then on all intents and percepts of the agent were unreadable.
    test "security regression: is not stored", %{agent_id: agent_id} do
      %{id: good} = record!(agent_id)

      for odd <- [
            [target: %{"path" => "/x"}],
            [reasoning: ["a", 1]],
            [goal_id: 5],
            [urgency: 0.9],
            [confidence: "high"]
          ] do
        intent = struct!(Intent.action(:file_read, %{}), odd)

        assert {odd, {:error, :invalid_payload}} ==
                 {odd, IntentStore.record_intent(agent_id, intent)}
      end

      percept = Percept.new(:action_result, :success, duration_ms: 1.5)
      assert {:error, :invalid_payload} = IntentStore.record_percept(agent_id, percept)
      assert [%{id: ^good}] = IntentStore.recent_intents(agent_id)
    end

    test "security regression: an odd or large result does not hide how a command ended",
         %{agent_id: agent_id} do
      large = %{content: "the beginning" <> String.duplicate("x", 300_000)}
      # It fits alone, and not into the record of the agent.
      many = %{rows: List.duplicate(List.duplicate(1, 254), 16)}
      planned = record!(agent_id)

      log =
        capture_log(fn ->
          for {data, excerpt} <- [
                {large, "the beginning"},
                {many, "%{rows: [[1, 1"},
                {["a", "list"], ~s(["a", "list"])},
                {%{pair: {:a, 1}}, "{:a, 1}"}
              ] do
            percept = Percept.new(:action_result, :success, intent_id: "int_1", data: data)
            assert {:ok, _} = IntentStore.record_percept(agent_id, percept)

            assert [%{outcome: :success, intent_id: "int_1", data: %{"excerpt" => stored}} | _] =
                     IntentStore.recent_percepts(agent_id)

            assert stored =~ excerpt
            assert byte_size(stored) <= 4_000
          end
        end)

      # What was there before is still there, and the log does not say otherwise.
      assert status_of(agent_id, planned.id) == :pending
      assert length(IntentStore.recent_percepts(agent_id)) == 4
      refute log =~ "evicted"
    end

    test "security regression: what is left of an odd result names the command",
         %{agent_id: agent_id} do
      data = %{
        :action_type => "file_read",
        :status => :awaiting_approval,
        "reason" => "no\xFF" <> String.duplicate("x", 5_000),
        :approval_id => %{odd: 1},
        :content => String.duplicate("x", 300_000)
      }

      percept = Percept.new(:action_result, :partial, data: data)
      assert {:ok, _} = IntentStore.record_percept(agent_id, percept)
      assert [%{data: stored}] = IntentStore.recent_percepts(agent_id)

      assert %{"action_type" => "file_read", "status" => "awaiting_approval"} = stored
      assert %{"reason" => "nox" <> _ = reason} = stored
      assert byte_size(reason) <= 4_096
      assert Enum.sort(Map.keys(stored)) == ["action_type", "excerpt", "reason", "status"]
    end

    test "security regression: a long or damaged error does not hide how a command ended",
         %{agent_id: agent_id} do
      for {error, stored} <- [
            {String.duplicate("x", 300_000), String.duplicate("x", 4_096)},
            {"cannot read caf\xE9 au lait", "cannot read caf au lait"}
          ] do
        percept = Percept.new(:action_result, :failure, error: error)
        assert {:ok, _} = IntentStore.record_percept(agent_id, percept)
        assert [%{outcome: :failure, error: ^stored} | _] = IntentStore.recent_percepts(agent_id)
      end
    end
  end

  describe "locked_intents/1" do
    test "lists only what an Executor has taken, with the time", %{agent_id: agent_id} do
      [_pending, locked, completed, blocked] = for _n <- 1..4, do: record!(agent_id)
      for intent <- [locked, completed, blocked], do: IntentStore.lock_intent(agent_id, intent.id)
      :ok = IntentStore.complete_intent(agent_id, completed.id)
      :ok = IntentStore.block_intent(agent_id, blocked.id, "blocked")

      id = locked.id

      assert {:ok, [{%{id: ^id}, %{status: :locked, locked_at: %DateTime{}}}]} =
               IntentStore.locked_intents(agent_id)

      assert {:ok, []} = IntentStore.locked_intents(agent_id <> "_other")
    end
  end

  describe "block_intent/3" do
    test "a blocked intent is never routed again", %{agent_id: agent_id} do
      intent = record!(agent_id, goal_id: "goal_blocked")
      assert {:ok, _} = IntentStore.lock_intent(agent_id, intent.id)

      assert :ok = IntentStore.block_intent(agent_id, intent.id, "blocked: :unauthorized")

      assert {:ok, _intent, status} = IntentStore.get_intent(agent_id, intent.id)
      assert status.status == :blocked
      assert status.last_failure_reason == "blocked: :unauthorized"
      assert status.retry_count == 0

      refute routable?(agent_id, intent.id)
      assert {:error, :not_lockable} = IntentStore.lock_intent(agent_id, intent.id)
      assert IntentStore.unlock_stale_intents(agent_id, 1) == 0
      assert IntentStore.pending_intents_for_goal(agent_id, "goal_blocked") == []
    end

    test "does not reopen a completed intent", %{agent_id: agent_id} do
      intent = record!(agent_id)
      assert :ok = IntentStore.complete_intent(agent_id, intent.id)

      assert {:error, :intent_terminal} = IntentStore.block_intent(agent_id, intent.id, "late")
      assert status_of(agent_id, intent.id) == :completed
    end

    test "unknown intents are not found", %{agent_id: agent_id} do
      assert {:error, :not_found} = IntentStore.block_intent(agent_id, "int_missing", "x")
    end
  end

  describe "automatic retries are bounded" do
    test "regression: exhausting retries blocks the intent instead of leaving a pending zombie",
         %{agent_id: agent_id} do
      intent = record!(agent_id, goal_id: "goal_exhausted")

      for _attempt <- 1..5 do
        assert {:ok, _retry_count} = IntentStore.fail_intent(agent_id, intent.id, "boom")
      end

      assert {:ok, _intent, status} = IntentStore.get_intent(agent_id, intent.id)
      assert status.status == :blocked
      assert status.retry_count == 5
      assert String.starts_with?(status.last_failure_reason, "retries_exhausted: ")

      refute routable?(agent_id, intent.id)
      # The zombie used to stall decomposition: still "pending for the goal".
      assert IntentStore.pending_intents_for_goal(agent_id, "goal_exhausted") == []
    end

    test "a failure below the ceiling returns the intent to pending", %{agent_id: agent_id} do
      intent = record!(agent_id)

      assert {:ok, 1} = IntentStore.fail_intent(agent_id, intent.id, "transient")
      assert status_of(agent_id, intent.id) == :pending
      assert routable?(agent_id, intent.id)
    end
  end

  describe "prune_stale/2" do
    test "prunes blocked intents once the block itself is stale", %{agent_id: agent_id} do
      intent = record!(agent_id)
      assert :ok = IntentStore.block_intent(agent_id, intent.id, "blocked")

      Process.sleep(20)
      assert IntentStore.prune_stale(agent_id, 5) == 1
      assert {:error, :not_found} = IntentStore.get_intent(agent_id, intent.id)
    end

    test "ages a blocked intent from the block, not from creation", %{agent_id: agent_id} do
      created_at = DateTime.add(DateTime.utc_now(), -3_600, :second)
      intent = record!(agent_id, created_at: created_at)
      assert :ok = IntentStore.block_intent(agent_id, intent.id, "blocked just now")

      assert IntentStore.prune_stale(agent_id, 60_000) == 0
      assert status_of(agent_id, intent.id) == :blocked
    end
  end

  describe "Intents.prune_stale_intents/2 facade" do
    test "returns exact counts for stale pending and newly blocked intents", %{
      agent_id: agent_id
    } do
      old = DateTime.add(DateTime.utc_now(), -3_600, :second)
      pending = record!(agent_id, created_at: old)
      blocked = record!(agent_id, created_at: old)
      assert :ok = IntentStore.block_intent(agent_id, blocked.id, "blocked just now")

      # A fresh block gets its own age window despite an old intent creation.
      assert Arbor.Memory.Intents.prune_stale_intents(agent_id, 60_000) == 1
      assert {:error, :not_found} = IntentStore.get_intent(agent_id, pending.id)
      assert status_of(agent_id, blocked.id) == :blocked

      Process.sleep(20)
      assert Arbor.Memory.Intents.prune_stale_intents(agent_id, 5) == 1
      assert {:error, :not_found} = IntentStore.get_intent(agent_id, blocked.id)
      assert Arbor.Memory.Intents.prune_stale_intents(agent_id, 5) == 0
    end

    test "passes through invalid request errors", %{agent_id: agent_id} do
      assert {:error, :invalid_request} = Arbor.Memory.Intents.prune_stale_intents("", 5)
      assert {:error, :invalid_request} = Arbor.Memory.Intents.prune_stale_intents(agent_id, 0)
    end
  end

  describe "eviction of live intents is never silent" do
    test "regression: evicting a pending intent past the buffer logs a warning",
         %{agent_id: agent_id} do
      [oldest | _] = intents = for n <- 1..100, do: record!(agent_id, id: "int_evict_#{n}")
      assert length(intents) == 100

      log =
        capture_log(fn ->
          record!(agent_id, id: "int_evict_overflow")
        end)

      assert log =~ "IntentStore evicted non-completed intent #{oldest.id}"
      assert log =~ "status=pending"
      assert log =~ "cause=buffer_size"
      assert {:error, :not_found} = IntentStore.get_intent(agent_id, oldest.id)
    end

    test "regression: evicting a pending intent for a large one logs a warning",
         %{agent_id: agent_id} do
      params = %{rows: List.duplicate(List.duplicate(1, 254), 6)}
      [oldest, second] = for _n <- 1..2, do: record_large!(agent_id, params)

      log = capture_log(fn -> record_large!(agent_id, params) end)

      assert log =~ "IntentStore evicted non-completed intent #{oldest.id}"
      assert log =~ "cause=aggregate_limit"
      refute log =~ second.id
      assert {:error, :not_found} = IntentStore.get_intent(agent_id, oldest.id)
      assert status_of(agent_id, second.id) == :pending
    end

    test "evicting a completed intent is routine and does not warn", %{agent_id: agent_id} do
      [oldest | _] = for n <- 1..100, do: record!(agent_id, id: "int_done_#{n}")
      assert :ok = IntentStore.complete_intent(agent_id, oldest.id)

      log =
        capture_log(fn ->
          record!(agent_id, id: "int_done_overflow")
        end)

      refute log =~ "IntentStore evicted non-completed intent"
    end
  end

  defp record!(agent_id, opts \\ []) do
    intent =
      Intent.action(:file_read, %{path: "/tmp/x"},
        id: opts[:id],
        goal_id: opts[:goal_id],
        created_at: opts[:created_at]
      )

    assert {:ok, recorded} = IntentStore.record_intent(agent_id, intent)
    recorded
  end

  defp record_large!(agent_id, params) do
    assert {:ok, intent} = IntentStore.record_intent(agent_id, Intent.action(:file_write, params))
    intent
  end

  defp status_of(agent_id, intent_id) do
    assert {:ok, _intent, status} = IntentStore.get_intent(agent_id, intent_id)
    status.status
  end

  defp routable?(agent_id, intent_id) do
    agent_id
    |> IntentStore.pending_intentions(limit: 100)
    |> Enum.any?(fn {intent, _status} -> intent.id == intent_id end)
  end
end
