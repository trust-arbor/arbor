defmodule Arbor.Memory.KnowledgeFacadeRetirementTest do
  use ExUnit.Case, async: true

  alias Arbor.Memory
  alias Arbor.Memory.KnowledgeOps

  @moduletag :fast

  @retired_arities [
    {:reinforce_knowledge, 2},
    {:search_knowledge, 2},
    {:search_knowledge, 3},
    {:get_pending_proposals, 1},
    {:approve_pending, 2},
    {:reject_pending, 2},
    {:preview_consolidation, 1},
    {:preview_consolidation, 2}
  ]

  test "Memory no longer exports retired knowledge facade arities" do
    assert Code.ensure_loaded?(Memory)

    for {function, arity} <- @retired_arities do
      refute function_exported?(Memory, function, arity)
    end
  end

  test "KnowledgeOps no longer exports retired knowledge facade arities" do
    assert Code.ensure_loaded?(KnowledgeOps)

    for {function, arity} <- @retired_arities do
      refute function_exported?(KnowledgeOps, function, arity)
    end
  end
end
