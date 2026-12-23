defmodule Arbor.Dashboard.Router do
  @moduledoc false

  use Arbor.Web.Router

  # The pinned LiveView logger inspects mount sessions without parameter filtering.
  # Every routed Dashboard LiveView disables that optional logger with `log: false`;
  # live_view_logging_security_regression_test.exs exercises the actual routed views.

  # LiveView signs this map into the page, where any script can read it, and lays
  # it over the cookie's session when a view mounts. The cookie already brings all
  # that a view needs, so a secret such as the session token must not be in here.
  # The page only names its user, so that it cannot reconnect under a login that
  # somebody else has made since in the same browser.
  @doc false
  def live_session_data(conn),
    do: %{"agent_id" => Plug.Conn.get_session(conn, "agent_id")}

  scope "/", Arbor.Dashboard.Live do
    arbor_browser_pipeline()

    live_session :dashboard,
      layout: {Arbor.Web.Layouts, :app},
      session: {__MODULE__, :live_session_data, []},
      on_mount: Arbor.Dashboard.Nav do
      live "/", ConversationLive
      live "/console", LandingLive
      live "/signals", SignalsLive
      live "/eval", EvalLive
      live "/consensus", ConsensusLive
      live "/events", EventsLive
      live "/agents", AgentsLive
      live "/monitor", MonitorLive
      live "/roadmap", RoadmapLive
      live "/home", ConversationLive
      live "/c/:engagement_id", ConversationLive
      live "/conversation/:agent_id", ConversationLive
      live "/channels", ChannelsLive
      live "/memory", MemoryLive
      live "/memory/:agent_id", MemoryLive
      live "/telemetry", TelemetryLive
      live "/settings", SettingsLive
    end
  end

  scope "/" do
    pipe_through :browser
    get "/chat", Arbor.Dashboard.LegacyChatController, :index
  end
end
