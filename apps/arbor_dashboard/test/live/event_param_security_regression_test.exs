defmodule Arbor.Dashboard.Live.EventParamSecurityRegressionTest do
  # A browser can send any value with an event, whatever the page offers. These
  # handlers made an atom of whatever came: a name the VM did not know crashed the
  # view, and one it happened to know was taken for a tab, a filter or a skill.
  # The same defect in channel creation is covered with the other mutations, in
  # mutation_authorization_security_regression_test.exs.
  use Arbor.Dashboard.ConnCase, async: false

  alias Arbor.Persistence.Event
  alias Arbor.Persistence.EventLog.ETS, as: EventLog

  @moduletag :fast

  # {page, event, its parameter, where the view keeps the choice}
  @controls [
    {"/consensus", "select-tab", "tab", [:tab]},
    {"/consensus", "filter-status", "status", [:status_filter]},
    {"/events", "filter-category", "category", [:category_filter]},
    {"/memory/agent_event_params", "toggle-section", "section", [:expanded_section]},
    {"/monitor", "select_skill", "skill", [:monitor_state, :selected_skill]}
  ]

  # The events page offers the categories it finds in the history, the monitor page
  # the skills of a running monitor.
  setup do
    if Process.whereis(Arbor.Monitor.MetricsStore) == nil,
      do: start_supervised!(Arbor.Monitor.MetricsStore)

    log = __MODULE__.EventLog
    previous = Application.fetch_env(:arbor_historian, :durable_event_log_target)
    start_supervised!({EventLog, name: log})

    for stream <- ["global", "category:security"] do
      event = Event.new(stream, "security:authorization_denied", %{})
      {:ok, _} = EventLog.append(stream, event, name: log)
    end

    Application.put_env(:arbor_historian, :durable_event_log_target, %{
      name: log,
      backend: EventLog,
      opts: []
    })

    on_exit(fn ->
      case previous do
        {:ok, target} -> Application.put_env(:arbor_historian, :durable_event_log_target, target)
        :error -> Application.delete_env(:arbor_historian, :durable_event_log_target)
      end
    end)
  end

  for {page, event, _param, _path} = control <- @controls do
    @control control

    test "security regression: #{page} #{event} survives and ignores what names no atom", %{
      conn: conn
    } do
      # The second one is no string at all, which a forged event can carry too.
      assert_ignored(conn, @control, ["no_such_atom_#{System.unique_integer([:positive])}", 1])
    end

    test "security regression: #{page} #{event} ignores an atom that it does not offer", %{
      conn: conn
    } do
      assert_ignored(conn, @control, ["node", "Elixir.System"])
    end

    test "#{page} #{event} accepts every value that it offers", %{conn: conn} do
      {:ok, view, _html} = live(conn, elem(@control, 0))
      values = offered(view, @control)
      assert length(values) > 1

      for value <- values, do: assert({value, choose(view, @control, value)} == {value, value})
    end
  end

  defp assert_ignored(conn, {page, event, param, _path} = control, values) do
    {:ok, view, _html} = live(conn, page)
    # Not the initial choice, so that a reset would show as well.
    choice = choose(view, control, view |> offered(control) |> List.last())

    for value <- values do
      render_hook(view, event, %{param => value})
      assert {value, choice(view, control)} == {value, choice}
    end
  end

  defp offered(view, {_page, event, param, _path}) do
    view
    |> render()
    |> Floki.parse_document!()
    |> Floki.attribute(~s([phx-click="#{event}"]), "phx-value-#{param}")
    |> Enum.uniq()
  end

  defp choose(view, {_page, event, param, _path} = control, value) do
    render_click(view, event, %{param => value})
    choice(view, control)
  end

  defp choice(view, {_page, _event, _param, path}),
    do: :sys.get_state(view.pid).socket.assigns |> get_in(path) |> to_string()
end
