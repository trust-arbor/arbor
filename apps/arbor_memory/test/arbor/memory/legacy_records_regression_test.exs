defmodule Arbor.Memory.LegacyRecordsRegressionTest do
  @moduledoc """
  Goals and intents stored before 2026-08-04 have no label, and their fields were
  not validated. One field that is invalid today made all goals or all intents of
  the agent unreadable, and then it could not store new ones either.
  """
  use ExUnit.Case, async: false

  alias Arbor.Contracts.Memory.Intent
  alias Arbor.Memory.{GoalStore, IntentStore}
  alias Arbor.Memory.Test.StoredMemoryBackend, as: Backend
  alias Arbor.Persistence.BufferedStore

  import Backend, only: [migrated: 2]

  @moduletag :fast

  test "security regression: unlabeled goals with fields that are invalid today are readable" do
    agent_id = "agent_legacy_#{System.unique_integer([:positive])}"

    stored = %{
      "a" => %{"type" => "capability", "priority" => 0.9},
      "b" => %{"type" => "never_an_atom_anywhere", "priority" => "high"},
      "c" => %{"type" => "maintain", "priority" => "urgent", "description" => " "},
      "d" => %{"type" => "explore", "priority" => 1.0}
    }

    start_store!(for {id, fields} <- stored, do: goal(agent_id, id, fields))

    assert [
             %{id: "a", type: :achieve, priority: 90, description: "stored a"},
             %{id: "b", type: :achieve, priority: 75, description: "stored b"},
             %{id: "c", type: :maintain, priority: 50, description: "Unnamed goal"},
             %{id: "d", type: :explore, priority: 100, description: "stored d"}
           ] = agent_id |> GoalStore.get_all_goals() |> Enum.sort_by(& &1.id)

    assert {:ok, %{priority: 90}} = GoalStore.get_goal(agent_id, "a")
    assert {:ok, %{progress: 0.5}} = GoalStore.update_goal_progress(agent_id, "a", 0.5)

    assert %{type: type, priority: 90, progress: 0.5} =
             Backend.record("goals:#{agent_id}:a").data

    assert to_string(type) == "achieve"
  end

  test "an unlabeled goal that is damaged otherwise is still refused" do
    for damaged <- [%{"status" => "unknown"}, %{"progress" => 2.0}, %{"type" => 5}] do
      agent_id = "agent_legacy_#{System.unique_integer([:positive])}"
      start_store!([goal(agent_id, "a", damaged)])

      assert {:error, :invalid_provenance} = GoalStore.get_all_goals_tainted(agent_id)

      :ok = stop_supervised(BufferedStore)
      :ok = stop_supervised(Backend)
    end
  end

  test "security regression: old intents are readable and new ones can be stored" do
    agent_id = "agent_legacy_#{System.unique_integer([:positive])}"
    ids = for n <- 100..1//-1, do: "int_#{n}"
    dropped = for n <- 1..500, do: "int_dropped_#{n}"

    start_store!([
      intents(
        agent_id,
        for(id <- ids, do: intent(id, %{"action" => "no_such_action_any_more"})),
        %{
          "percepts" => for(id <- ids, do: percept(id)),
          "statuses" =>
            Map.new(ids ++ dropped, &{&1, %{"status" => "completed", "retry_count" => 0}})
        }
      )
    ])

    # Newest first; the oldest ones that no longer fit are left out.
    assert {:ok, items} = IntentStore.recent_intents_tainted(agent_id, limit: 100)
    assert Enum.map(items, fn {value, _status} -> value.value.id end) == Enum.take(ids, 85)
    assert [%Intent{id: "int_100", action: "no_such_action_any_more"} | _] = values(items)

    assert {:ok, _intent, %{status: :completed}} = IntentStore.get_intent(agent_id, "int_100")

    assert {:ok, %Intent{id: new_id}} = IntentStore.record_intent(agent_id, Intent.think("new"))
    assert [%Intent{id: ^new_id}] = IntentStore.recent_intents(agent_id, limit: 1)
  end

  test "security regression: work left behind by a stopped run is pruned" do
    agent_id = "agent_legacy_#{System.unique_integer([:positive])}"
    old = "2026-03-01T00:00:00Z"
    now = DateTime.to_iso8601(DateTime.utc_now())

    stored = [
      intent("never_started", %{"created_at" => old}),
      intent("pending", %{"created_at" => old}),
      intent("locked", %{"created_at" => old}),
      intent("completed", %{"created_at" => old}),
      intent("running", %{"created_at" => old}),
      intent("new", %{"created_at" => now})
    ]

    statuses = %{
      "pending" => %{"status" => "pending", "retry_count" => 1},
      "locked" => %{"status" => "locked", "retry_count" => 0, "locked_at" => old},
      "completed" => %{"status" => "completed", "retry_count" => 0, "completed_at" => old},
      "running" => %{"status" => "locked", "retry_count" => 0, "locked_at" => now}
    }

    start_store!([intents(agent_id, stored, %{"statuses" => statuses})])

    assert IntentStore.prune_stale(agent_id, :timer.minutes(30)) == 3
    remaining = agent_id |> IntentStore.recent_intents(limit: 10) |> Enum.map(& &1.id)
    assert Enum.sort(remaining) == ["completed", "new", "running"]
  end

  defp values(items), do: Enum.map(items, fn {value, _status} -> value.value end)

  defp intents(agent_id, intents, rest) do
    data = Map.merge(%{"intents" => intents, "percepts" => [], "statuses" => %{}}, rest)
    migrated("intents:#{agent_id}", data)
  end

  defp intent(id, fields) do
    Map.merge(
      %{
        "id" => id,
        "type" => "act",
        "action" => nil,
        "params" => %{},
        "reasoning" => nil,
        "goal_id" => nil,
        "confidence" => 0.5,
        "urgency" => 50,
        "created_at" => "2026-03-01T00:00:00Z",
        "metadata" => %{},
        "capability" => nil,
        "op" => nil,
        "target" => nil
      },
      fields
    )
  end

  defp percept(intent_id) do
    %{
      "id" => "prc_#{intent_id}",
      "type" => "action_result",
      "intent_id" => intent_id,
      "outcome" => "success",
      "data" => %{},
      "error" => nil,
      "duration_ms" => 1,
      "created_at" => "2026-03-01T00:00:00Z",
      "metadata" => %{},
      "summary" => nil
    }
  end

  defp goal(agent_id, id, fields) do
    data = %{
      "id" => id,
      "description" => "stored #{id}",
      "type" => "achieve",
      "status" => "active",
      "priority" => 50,
      "progress" => 0.0,
      "created_at" => "2026-07-01T00:00:00Z",
      "notes" => [],
      "metadata" => %{}
    }

    migrated("goals:#{agent_id}:#{id}", Map.merge(data, fields))
  end

  defp start_store!(records) do
    start_supervised!({Backend, records})

    start_supervised!(
      {BufferedStore, name: :arbor_memory_durable, backend: Backend, write_mode: :sync}
    )
  end
end
