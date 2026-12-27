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

  test "IdentityOps retains every named identity operation" do
    owner = Arbor.Memory.IdentityOps
    Code.ensure_loaded!(owner)

    missing =
      Enum.reject(@named_identity_arities, fn {function, arity} ->
        function_exported?(owner, function, arity)
      end)

    assert missing == []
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
