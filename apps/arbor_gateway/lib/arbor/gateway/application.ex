defmodule Arbor.Gateway.Application do
  @moduledoc """
  Application supervisor for the Arbor Gateway.

  Starts the HTTP server that serves as the single HTTP entry point
  for Arbor — MCP, memory, chat, signals, and (in dev/test) tools.
  """

  use Application

  require Logger

  @impl true
  def start(_type, _args) do
    # The API key committed in config/dev.exs is public: refuse to start with it
    # anywhere but on a development node bound to loopback.
    case Arbor.Gateway.CommittedDevKey.admit() do
      :ok ->
        start_supervisor()

      {:error, message} ->
        Logger.error("Arbor Gateway refused to start: #{message}")
        {:error, {:committed_dev_key_refused, message}}
    end
  end

  defp start_supervisor do
    # MCP client supervisor (always started — manages external MCP connections)
    mcp_children =
      if Application.get_env(:arbor_gateway, :mcp_client_enabled, true) do
        [{Arbor.Gateway.MCP.ClientSupervisor, []}]
      else
        []
      end

    http_children =
      if Application.get_env(:arbor_gateway, :start_server, true) do
        port = Application.get_env(:arbor_gateway, :port, 4000)

        if port_available?(port) do
          bind_ip = Application.get_env(:arbor_gateway, :bind_ip, {127, 0, 0, 1})
          Logger.info("Starting Arbor Gateway HTTP server on #{:inet.ntoa(bind_ip)}:#{port}")

          options =
            Arbor.Gateway.HttpServerOptions.build(
              port: port,
              ip: bind_ip,
              handler_call_timeout_ms: Arbor.Gateway.Router.handler_call_timeout_ms(),
              http_idle_timeout_ms: Application.get_env(:arbor_gateway, :http_idle_timeout_ms)
            )

          [{Plug.Cowboy, scheme: :http, plug: Arbor.Gateway.Router, options: options}]
        else
          Logger.warning("Port #{port} already in use, starting Gateway without HTTP server")
          []
        end
      else
        []
      end

    # Endpoint registry for agent-to-agent MCP
    endpoint_children = [{Arbor.Gateway.MCP.EndpointRegistry, []}]

    lifecycle_children = [Arbor.Gateway.Chat.LifecycleAuthority]

    # Owns the rate limiter's ETS table. It is listed before the HTTP server
    # so that the table exists before the first request can arrive; without
    # it the limiter refuses every request it would have counted (503).
    rate_limiter_children = [Arbor.Gateway.RateLimiter.Owner]

    children =
      mcp_children ++
        endpoint_children ++ lifecycle_children ++ rate_limiter_children ++ http_children

    opts = [strategy: :one_for_one, name: Arbor.Gateway.Supervisor]
    Supervisor.start_link(children, opts)
  end

  defp port_available?(port) do
    case :gen_tcp.listen(port, [:binary, active: false, reuseaddr: true]) do
      {:ok, socket} ->
        :gen_tcp.close(socket)
        true

      {:error, :eaddrinuse} ->
        false
    end
  end
end
