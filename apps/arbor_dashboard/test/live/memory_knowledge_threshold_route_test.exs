defmodule Arbor.Dashboard.Live.MemoryKnowledgeThresholdRouteTest do
  use Arbor.Dashboard.ConnCase, async: true

  alias Arbor.Dashboard.Live.MemoryLive
  alias Arbor.Memory
  alias Arbor.Memory.KnowledgeOps

  @moduletag :fast

  test "compiled knowledge view imports the named KnowledgeOps route" do
    Code.ensure_loaded!(MemoryLive)
    Code.ensure_loaded!(KnowledgeOps)
    Code.ensure_loaded!(Memory)

    beam = :code.which(MemoryLive)
    assert is_list(beam)
    assert {:ok, {MemoryLive, [imports: imports]}} = :beam_lib.chunks(beam, [:imports])

    assert {KnowledgeOps, :near_threshold_nodes, 2} in imports
    refute {Memory, :near_threshold_nodes, 2} in imports
    refute function_exported?(Memory, :near_threshold_nodes, 1)
    refute function_exported?(Memory, :near_threshold_nodes, 2)
  end

  test "knowledge tab keeps the empty fallback for an agent without a graph", %{conn: conn} do
    agent_id = "knowledge_threshold_missing_#{System.unique_integer([:positive])}"
    {:ok, view, _html} = live(conn, "/memory/#{agent_id}")

    html = render_click(view, "change-tab", %{"tab" => "knowledge"})

    assert html =~ "No near-threshold nodes"
  end
end
