defmodule Arbor.Memory.WorkingMemoryTest do
  use ExUnit.Case, async: true

  alias Arbor.Memory.WorkingMemory

  @moduletag :fast

  # ============================================================================
  # Construction
  # ============================================================================

  describe "new/2" do
    test "creates working memory with defaults" do
      wm = WorkingMemory.new("agent_001")

      assert wm.agent_id == "agent_001"
      assert wm.recent_thoughts == []
      assert wm.active_goals == []
      assert wm.relationship_context == nil
      assert wm.concerns == []
      assert wm.concern_ids == []
      assert wm.curiosity == []
      assert wm.curiosity_ids == []
      assert wm.engagement_level == 0.5
      assert wm.version == 4
      assert wm.name == nil
      assert wm.current_human == nil
      assert wm.current_conversation == nil
      assert wm.max_tokens == nil
      assert wm.model == nil
      assert wm.thought_count == 0
      assert %DateTime{} = wm.started_at
    end

    test "accepts custom engagement level" do
      wm = WorkingMemory.new("agent_001", engagement_level: 0.8)
      assert wm.engagement_level == 0.8
    end

    test "accepts name option" do
      wm = WorkingMemory.new("agent_001", name: "Atlas")
      assert wm.name == "Atlas"
    end

    test "accepts max_tokens and model options" do
      wm =
        WorkingMemory.new("agent_001",
          max_tokens: 5000,
          model: "anthropic:claude-sonnet-4-5-20250929"
        )

      assert wm.max_tokens == 5000
      assert wm.model == "anthropic:claude-sonnet-4-5-20250929"
    end
  end

  # ============================================================================
  # Thought Management — String Input
  # ============================================================================

  describe "add_thought/3 with strings" do
    test "wraps string in structured map" do
      wm =
        WorkingMemory.new("agent_001")
        |> WorkingMemory.add_thought("First thought")

      assert length(wm.recent_thoughts) == 1
      thought = hd(wm.recent_thoughts)
      assert String.starts_with?(thought.id, "thought_")
      assert byte_size(thought.id) <= 128
      assert thought.content == "First thought"
      assert %DateTime{} = thought.timestamp
      assert is_integer(thought.cached_tokens)
      assert thought.cached_tokens > 0
    end

    test "prepends thought (newest first)" do
      wm =
        WorkingMemory.new("agent_001")
        |> WorkingMemory.add_thought("First thought")
        |> WorkingMemory.add_thought("Second thought")

      contents = Enum.map(wm.recent_thoughts, & &1.content)
      assert contents == ["Second thought", "First thought"]
    end

    test "bounds thoughts by max_thoughts option" do
      wm =
        WorkingMemory.new("agent_001")
        |> WorkingMemory.add_thought("One", max_thoughts: 2)
        |> WorkingMemory.add_thought("Two", max_thoughts: 2)
        |> WorkingMemory.add_thought("Three", max_thoughts: 2)

      assert length(wm.recent_thoughts) == 2
      contents = Enum.map(wm.recent_thoughts, & &1.content)
      assert contents == ["Three", "Two"]
    end

    test "increments thought_count" do
      wm =
        WorkingMemory.new("agent_001")
        |> WorkingMemory.add_thought("One")
        |> WorkingMemory.add_thought("Two")

      assert wm.thought_count == 2
    end
  end

  # ============================================================================
  # Thought Management — Map Input
  # ============================================================================

  describe "add_thought/3 with maps" do
    test "accepts structured thought map" do
      ts = DateTime.utc_now()

      wm =
        WorkingMemory.new("agent_001")
        |> WorkingMemory.add_thought(%{content: "Map thought", timestamp: ts, cached_tokens: 42})

      thought = hd(wm.recent_thoughts)
      assert thought.content == "Map thought"
      assert thought.timestamp == ts
      assert thought.cached_tokens == 42
    end

    test "fills in defaults for partial map" do
      wm =
        WorkingMemory.new("agent_001")
        |> WorkingMemory.add_thought(%{content: "Partial map"})

      thought = hd(wm.recent_thoughts)
      assert thought.content == "Partial map"
      assert %DateTime{} = thought.timestamp
      assert is_integer(thought.cached_tokens)
    end

    # Regression: the documented temporal-note shape uses "text", not "content".
    # The heartbeat prompt asks the model to emit
    # {"text": "...", "referenced_date": "YYYY-MM-DD"} for dated notes.
    # Before the fix this raised FunctionClauseError (no catch-all clause).
    test "accepts documented temporal-note shape with string \"text\" key" do
      wm =
        WorkingMemory.new("agent_001")
        |> WorkingMemory.add_thought(%{"text" => "the deploy happened"})

      thought = hd(wm.recent_thoughts)
      assert thought.content == "the deploy happened"
      assert %DateTime{} = thought.timestamp
      assert is_integer(thought.cached_tokens)
    end

    test "accepts \"text\" note preserving referenced_date" do
      # WorkingMemory.parse_datetime/1 uses DateTime.from_iso8601, so the
      # referenced_date must be a full ISO-8601 datetime (same as the "content"
      # clause). This mirrors that existing behavior.
      wm =
        WorkingMemory.new("agent_001")
        |> WorkingMemory.add_thought(%{
          "text" => "the deploy happened yesterday",
          "referenced_date" => "2026-02-20T00:00:00Z"
        })

      thought = hd(wm.recent_thoughts)
      assert thought.content == "the deploy happened yesterday"
      assert %DateTime{} = thought.referenced_date
      assert DateTime.to_date(thought.referenced_date) == ~D[2026-02-20]
    end

    test "accepts atom-keyed \"text\" note" do
      wm =
        WorkingMemory.new("agent_001")
        |> WorkingMemory.add_thought(%{text: "atom keyed note"})

      thought = hd(wm.recent_thoughts)
      assert thought.content == "atom keyed note"
    end
  end

  # ============================================================================
  # Token-Based Thought Trimming
  # ============================================================================

  describe "add_thought/3 with token budget" do
    test "trims by token count when max_tokens is set" do
      # Each thought ~250 chars = ~63 tokens; budget of 100 tokens allows ~1-2
      wm = WorkingMemory.new("agent_001", max_tokens: 100)

      wm =
        wm
        |> WorkingMemory.add_thought(String.duplicate("a", 250))
        |> WorkingMemory.add_thought(String.duplicate("b", 250))
        |> WorkingMemory.add_thought(String.duplicate("c", 250))

      # Should have trimmed some thoughts to fit budget
      assert length(wm.recent_thoughts) < 3
    end
  end

  describe "thought_tokens/1" do
    test "returns total token count" do
      wm =
        WorkingMemory.new("agent_001")
        |> WorkingMemory.add_thought("Hello world")
        |> WorkingMemory.add_thought("Another thought here")

      tokens = WorkingMemory.Core.thought_tokens(wm)
      assert is_integer(tokens)
      assert tokens > 0
    end
  end

  # ============================================================================
  # Goal Management — String Input
  # ============================================================================

  describe "set_goals/3 with strings" do
    test "wraps strings in goal maps" do
      wm =
        WorkingMemory.new("agent_001")
        |> WorkingMemory.Core.set_goals(["Goal 1", "Goal 2"])

      assert length(wm.active_goals) == 2
      descriptions = Enum.map(wm.active_goals, & &1.description)
      assert descriptions == ["Goal 1", "Goal 2"]
    end

    test "replaces existing goals" do
      wm =
        WorkingMemory.new("agent_001")
        |> WorkingMemory.Core.set_goals(["Old goal"])
        |> WorkingMemory.Core.set_goals(["New goal"])

      assert length(wm.active_goals) == 1
      assert hd(wm.active_goals).description == "New goal"
    end

    test "bounds goals by max_goals option" do
      wm =
        WorkingMemory.new("agent_001")
        |> WorkingMemory.Core.set_goals(["A", "B", "C"], max_goals: 2)

      assert length(wm.active_goals) == 2
    end
  end

  describe "add_goal/3 with strings" do
    test "wraps string in goal map with unique id" do
      wm =
        WorkingMemory.new("agent_001")
        |> WorkingMemory.Core.add_goal("Goal 1")
        |> WorkingMemory.Core.add_goal("Goal 2")

      assert length(wm.active_goals) == 2
      ids = Enum.map(wm.active_goals, & &1.id)
      # all unique
      assert Enum.uniq(ids) == ids
      assert Enum.all?(wm.active_goals, &(&1.type == :general))
      assert Enum.all?(wm.active_goals, &(&1.priority == :normal))
      assert Enum.all?(wm.active_goals, &(&1.progress == 0))
    end
  end

  describe "active skill identity" do
    test "assigns collision-resistant identity independent of mutable skill content" do
      wm = WorkingMemory.new("agent_001", rebuild_from_signals: false)
      skill = %{name: "research", description: "Initial", body: "Read sources"}

      assert {:ok, activated} = WorkingMemory.activate_skill(wm, skill)
      active_skill = hd(activated.active_skills)

      assert String.starts_with?(active_skill.id, "skill_")
      assert byte_size(active_skill.id) <= 128
      refute active_skill.id =~ active_skill.name

      mutated = put_in(activated.active_skills, [%{active_skill | body: "Updated body"}])
      assert hd(mutated.active_skills).id == active_skill.id
    end

    test "a later activation receives a distinct identity" do
      wm = WorkingMemory.new("agent_001", rebuild_from_signals: false)
      skill = %{name: "research", description: "", body: ""}

      assert {:ok, first} = WorkingMemory.activate_skill(wm, skill)
      first_id = hd(first.active_skills).id

      assert {:ok, second} =
               first
               |> WorkingMemory.deactivate_skill("research")
               |> WorkingMemory.activate_skill(skill)

      refute hd(second.active_skills).id == first_id
    end
  end

  # ============================================================================
  # Goal Management — Map Input
  # ============================================================================

  describe "add_goal/3 with maps" do
    test "accepts structured goal map" do
      wm =
        WorkingMemory.new("agent_001")
        |> WorkingMemory.Core.add_goal(%{
          id: "goal_001",
          description: "Explain GenServer",
          type: :task,
          priority: :high,
          progress: 25
        })

      goal = hd(wm.active_goals)
      assert goal.id == "goal_001"
      assert goal.description == "Explain GenServer"
      assert goal.type == :task
      assert goal.priority == :high
      assert goal.progress == 25
    end

    test "replaces goal with same id" do
      wm =
        WorkingMemory.new("agent_001")
        |> WorkingMemory.Core.add_goal(%{id: "g1", description: "Original"})
        |> WorkingMemory.Core.add_goal(%{id: "g1", description: "Updated"})

      assert length(wm.active_goals) == 1
      assert hd(wm.active_goals).description == "Updated"
    end
  end

  describe "complete_goal/2" do
    test "removes goal by description and records thought" do
      wm =
        WorkingMemory.new("agent_001")
        |> WorkingMemory.Core.set_goals(["A", "B", "C"])
        |> WorkingMemory.Core.complete_goal("B")

      descriptions = Enum.map(wm.active_goals, & &1.description)
      assert "B" not in descriptions
      assert length(wm.active_goals) == 2

      # Audit trail: completion recorded as thought
      thought = hd(wm.recent_thoughts)
      assert thought.content == "Completed goal: B"
    end

    test "removes goal by id and records thought" do
      wm =
        WorkingMemory.new("agent_001")
        |> WorkingMemory.Core.add_goal(%{id: "g1", description: "Task A"})
        |> WorkingMemory.Core.add_goal(%{id: "g2", description: "Task B"})
        |> WorkingMemory.Core.complete_goal("g1")

      assert length(wm.active_goals) == 1
      assert hd(wm.active_goals).id == "g2"

      # Audit trail
      thought = hd(wm.recent_thoughts)
      assert thought.content == "Completed goal: Task A"
    end

    test "no-op when goal not found" do
      wm =
        WorkingMemory.new("agent_001")
        |> WorkingMemory.Core.complete_goal("nonexistent")

      assert wm.active_goals == []
      assert wm.recent_thoughts == []
    end
  end

  describe "abandon_goal/2" do
    test "removes goal and records abandonment thought" do
      wm =
        WorkingMemory.new("agent_001")
        |> WorkingMemory.Core.add_goal(%{id: "g1", description: "Research topic"})
        |> WorkingMemory.Core.abandon_goal("g1")

      assert wm.active_goals == []
      thought = hd(wm.recent_thoughts)
      assert thought.content == "Abandoned goal: Research topic"
    end

    test "no-op when goal not found" do
      wm =
        WorkingMemory.new("agent_001")
        |> WorkingMemory.Core.abandon_goal("nonexistent")

      assert wm.active_goals == []
      assert wm.recent_thoughts == []
    end
  end

  describe "remove_goal/2" do
    test "removes goal by id" do
      wm =
        WorkingMemory.new("agent_001")
        |> WorkingMemory.Core.add_goal(%{id: "g1", description: "Task"})
        |> WorkingMemory.Core.remove_goal("g1")

      assert wm.active_goals == []
    end
  end

  describe "update_goal_progress/3" do
    test "updates progress on a specific goal" do
      wm =
        WorkingMemory.new("agent_001")
        |> WorkingMemory.Core.add_goal(%{id: "g1", description: "Task", progress: 0})
        |> WorkingMemory.Core.update_goal_progress("g1", 75)

      goal = hd(wm.active_goals)
      assert goal.progress == 75
    end

    test "clamps progress to 0-100" do
      wm =
        WorkingMemory.new("agent_001")
        |> WorkingMemory.Core.add_goal(%{id: "g1", description: "Task"})

      wm_over = WorkingMemory.Core.update_goal_progress(wm, "g1", 150)
      assert hd(wm_over.active_goals).progress == 100

      wm_under = WorkingMemory.Core.update_goal_progress(wm, "g1", -10)
      assert hd(wm_under.active_goals).progress == 0
    end
  end

  # ============================================================================
  # Identity and Relationship
  # ============================================================================

  describe "set_name/2" do
    test "sets agent name" do
      wm = WorkingMemory.new("agent_001") |> WorkingMemory.Core.set_name("Atlas")
      assert wm.name == "Atlas"
    end
  end

  describe "set_current_human/2" do
    test "sets current human" do
      wm = WorkingMemory.new("agent_001") |> WorkingMemory.Core.set_current_human("Hysun")
      assert wm.current_human == "Hysun"
    end
  end

  describe "set_relationship_context/2" do
    test "sets relationship context" do
      wm =
        WorkingMemory.new("agent_001")
        |> WorkingMemory.Core.set_relationship_context("Close collaborator")

      assert wm.relationship_context == "Close collaborator"
    end

    test "allows nil to clear context" do
      wm =
        WorkingMemory.new("agent_001")
        |> WorkingMemory.Core.set_relationship_context("Context")
        |> WorkingMemory.Core.set_relationship_context(nil)

      assert wm.relationship_context == nil
    end
  end

  describe "set_relationship/3" do
    test "sets both current_human and relationship_context" do
      wm =
        WorkingMemory.new("agent_001")
        |> WorkingMemory.Core.set_relationship("Hysun", %{role: "creator", trust: :high})

      assert wm.current_human == "Hysun"
      assert wm.relationship_context == %{role: "creator", trust: :high}
    end

    test "accepts string context" do
      wm =
        WorkingMemory.new("agent_001")
        |> WorkingMemory.Core.set_relationship("Hysun", "Primary collaborator")

      assert wm.current_human == "Hysun"
      assert wm.relationship_context == "Primary collaborator"
    end
  end

  describe "set_conversation/2" do
    test "sets conversation context" do
      wm =
        WorkingMemory.new("agent_001")
        |> WorkingMemory.Core.set_conversation(%{topic: "migration", turn: 5})

      assert wm.current_conversation == %{topic: "migration", turn: 5}
    end

    test "allows nil to clear conversation" do
      wm =
        WorkingMemory.new("agent_001")
        |> WorkingMemory.Core.set_conversation(%{topic: "test"})
        |> WorkingMemory.Core.set_conversation(nil)

      assert wm.current_conversation == nil
    end
  end

  # ============================================================================
  # Concerns and Curiosity
  # ============================================================================

  describe "concerns" do
    test "add_concern/3 adds and deduplicates" do
      wm =
        WorkingMemory.new("agent_001")
        |> WorkingMemory.add_concern("Concern 1")
        |> WorkingMemory.add_concern("Concern 2")
        |> WorkingMemory.add_concern("Concern 1")

      assert wm.concerns == ["Concern 1", "Concern 2"]
      assert length(wm.concern_ids) == 2
      assert length(Enum.uniq(wm.concern_ids)) == 2
    end

    test "resolve_concern/2 removes concern" do
      wm =
        WorkingMemory.new("agent_001")
        |> WorkingMemory.add_concern("A")
        |> WorkingMemory.add_concern("B")
        |> WorkingMemory.Core.resolve_concern("A")

      assert wm.concerns == ["B"]
      assert length(wm.concern_ids) == 1
    end
  end

  describe "curiosity" do
    test "add_curiosity/3 adds and deduplicates" do
      wm =
        WorkingMemory.new("agent_001")
        |> WorkingMemory.add_curiosity("Item 1")
        |> WorkingMemory.add_curiosity("Item 2")
        |> WorkingMemory.add_curiosity("Item 1")

      assert wm.curiosity == ["Item 1", "Item 2"]
      assert length(wm.curiosity_ids) == 2
      assert length(Enum.uniq(wm.curiosity_ids)) == 2
    end

    test "satisfy_curiosity/2 removes item" do
      wm =
        WorkingMemory.new("agent_001")
        |> WorkingMemory.add_curiosity("A")
        |> WorkingMemory.add_curiosity("B")
        |> WorkingMemory.Core.satisfy_curiosity("A")

      assert wm.curiosity == ["B"]
      assert length(wm.curiosity_ids) == 1
    end
  end

  # ============================================================================
  # Engagement Level
  # ============================================================================

  describe "engagement_level" do
    test "set_engagement_level/2 clamps to valid range" do
      wm = WorkingMemory.new("agent_001")

      wm_high = WorkingMemory.Core.set_engagement_level(wm, 1.5)
      assert wm_high.engagement_level == 1.0

      wm_low = WorkingMemory.Core.set_engagement_level(wm, -0.5)
      assert wm_low.engagement_level == 0.0
    end

    test "adjust_engagement/2 adjusts and clamps" do
      wm = WorkingMemory.new("agent_001", engagement_level: 0.5)

      wm_up = WorkingMemory.Core.adjust_engagement(wm, 0.3)
      assert wm_up.engagement_level == 0.8

      wm_down = WorkingMemory.Core.adjust_engagement(wm, -0.3)
      assert wm_down.engagement_level == 0.2
    end
  end

  # ============================================================================
  # Consolidation and Lifecycle
  # ============================================================================

  describe "mark_consolidated/1" do
    test "sets last_consolidated_at timestamp" do
      wm = WorkingMemory.new("agent_001") |> WorkingMemory.Core.mark_consolidated()
      assert %DateTime{} = wm.last_consolidated_at
    end
  end

  describe "uptime/1" do
    test "returns seconds since creation" do
      wm = WorkingMemory.new("agent_001")
      assert WorkingMemory.Core.uptime(wm) >= 0
    end

    test "returns 0 when started_at is nil" do
      wm = %WorkingMemory{agent_id: "test", started_at: nil}
      assert WorkingMemory.Core.uptime(wm) == 0
    end
  end

  describe "rebuild_from_long_term/1" do
    test "gracefully returns unchanged wm when signals bus not running" do
      wm = WorkingMemory.new("agent_001", rebuild_from_signals: false)
      assert {:ok, rebuilt} = WorkingMemory.Core.rebuild_from_long_term(wm)
      assert rebuilt.agent_id == wm.agent_id
      assert rebuilt.recent_thoughts == wm.recent_thoughts
    end
  end

  # ============================================================================
  # Rendering
  # ============================================================================

  describe "to_prompt_text/2" do
    test "formats working memory as text with identity" do
      wm =
        WorkingMemory.new("agent_001", name: "Atlas")
        |> WorkingMemory.Core.set_relationship_context("Primary collaborator")
        |> WorkingMemory.Core.set_goals(["Help with task"])
        |> WorkingMemory.add_thought("User seems interested")
        |> WorkingMemory.add_concern("Unclear requirements")
        |> WorkingMemory.add_curiosity("New technology")

      text = WorkingMemory.to_prompt_text(wm)

      assert text =~ "## Identity"
      assert text =~ "Name: Atlas"
      assert text =~ "Agent ID: agent_001"
      assert text =~ "Relationship Context"
      assert text =~ "Primary collaborator"
      assert text =~ "Active Goals"
      assert text =~ "Help with task"
      assert text =~ "Recent Thoughts"
      assert text =~ "User seems interested"
      assert text =~ "Current Concerns"
      assert text =~ "Unclear requirements"
      assert text =~ "Things I'm Curious About"
      assert text =~ "New technology"
    end

    test "identity section without name shows only agent_id" do
      wm = WorkingMemory.new("agent_001")
      text = WorkingMemory.to_prompt_text(wm)

      assert text =~ "## Identity"
      assert text =~ "Agent ID: agent_001"
      refute text =~ "Name:"
    end

    test "respects include options" do
      wm =
        WorkingMemory.new("agent_001")
        |> WorkingMemory.Core.set_goals(["Goal"])
        |> WorkingMemory.add_thought("Thought")

      text = WorkingMemory.Core.to_prompt_text(wm, include_thoughts: false)

      assert text =~ "Active Goals"
      refute text =~ "Recent Thoughts"
    end

    test "include_identity: false hides identity section" do
      wm = WorkingMemory.new("agent_001", name: "Atlas")
      text = WorkingMemory.Core.to_prompt_text(wm, include_identity: false)

      refute text =~ "## Identity"
      refute text =~ "Agent ID:"
    end

    test "returns empty string when nothing to show and identity disabled" do
      wm = WorkingMemory.new("agent_001")
      text = WorkingMemory.Core.to_prompt_text(wm, include_identity: false)

      assert text == ""
    end
  end

  describe "to_prompt_context/2" do
    test "returns structured map with string content" do
      wm =
        WorkingMemory.new("agent_001")
        |> WorkingMemory.Core.set_goals(["Goal 1"])
        |> WorkingMemory.add_thought("Thought 1")

      context = WorkingMemory.Core.to_prompt_context(wm)

      assert context.agent_id == "agent_001"
      # Goals and thoughts are extracted to plain strings in context
      assert context.active_goals == ["Goal 1"]
      assert context.recent_thoughts == ["Thought 1"]
      assert is_float(context.engagement_level)
      refute Map.has_key?(context, :concern_ids)
      refute Map.has_key?(context, :curiosity_ids)
    end
  end

  # ============================================================================
  # Serialization
  # ============================================================================

  describe "serialize/1 and deserialize/1" do
    test "round-trips correctly" do
      original =
        WorkingMemory.new("agent_001", name: "Atlas")
        |> WorkingMemory.Core.set_current_human("Hysun")
        |> WorkingMemory.Core.set_relationship_context("Context")
        |> WorkingMemory.Core.set_conversation(%{"topic" => "migration", "turn" => 5})
        |> WorkingMemory.Core.set_goals(["Goal 1", "Goal 2"])
        |> WorkingMemory.add_thought("Thought 1")
        |> WorkingMemory.add_thought("Thought 2")
        |> WorkingMemory.add_concern("Concern")
        |> WorkingMemory.add_curiosity("Curiosity")
        |> WorkingMemory.Core.set_engagement_level(0.7)

      assert {:ok, original} =
               WorkingMemory.activate_skill(original, %{
                 name: "research",
                 description: "Find evidence",
                 body: "Read primary sources"
               })

      serialized = WorkingMemory.Core.serialize(original)
      deserialized = WorkingMemory.Core.deserialize(serialized)

      assert deserialized.agent_id == original.agent_id
      assert deserialized.name == original.name
      assert deserialized.current_human == original.current_human
      assert deserialized.current_conversation == original.current_conversation
      assert deserialized.relationship_context == original.relationship_context
      assert deserialized.concerns == original.concerns
      assert deserialized.concern_ids == original.concern_ids
      assert deserialized.curiosity == original.curiosity
      assert deserialized.curiosity_ids == original.curiosity_ids
      assert deserialized.engagement_level == original.engagement_level
      assert deserialized.version == original.version
      assert deserialized.thought_count == original.thought_count

      # Thoughts round-trip (content preserved)
      assert length(deserialized.recent_thoughts) == length(original.recent_thoughts)
      orig_contents = Enum.map(original.recent_thoughts, & &1.content)
      deser_contents = Enum.map(deserialized.recent_thoughts, & &1.content)
      assert deser_contents == orig_contents

      assert Enum.map(deserialized.recent_thoughts, & &1.id) ==
               Enum.map(original.recent_thoughts, & &1.id)

      # Goals round-trip (descriptions preserved)
      assert length(deserialized.active_goals) == length(original.active_goals)
      orig_descs = Enum.map(original.active_goals, & &1.description)
      deser_descs = Enum.map(deserialized.active_goals, & &1.description)
      assert deser_descs == orig_descs

      assert Enum.map(deserialized.active_goals, & &1.id) ==
               Enum.map(original.active_goals, & &1.id)

      assert Enum.map(deserialized.active_skills, & &1.id) ==
               Enum.map(original.active_skills, & &1.id)
    end

    test "serialize produces JSON-safe map" do
      wm = WorkingMemory.new("agent_001")
      serialized = WorkingMemory.Core.serialize(wm)

      assert is_map(serialized)
      assert Map.has_key?(serialized, "agent_id")
      assert Map.has_key?(serialized, "recent_thoughts")
      assert Map.has_key?(serialized, "name")
      assert Map.has_key?(serialized, "thought_count")
    end

    test "deserialize handles v1 plain string format" do
      v1_data = %{
        "agent_id" => "agent_001",
        "recent_thoughts" => ["plain thought"],
        "active_goals" => ["plain goal"],
        "relationship_context" => nil,
        "concerns" => [],
        "curiosity" => [],
        "engagement_level" => 0.5,
        "version" => 1
      }

      wm = WorkingMemory.Core.deserialize(v1_data)
      assert wm.agent_id == "agent_001"
      assert length(wm.recent_thoughts) == 1
      assert hd(wm.recent_thoughts).content == "plain thought"
      assert String.starts_with?(hd(wm.recent_thoughts).id, "thought_")
      assert length(wm.active_goals) == 1
      assert hd(wm.active_goals).description == "plain goal"
      assert String.starts_with?(hd(wm.active_goals).id, "goal_")
    end

    test "deserialize handles both string and atom keys" do
      atom_data = %{
        agent_id: "agent_001",
        recent_thoughts: [],
        active_goals: [],
        engagement_level: 0.5
      }

      wm = WorkingMemory.Core.deserialize(atom_data)
      assert wm.agent_id == "agent_001"
    end

    test "security regression: legacy item IDs remain stable across owning-boundary round trips" do
      legacy = %{
        "agent_id" => "agent_legacy",
        "started_at" => "2026-08-04T12:00:00Z",
        "recent_thoughts" => ["legacy thought"],
        "active_goals" => [%{"description" => "legacy goal"}],
        "active_skills" => [
          %{"name" => "research", "description" => "", "body" => "legacy body"}
        ],
        "concerns" => ["legacy concern", "second concern"],
        "curiosity" => ["legacy curiosity"],
        "version" => 3
      }

      first = WorkingMemory.Core.deserialize(legacy)
      second = WorkingMemory.Core.deserialize(legacy)
      migrated = WorkingMemory.Core.migrate(first)
      round_tripped = first |> WorkingMemory.Core.serialize() |> WorkingMemory.Core.deserialize()

      ids = fn wm ->
        %{
          thoughts: Enum.map(wm.recent_thoughts, & &1.id),
          goals: Enum.map(wm.active_goals, & &1.id),
          skills: Enum.map(wm.active_skills, & &1.id),
          concerns: wm.concern_ids,
          curiosity: wm.curiosity_ids
        }
      end

      assert ids.(first) == ids.(second)
      assert ids.(first) == ids.(migrated)
      assert ids.(first) == ids.(round_tripped)
      assert WorkingMemory.Core.serialize(first) == WorkingMemory.Core.serialize(round_tripped)
    end

    test "legacy duplicate and invalid IDs are replaced deterministically and uniquely" do
      legacy = %{
        "agent_id" => "agent_duplicate_ids",
        "recent_thoughts" => [
          %{"id" => "duplicate", "content" => "one"},
          %{"id" => "duplicate", "content" => "two"},
          %{"id" => String.duplicate("x", 129), "content" => "three"}
        ]
      }

      first = WorkingMemory.Core.deserialize(legacy)
      second = WorkingMemory.Core.deserialize(legacy)
      ids = Enum.map(first.recent_thoughts, & &1.id)

      assert length(Enum.uniq(ids)) == 3
      assert ids == Enum.map(second.recent_thoughts, & &1.id)
      assert Enum.all?(ids, &(byte_size(&1) <= 128))
    end

    test "concern and curiosity IDs survive deduplication, trim, and round trip" do
      wm =
        WorkingMemory.new("agent_scalar_ids", rebuild_from_signals: false)
        |> WorkingMemory.add_concern("one")
        |> WorkingMemory.add_concern("two")
        |> WorkingMemory.add_curiosity("alpha")
        |> WorkingMemory.add_curiosity("beta")

      concern_one_id = Enum.at(wm.concern_ids, 1)
      curiosity_alpha_id = Enum.at(wm.curiosity_ids, 1)

      wm =
        wm
        |> WorkingMemory.Core.add_concern("one", max_concerns: 2)
        |> WorkingMemory.Core.add_curiosity("alpha", max_curiosity: 2)

      assert wm.concerns == ["one", "two"]
      assert hd(wm.concern_ids) == concern_one_id
      assert wm.curiosity == ["alpha", "beta"]
      assert hd(wm.curiosity_ids) == curiosity_alpha_id

      restored = wm |> WorkingMemory.Core.serialize() |> WorkingMemory.Core.deserialize()
      assert restored.concern_ids == wm.concern_ids
      assert restored.curiosity_ids == wm.curiosity_ids
      assert restored.concerns == wm.concerns
      assert restored.curiosity == wm.curiosity
    end

    test "deserialize and migrate remain total for malformed legacy records" do
      assert %WorkingMemory{version: 4, recent_thoughts: [], active_goals: []} =
               WorkingMemory.Core.deserialize(%{
                 "recent_thoughts" => :not_a_list,
                 "active_goals" => [nil, %{"description" => 42}],
                 "active_skills" => [self()]
               })

      assert %WorkingMemory{version: 4} = WorkingMemory.Core.deserialize(:not_a_map)
      assert %WorkingMemory{version: 4} = WorkingMemory.Core.migrate(:not_a_map)
    end

    test "improper legacy lists are rejected without raising" do
      improper = ["first" | :invalid_tail]

      assert %WorkingMemory{
               recent_thoughts: [],
               active_goals: [],
               active_skills: [],
               concerns: [],
               curiosity: []
             } =
               WorkingMemory.Core.deserialize(%{
                 "agent_id" => "agent_improper",
                 "recent_thoughts" => improper,
                 "active_goals" => improper,
                 "active_skills" => improper,
                 "concerns" => improper,
                 "concern_ids" => improper,
                 "curiosity" => improper,
                 "curiosity_ids" => improper
               })
    end

    test "missing legacy started_at preserves nil uptime compatibility" do
      legacy = %{
        "agent_id" => "agent_without_start",
        "recent_thoughts" => ["stable thought"]
      }

      first = WorkingMemory.Core.deserialize(legacy)
      second = WorkingMemory.Core.deserialize(legacy)

      assert first.started_at == nil
      assert WorkingMemory.Core.uptime(first) == 0
      assert hd(first.recent_thoughts).id == hd(second.recent_thoughts).id
      assert hd(first.recent_thoughts).timestamp == ~U[1970-01-01 00:00:00Z]
      assert WorkingMemory.Core.serialize(first)["started_at"] == nil
    end
  end

  # ============================================================================
  # Token Budget
  # ============================================================================

  describe "trim_to_budget/2" do
    test "trims thoughts when over budget" do
      wm =
        WorkingMemory.new("agent_001")
        |> WorkingMemory.add_thought(String.duplicate("a", 1000))
        |> WorkingMemory.add_thought(String.duplicate("b", 1000))
        |> WorkingMemory.add_thought(String.duplicate("c", 1000))

      trimmed = WorkingMemory.Core.trim_to_budget(wm, budget: {:fixed, 100})

      assert length(trimmed.recent_thoughts) < length(wm.recent_thoughts)
    end
  end

  # ============================================================================
  # Statistics
  # ============================================================================

  describe "stats/1" do
    test "returns comprehensive stats" do
      wm =
        WorkingMemory.new("agent_001", name: "Atlas")
        |> WorkingMemory.Core.set_relationship_context("Context")
        |> WorkingMemory.Core.set_goals(["A", "B"])
        |> WorkingMemory.add_thought("T1")
        |> WorkingMemory.add_concern("C1")
        |> WorkingMemory.add_curiosity("Q1")

      stats = WorkingMemory.Core.stats(wm)

      assert stats.agent_id == "agent_001"
      assert stats.name == "Atlas"
      assert stats.thought_count == 1
      assert stats.recent_thought_count == 1
      assert stats.goal_count == 2
      assert stats.concern_count == 1
      assert stats.curiosity_count == 1
      assert stats.has_relationship_context == true
      assert is_integer(stats.estimated_tokens)
      assert is_integer(stats.thought_tokens)
      assert stats.version == 4
      assert is_integer(stats.uptime_seconds)
    end
  end

  # ============================================================================
  # Temporal Thought Formatting
  # ============================================================================

  describe "temporal thought formatting" do
    test "thoughts are grouped by time when temporal_grouping: true" do
      now = DateTime.utc_now()
      yesterday = DateTime.add(now, -86_400, :second)

      wm =
        WorkingMemory.new("agent_001", rebuild_from_signals: false)
        |> WorkingMemory.add_thought(%{
          content: "Today thought",
          timestamp: now,
          cached_tokens: 5
        })
        |> WorkingMemory.add_thought(%{
          content: "Yesterday thought",
          timestamp: yesterday,
          cached_tokens: 5
        })

      text =
        WorkingMemory.Core.to_prompt_text(wm, temporal_grouping: true, include_identity: false)

      assert text =~ "### Today"
      assert text =~ "### Yesterday"
      assert text =~ "Today thought"
      assert text =~ "Yesterday thought"
    end

    test "thoughts shown as flat list when temporal_grouping: false" do
      wm =
        WorkingMemory.new("agent_001", rebuild_from_signals: false)
        |> WorkingMemory.add_thought("First thought")
        |> WorkingMemory.add_thought("Second thought")

      text =
        WorkingMemory.Core.to_prompt_text(wm, temporal_grouping: false, include_identity: false)

      refute text =~ "### Today"
      assert text =~ "- Second thought"
      assert text =~ "- First thought"
    end

    test "thoughts with referenced_date show reference annotation" do
      now = DateTime.utc_now()
      ref = DateTime.add(now, -2 * 86_400, :second)

      wm =
        WorkingMemory.new("agent_001", rebuild_from_signals: false)
        |> WorkingMemory.add_thought(%{
          content: "Deploy happened two days ago",
          timestamp: now,
          cached_tokens: 10,
          referenced_date: ref
        })

      text =
        WorkingMemory.Core.to_prompt_text(wm, temporal_grouping: true, include_identity: false)

      assert text =~ "refers to"
      assert text =~ "Deploy happened two days ago"
    end

    test "empty thoughts list produces no section" do
      wm = WorkingMemory.new("agent_001", rebuild_from_signals: false)
      text = WorkingMemory.Core.to_prompt_text(wm, include_identity: false)

      refute text =~ "Recent Thoughts"
    end

    test "temporal grouping is the default behavior" do
      wm =
        WorkingMemory.new("agent_001", rebuild_from_signals: false)
        |> WorkingMemory.add_thought("A thought")

      text = WorkingMemory.Core.to_prompt_text(wm, include_identity: false)

      # Default should include temporal headers
      assert text =~ "### Today"
    end
  end

  # ============================================================================
  # Temporal Retrieval
  # ============================================================================

  describe "thoughts_for_period/3" do
    test "filters by referenced_date when set" do
      feb15 = ~U[2026-02-15 12:00:00Z]
      feb16 = ~U[2026-02-16 12:00:00Z]
      feb17 = ~U[2026-02-17 12:00:00Z]

      wm =
        WorkingMemory.new("agent_001", rebuild_from_signals: false)
        |> WorkingMemory.add_thought(%{
          content: "Feb 15 event",
          timestamp: DateTime.utc_now(),
          cached_tokens: 5,
          referenced_date: feb15
        })
        |> WorkingMemory.add_thought(%{
          content: "Feb 16 event",
          timestamp: DateTime.utc_now(),
          cached_tokens: 5,
          referenced_date: feb16
        })
        |> WorkingMemory.add_thought(%{
          content: "Feb 17 event",
          timestamp: DateTime.utc_now(),
          cached_tokens: 5,
          referenced_date: feb17
        })

      results = WorkingMemory.Core.thoughts_for_period(wm, ~D[2026-02-15], ~D[2026-02-16])

      contents = Enum.map(results, & &1.content)
      assert "Feb 15 event" in contents
      assert "Feb 16 event" in contents
      refute "Feb 17 event" in contents
    end

    test "falls back to timestamp when no referenced_date" do
      ts_in_range = ~U[2026-02-15 12:00:00Z]
      ts_out_of_range = ~U[2026-02-20 12:00:00Z]

      wm =
        WorkingMemory.new("agent_001", rebuild_from_signals: false)
        |> WorkingMemory.add_thought(%{
          content: "In range",
          timestamp: ts_in_range,
          cached_tokens: 5
        })
        |> WorkingMemory.add_thought(%{
          content: "Out of range",
          timestamp: ts_out_of_range,
          cached_tokens: 5
        })

      results = WorkingMemory.Core.thoughts_for_period(wm, ~D[2026-02-14], ~D[2026-02-16])

      contents = Enum.map(results, & &1.content)
      assert "In range" in contents
      refute "Out of range" in contents
    end

    test "returns empty list when no matches" do
      wm = WorkingMemory.new("agent_001", rebuild_from_signals: false)
      assert WorkingMemory.Core.thoughts_for_period(wm, ~D[2026-01-01], ~D[2026-01-31]) == []
    end

    test "accepts DateTime boundaries" do
      ts = ~U[2026-02-15 14:00:00Z]

      wm =
        WorkingMemory.new("agent_001", rebuild_from_signals: false)
        |> WorkingMemory.add_thought(%{content: "Match", timestamp: ts, cached_tokens: 5})

      results =
        WorkingMemory.Core.thoughts_for_period(
          wm,
          ~U[2026-02-15 00:00:00Z],
          ~U[2026-02-15 23:59:59Z]
        )

      assert length(results) == 1
    end

    test "returns newest first" do
      feb15 = ~U[2026-02-15 12:00:00Z]
      feb16 = ~U[2026-02-16 12:00:00Z]

      wm =
        WorkingMemory.new("agent_001", rebuild_from_signals: false)
        |> WorkingMemory.add_thought(%{content: "Earlier", timestamp: feb15, cached_tokens: 5})
        |> WorkingMemory.add_thought(%{content: "Later", timestamp: feb16, cached_tokens: 5})

      results = WorkingMemory.Core.thoughts_for_period(wm, ~D[2026-02-14], ~D[2026-02-17])
      contents = Enum.map(results, & &1.content)
      assert contents == ["Later", "Earlier"]
    end
  end

  describe "thoughts_today/1" do
    test "returns only today's thoughts" do
      now = DateTime.utc_now()
      yesterday = DateTime.add(now, -86_400, :second)

      wm =
        WorkingMemory.new("agent_001", rebuild_from_signals: false)
        |> WorkingMemory.add_thought(%{content: "Today's", timestamp: now, cached_tokens: 5})
        |> WorkingMemory.add_thought(%{
          content: "Yesterday's",
          timestamp: yesterday,
          cached_tokens: 5
        })

      results = WorkingMemory.Core.thoughts_today(wm)
      contents = Enum.map(results, & &1.content)
      assert "Today's" in contents
      refute "Yesterday's" in contents
    end
  end

  describe "thoughts_since/2" do
    test "filters by hours_ago" do
      now = DateTime.utc_now()
      two_hours_ago = DateTime.add(now, -2 * 3600, :second)
      ten_hours_ago = DateTime.add(now, -10 * 3600, :second)

      wm =
        WorkingMemory.new("agent_001", rebuild_from_signals: false)
        |> WorkingMemory.add_thought(%{
          content: "Recent",
          timestamp: two_hours_ago,
          cached_tokens: 5
        })
        |> WorkingMemory.add_thought(%{
          content: "Old",
          timestamp: ten_hours_ago,
          cached_tokens: 5
        })

      results = WorkingMemory.Core.thoughts_since(wm, hours_ago: 4)
      contents = Enum.map(results, & &1.content)
      assert "Recent" in contents
      refute "Old" in contents
    end

    test "filters by days_ago" do
      now = DateTime.utc_now()
      one_day_ago = DateTime.add(now, -1 * 86_400, :second)
      five_days_ago = DateTime.add(now, -5 * 86_400, :second)

      wm =
        WorkingMemory.new("agent_001", rebuild_from_signals: false)
        |> WorkingMemory.add_thought(%{
          content: "Recent",
          timestamp: one_day_ago,
          cached_tokens: 5
        })
        |> WorkingMemory.add_thought(%{
          content: "Old",
          timestamp: five_days_ago,
          cached_tokens: 5
        })

      results = WorkingMemory.Core.thoughts_since(wm, days_ago: 3)
      contents = Enum.map(results, & &1.content)
      assert "Recent" in contents
      refute "Old" in contents
    end
  end

  # ============================================================================
  # Clear Thoughts
  # ============================================================================

  describe "clear_thoughts/1" do
    test "clears all thoughts" do
      wm =
        WorkingMemory.new("agent_001")
        |> WorkingMemory.add_thought("One")
        |> WorkingMemory.add_thought("Two")
        |> WorkingMemory.Core.clear_thoughts()

      assert wm.recent_thoughts == []
    end
  end

  # ============================================================================
  # Signal Replay (apply_memory_event/2)
  # ============================================================================

  describe "apply_memory_event/2" do
    setup do
      {:ok, wm: WorkingMemory.new("event_test", rebuild_from_signals: false)}
    end

    test "applies identity event from data.type", %{wm: wm} do
      signal = %{type: :identity_change, data: %{type: :identity, name: "Atlas"}}
      result = WorkingMemory.Core.apply_memory_event(signal, wm)
      assert result.name == "Atlas"
    end

    test "infers identity type from signal type", %{wm: wm} do
      signal = %{type: :identity_change, data: %{name: "Orion"}}
      result = WorkingMemory.Core.apply_memory_event(signal, wm)
      assert result.name == "Orion"
    end

    test "applies thought event", %{wm: wm} do
      signal = %{type: :thought_recorded, data: %{thought_preview: "Deep thinking"}}
      result = WorkingMemory.Core.apply_memory_event(signal, wm)
      assert length(result.recent_thoughts) == 1
      assert hd(result.recent_thoughts).content == "Deep thinking"
    end

    test "applies thought with data.type", %{wm: wm} do
      signal = %{type: nil, data: %{type: :thought, content: "Explicit thought"}}
      result = WorkingMemory.Core.apply_memory_event(signal, wm)
      assert length(result.recent_thoughts) == 1
      assert hd(result.recent_thoughts).content == "Explicit thought"
    end

    test "applies goal added event", %{wm: wm} do
      goal = %{id: "g1", description: "Learn Elixir", type: :short_term, priority: :medium}
      signal = %{type: nil, data: %{type: :goal, event_type: :added, goal: goal}}
      result = WorkingMemory.Core.apply_memory_event(signal, wm)
      assert length(result.active_goals) == 1
      assert hd(result.active_goals).description == "Learn Elixir"
    end

    test "applies goal achieved event (removes goal)", %{wm: wm} do
      wm = WorkingMemory.Core.set_goals(wm, [%{id: "g1", description: "Done"}])
      signal = %{type: nil, data: %{type: :goal, event_type: :achieved, goal: %{id: "g1"}}}
      result = WorkingMemory.Core.apply_memory_event(signal, wm)
      assert result.active_goals == []
    end

    test "applies relationship event", %{wm: wm} do
      signal = %{
        type: :relationship_changed,
        data: %{human_name: "Alice", context: "Collaborator"}
      }

      result = WorkingMemory.Core.apply_memory_event(signal, wm)
      assert result.current_human == "Alice"
      assert result.relationship_context == "Collaborator"
    end

    test "applies engagement event", %{wm: wm} do
      signal = %{type: :engagement_changed, data: %{level: 0.9}}
      result = WorkingMemory.Core.apply_memory_event(signal, wm)
      assert result.engagement_level == 0.9
    end

    test "ignores non-numeric engagement", %{wm: wm} do
      signal = %{type: :engagement_changed, data: %{level: "high"}}
      result = WorkingMemory.Core.apply_memory_event(signal, wm)
      assert result.engagement_level == 0.5
    end

    test "applies concern added event", %{wm: wm} do
      signal = %{type: :concern_added, data: %{concern: "Memory usage", action: :added}}
      result = WorkingMemory.Core.apply_memory_event(signal, wm)
      assert length(result.concerns) == 1
    end

    test "applies concern resolved event", %{wm: wm} do
      wm = WorkingMemory.add_concern(wm, "Memory usage")
      signal = %{type: :concern_resolved, data: %{concern: "Memory usage", action: :resolved}}
      result = WorkingMemory.Core.apply_memory_event(signal, wm)
      assert result.concerns == []
    end

    test "applies curiosity added event", %{wm: wm} do
      signal = %{type: :curiosity_added, data: %{item: "Quantum computing", action: :added}}
      result = WorkingMemory.Core.apply_memory_event(signal, wm)
      assert length(result.curiosity) == 1
    end

    test "applies curiosity satisfied event", %{wm: wm} do
      wm = WorkingMemory.add_curiosity(wm, "Quantum computing")

      signal = %{
        type: :curiosity_satisfied,
        data: %{item: "Quantum computing", action: :satisfied}
      }

      result = WorkingMemory.Core.apply_memory_event(signal, wm)
      assert result.curiosity == []
    end

    test "applies conversation event", %{wm: wm} do
      conv = %{topic: "Elixir OTP", turn_count: 5}
      signal = %{type: :conversation_changed, data: %{conversation: conv}}
      result = WorkingMemory.Core.apply_memory_event(signal, wm)
      assert result.current_conversation == conv
    end

    test "ignores unknown event types", %{wm: wm} do
      signal = %{type: :unknown_signal, data: %{foo: "bar"}}
      result = WorkingMemory.Core.apply_memory_event(signal, wm)
      assert result == wm
    end

    test "handles signal without :type field (legacy format)", %{wm: wm} do
      signal = %{data: %{type: :identity, name: "Legacy"}}
      result = WorkingMemory.Core.apply_memory_event(signal, wm)
      assert result.name == "Legacy"
    end

    test "handles completely invalid signal", %{wm: wm} do
      result = WorkingMemory.Core.apply_memory_event(:garbage, wm)
      assert result == wm
    end
  end

  # ============================================================================
  # Rebuild Integration (new/2 with rebuild_from_signals)
  # ============================================================================

  describe "new/2 with rebuild_from_signals" do
    test "defaults to true and gracefully returns base when signals not running" do
      wm = WorkingMemory.new("rebuild_test")
      assert wm.agent_id == "rebuild_test"
      assert wm.recent_thoughts == []
    end

    test "can be explicitly disabled" do
      wm = WorkingMemory.new("no_rebuild", rebuild_from_signals: false)
      assert wm.agent_id == "no_rebuild"
    end
  end
end
