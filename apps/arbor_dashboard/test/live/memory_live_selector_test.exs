defmodule Arbor.Dashboard.Live.MemoryLiveSelectorTest do
  use Arbor.Dashboard.ConnCase, async: false

  alias Arbor.Dashboard.ChatState

  @moduletag :fast
  @graph_table :arbor_memory_graphs
  @working_table :arbor_working_memory
  @recent_table :arbor_chat_recent

  setup do
    ChatState.init()
    prior_recent = :ets.lookup(@recent_table, :recent_list)
    :ets.insert(@recent_table, {:recent_list, []})

    for table <- [@graph_table, @working_table], :ets.whereis(table) == :undefined do
      :ets.new(table, [:named_table, :public, :set])
    end

    suffix = System.unique_integer([:positive])

    ids = %{
      recent: "memory_selector_recent_#{suffix}",
      graph: "memory_selector_graph_#{suffix}",
      working: "memory_selector_working_#{suffix}",
      duplicate: "memory_selector_duplicate_#{suffix}",
      refreshed: "memory_selector_refreshed_#{suffix}",
      nonbinary: {:memory_selector_nonbinary, suffix}
    }

    on_exit(fn ->
      for table <- [@graph_table, @working_table],
          :ets.whereis(table) != :undefined,
          key <- Map.values(ids) do
        :ets.delete(table, key)
      end

      if :ets.whereis(@recent_table) != :undefined do
        case prior_recent do
          [] -> :ets.delete(@recent_table, :recent_list)
          [row] -> :ets.insert(@recent_table, row)
        end
      end
    end)

    {:ok, ids: ids}
  end

  test "mount and refresh keep recent agents first and merge binary cache IDs", %{
    conn: conn,
    ids: ids
  } do
    ChatState.touch_agent(ids.recent)
    ChatState.touch_agent(ids.recent)

    for id <- [ids.recent, ids.graph, ids.duplicate, ids.nonbinary] do
      :ets.insert(@graph_table, {id, :fixture})
    end

    for id <- [ids.working, ids.duplicate] do
      :ets.insert(@working_table, {id, :fixture})
    end

    {:ok, view, html} = live(conn, "/memory")
    assert_selector(html, ids, [ids.recent, ids.graph, ids.working, ids.duplicate])

    :ets.insert(@working_table, {ids.refreshed, :fixture})
    refreshed_html = render_click(view, "refresh")

    assert_selector(refreshed_html, ids, [
      ids.recent,
      ids.graph,
      ids.working,
      ids.duplicate,
      ids.refreshed
    ])
  end

  defp assert_selector(html, ids, expected_ids) do
    button_text =
      ~r/<button\s+phx-click="select-agent"[^>]*>(.*?)<\/button>/s
      |> Regex.scan(html, capture: :all_but_first)
      |> Enum.map(fn [contents] -> Regex.replace(~r/<[^>]+>/, contents, "") end)

    assert button_text != []
    assert hd(button_text) =~ ids.recent
    assert Enum.count(button_text, &String.contains?(&1, ids.recent)) == 1
    assert Enum.count(button_text, &String.contains?(&1, ids.duplicate)) == 1
    refute html =~ "memory_selector_nonbinary"

    assert hd(button_text) =~ "2 messages"

    for id <- expected_ids -- [ids.recent] do
      assert Enum.count(button_text, &String.contains?(&1, id)) == 1
      text = Enum.find(button_text, &String.contains?(&1, id))
      refute text =~ "Last seen:"
      refute text =~ "messages"
    end
  end
end
