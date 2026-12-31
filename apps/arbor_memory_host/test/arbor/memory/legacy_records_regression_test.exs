defmodule Arbor.Memory.LegacyRecordsRegressionTest do
  @moduledoc """
  Goals and intents stored before 2026-08-04 have no label, and their fields were
  not validated. One field that is invalid today made all goals or all intents of
  the agent unreadable, and then it could not store new ones either. An old working
  memory that did not fit was replaced by an empty one when it was read.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Arbor.Contracts.Memory.Intent
  alias Arbor.Memory.{GoalStore, IntentStore, WorkingMemory, WorkingMemoryStore}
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
      stop_store!()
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

  test "security regression: intents from before 2026-02-21 are readable" do
    agent_id = "agent_legacy_#{System.unique_integer([:positive])}"
    intent = Map.drop(intent("int_a", %{"action" => "file_read"}), ~w(capability op target))
    percept = Map.delete(percept("int_a"), "summary")
    start_store!([intents(agent_id, [intent], %{"percepts" => [percept]})])

    assert [%Intent{id: "int_a", capability: nil, op: nil, target: nil}] =
             IntentStore.recent_intents(agent_id)

    assert [%{id: "prc_int_a", summary: nil}] = IntentStore.recent_percepts(agent_id)
    assert {:ok, %Intent{}} = IntentStore.record_intent(agent_id, Intent.think("new"))
  end

  test "security regression: one old entry that is unreadable does not hide the others" do
    agent_id = "agent_legacy_#{System.unique_integer([:positive])}"
    long = String.duplicate("x", 70_000)
    failed = %{"status" => "blocked", "retry_count" => 5}

    start_store!([
      intents(
        agent_id,
        [
          intent("too_long", %{"reasoning" => long}),
          intent("not_text", %{"target" => %{"path" => "/x"}}),
          intent("odd_status", %{}),
          intent("failed", %{}),
          intent("twice", %{"reasoning" => "the newest"}),
          intent("twice", %{}),
          intent("good", %{})
        ],
        %{
          "percepts" => [
            percept("too_long") |> Map.put("data", %{"content" => long}),
            percept("long_list") |> Map.put("data", %{"rows" => Enum.to_list(1..300)}),
            percept("good")
          ],
          "statuses" => %{
            "odd_status" => %{"status" => "completed", "completed_at" => "yesterday"},
            "failed" => Map.put(failed, "last_failure_reason", String.duplicate("é", 3_000))
          }
        }
      )
    ])

    log =
      capture_log(fn ->
        assert [%{id: "failed"}, %{id: "twice", reasoning: "the newest"}, %{id: "good"}] =
                 IntentStore.recent_intents(agent_id)
      end)

    assert log =~ "5 entries of #{agent_id} cannot be read, and its next change deletes them"
    assert log =~ ~s(["too_long", "not_text", "odd_status", "prc_too_long", "prc_long_list"])
    assert [%{intent_id: "good"}] = IntentStore.recent_percepts(agent_id)

    # Its status says that it must not run again, so the reason is shortened instead.
    assert {:ok, _intent, %{status: :blocked, last_failure_reason: reason}} =
             IntentStore.get_intent(agent_id, "failed")

    assert byte_size(reason) in 4_000..4_096 and String.valid?(reason)

    assert {:ok, _} = IntentStore.record_intent(agent_id, Intent.action(:file_read, %{}))
    assert [_new, _failed, _twice, _good] = IntentStore.recent_intents(agent_id)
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

  test "security regression: an old working memory over the limits keeps its newest entries" do
    agent_id = "agent_legacy_#{System.unique_integer([:positive])}"
    names = fn count -> for n <- count..1//-1, do: "entry #{n}" end

    # Newest first, like the entries that are stored today.
    stored =
      working_memory(agent_id, %{
        "name" => "Stored",
        "relationship_context" => "stored context",
        "recent_thoughts" => Enum.map(names.(70), &%{"content" => &1, "cached_tokens" => 2}),
        "active_goals" => Enum.map(names.(30), &%{"description" => &1}),
        "active_skills" => Enum.map(names.(9), &%{"name" => &1, "body" => "body"}),
        "concerns" => names.(20),
        "curiosity" => names.(40),
        "max_tokens" => 5000
      })

    start_store!([stored])

    {wm, log} = with_log(fn -> WorkingMemoryStore.load_working_memory(agent_id) end)

    assert log =~ "left out 25 entries of the working memory of #{agent_id}"
    assert %{name: "Stored", relationship_context: "stored context"} = wm
    assert Enum.map(wm.recent_thoughts, & &1.content) == Enum.take(names.(70), 64)
    assert Enum.map(wm.active_goals, & &1.description) == Enum.take(names.(30), 24)
    assert Enum.map(wm.active_skills, & &1.name) == Enum.take(names.(9), 8)
    assert wm.concerns == Enum.take(names.(20), 16)
    assert wm.curiosity == Enum.take(names.(40), 32)
    assert Backend.record(stored.key).data["payload"] == WorkingMemory.Core.serialize(wm)

    # A memory at the limit still takes new entries.
    assert :ok =
             WorkingMemoryStore.save_working_memory(
               agent_id,
               WorkingMemory.add_thought(wm, "new")
             )

    assert [%{content: "new"}, %{content: "entry 70"} | _] =
             WorkingMemoryStore.get_working_memory(agent_id).recent_thoughts
  end

  test "security regression: an old working memory that is too large keeps what fits" do
    long = String.duplicate("x", 5_000)
    too_long = String.duplicate("x", 70_000)

    damaged = %{"no_content" => true}

    for {thoughts, kept} <- [
          {for(n <- 60..1//-1, do: "#{n} #{long}"), 32},
          {["newest", too_long, damaged, "oldest"], 2}
        ] do
      agent_id = "agent_legacy_#{System.unique_integer([:positive])}"

      start_store!([
        working_memory(agent_id, %{"recent_thoughts" => thoughts, "concerns" => ["c"]})
      ])

      {wm, log} = with_log(fn -> WorkingMemoryStore.load_working_memory(agent_id) end)

      assert log =~ "left out #{length(thoughts) - kept} entries"

      assert Enum.map(wm.recent_thoughts, & &1.content) ==
               Enum.take(thoughts -- [too_long, damaged], kept)

      assert wm.concerns == ["c"]
      stop_store!()
    end
  end

  test "security regression: an old working memory that cannot be read is not replaced" do
    for {reason, data} <- [
          owner: %{"agent_id" => "agent_other", "concerns" => ["stored"]},
          size: %{
            "relationship_context" => String.duplicate("x", 70_000),
            "concerns" => ["stored"]
          },
          shape: %{"unknown_format" => ["stored"]},
          entries: %{"recent_thoughts" => "stored"}
        ] do
      agent_id = "agent_legacy_#{System.unique_integer([:positive])}"
      stored = working_memory(agent_id, data)
      start_store!([stored])

      assert {^reason, {:error, {:working_memory_store, :invalid_record}}} =
               {reason, WorkingMemoryStore.load_working_memory_tainted(agent_id)}

      assert capture_log(fn -> refute WorkingMemoryStore.get_working_memory(agent_id) end) =~
               "cannot read the working memory of #{agent_id}"

      assert {:error, _reason} =
               WorkingMemoryStore.save_working_memory(agent_id, WorkingMemory.new(agent_id))

      assert Backend.record(stored.key) == stored
      stop_store!()
    end
  end

  defp values(items), do: Enum.map(items, fn {value, _status} -> value.value end)

  defp working_memory(agent_id, data), do: migrated("working_memory:#{agent_id}", data)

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

  defp stop_store! do
    :ok = stop_supervised(BufferedStore)
    :ok = stop_supervised(Backend)
  end
end
