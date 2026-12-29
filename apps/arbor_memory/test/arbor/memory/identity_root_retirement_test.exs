defmodule Arbor.Memory.IdentityRootRetirementTest do
  use ExUnit.Case, async: true

  @moduletag :fast

  @named_identity_arities [
    {:consolidate_identity, 1},
    {:consolidate_identity, 2},
    {:reflection_history, 1},
    {:reflection_history, 2},
    {:apply_accepted_change, 2},
    {:identity_history, 1},
    {:identity_history, 2},
    {:periodic_reflection, 1},
    {:deep_reflect, 1},
    {:deep_reflect, 2},
    {:detect_insights, 1},
    {:detect_insights, 2},
    {:detect_and_queue_insights, 1},
    {:detect_and_queue_insights, 2},
    {:detect_working_memory_insights, 1},
    {:detect_working_memory_insights, 2},
    {:rollback_identity, 1},
    {:rollback_identity, 2},
    {:read_self, 2}
  ]

  test "IdentityOps exposes exactly the named public operations" do
    owner = Arbor.Memory.IdentityOps
    Code.ensure_loaded!(owner)

    expected = [
      {:add_insight, 3},
      {:add_insight, 4},
      {:adjust_preference, 3},
      {:adjust_preference, 4},
      {:consolidate_identity, 1},
      {:consolidate_identity, 2},
      {:deduplicate_self_knowledge, 2},
      {:deserialize_preferences, 1},
      {:get_preferences, 1},
      {:get_self_knowledge, 1},
      {:inspect_preferences, 1},
      {:persist_self_knowledge_snapshot, 1},
      {:pin_memory, 2},
      {:pin_memory, 3},
      {:query_self, 2},
      {:read_self, 2},
      {:reflect, 2},
      {:reflect, 3},
      {:save_preferences_for_agent, 2},
      {:serialize_preferences, 1},
      {:serialize_self_knowledge, 1},
      {:unpin_memory, 2}
    ]

    assert owner.__info__(:functions) == Enum.sort(expected)
  end

  test "Memory root no longer exports the named identity operations" do
    root = Arbor.Memory
    Code.ensure_loaded!(root)

    forwarded =
      Enum.filter(@named_identity_arities, fn {function, arity} ->
        function_exported?(root, function, arity)
      end)

    assert forwarded == []
  end
end
