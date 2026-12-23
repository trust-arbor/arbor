defmodule Arbor.Gateway.Router do
  @moduledoc """
  Main HTTP router for the Arbor Gateway.

  Routes requests to specialized sub-routers by namespace:

  - `/health` — liveness check
  - `/api/memory/*` — memory operations for bridged agents
  - `/api/dev/*` — development tools (recompile, info; HTTP eval is refused)
  - `/api/signals/*` — signal ingestion from external sources (hooks, etc.)
  - `/mcp` — MCP server for progressive-disclosure Arbor tools (authenticated)
  """

  use Plug.Router

  alias Arbor.Gateway.Auth
  alias Arbor.Gateway.JwtAuth
  alias Arbor.Gateway.SignedRequestAuth

  # Coding readiness owns a 35-second callback budget around a 30-second
  # validation admission probe. Keep the outer MCP transport strictly larger
  # so it can return the owned timeout result instead of terminating a
  # legitimate probe at the same deadline.
  @mcp_handler_call_timeout_ms Application.compile_env(
                                 :arbor_gateway,
                                 :mcp_handler_call_timeout_ms,
                                 45_000
                               )

  @doc "The MCP handler call budget (ms); the HTTP idle timeout must exceed it."
  @spec handler_call_timeout_ms() :: pos_integer()
  def handler_call_timeout_ms, do: @mcp_handler_call_timeout_ms

  @mcp_http_init_opts [
    handler: Arbor.Gateway.MCP.Handler,
    handler_opts: {Arbor.Gateway.MCP.Handler, :handler_opts_from_conn, []},
    handler_call_timeout: @mcp_handler_call_timeout_ms,
    server_info: %{name: "arbor", version: "0.1.0"},
    protocol_mode: :legacy_only,
    sse_enabled: true,
    cors_enabled: false,
    # Binds each session to the caller that created it. Without this option
    # ExMCP stores no principal and lets any authenticated caller use any
    # session id.
    principal_id: {__MODULE__, :mcp_principal_id, []}
  ]

  plug(Plug.Logger)
  plug(:match)
  # L (codex rate-limit.gateway-auth-failures-before-limiter): the IP-keyed rate
  # limiter must run BEFORE authentication so that FAILED auth attempts are also
  # counted — otherwise auth plugs halt the conn first and brute-force/credential
  # stuffing attempts never hit the limiter. (Skips /health so monitoring probes
  # aren't throttled.)
  plug(:rate_limit_unless_health)
  plug(Arbor.Gateway.Chat.TerminalLogin)
  # M (codex authn.signed-request-body-parser-order): signed-request verification
  # must run BEFORE body parsing so the Ed25519 signature is verified over the
  # RAW request body and bound to exactly what downstream routes consume. The
  # plug caches the raw body in `assigns[:raw_body]`; :conditional_parsers then
  # reuses it via the cached body_reader (so the stream isn't consumed twice).
  plug(:try_signed_request_auth)
  plug(:try_jwt_auth)
  plug(:require_auth_unless_health)
  # After every authentication plug, so that nothing is decoded for a caller
  # that is refused.
  plug(:conditional_parsers)
  plug(:dispatch)

  get "/health" do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(200, Jason.encode!(%{status: "ok", service: "arbor_gateway"}))
  end

  # MCP endpoint — ExMCP handles its own body parsing
  # C1: CORS disabled — MCP is authenticated and should not accept browser-origin requests
  forward("/mcp",
    to: ExMCP.HttpPlug,
    init_opts: @mcp_http_init_opts
  )

  forward("/api/memory", to: Arbor.Gateway.Memory.Router)
  forward("/api/signals", to: Arbor.Gateway.Signals.Router)
  # Streaming chat for external clients (TUI, mobile): WS upgrade at
  # /api/chat/socket — see 0-inbox/gateway-chat-api.md.
  forward("/api/chat", to: Arbor.Gateway.Chat.Router)
  # H4: Dev eval endpoint only compiled into dev/test builds
  if Mix.env() in [:dev, :test] do
    forward("/api/dev", to: Arbor.Gateway.Dev.Router)
  end

  match _ do
    send_resp(conn, 404, "Not found")
  end

  # Rate limit everything except the liveness probe. Runs before auth so failed
  # authentication attempts are counted (brute-force hardening).
  defp rate_limit_unless_health(%{request_path: "/health"} = conn, _opts), do: conn
  defp rate_limit_unless_health(conn, _opts), do: Arbor.Gateway.RateLimiter.call(conn, [])

  # Skip body parsing for MCP routes (ExMCP handles its own parsing) and for
  # the liveness probe, which needs no credentials.
  # SignedRequestAuth reads every other body, so one limit holds for all of
  # them. A signed request's body is there already: the request stream isn't
  # consumed twice, and the parsed body is exactly the bytes whose signature was
  # verified.
  @parsers_opts Plug.Parsers.init(
                  parsers: [:json],
                  json_decoder: Jason,
                  body_reader: {__MODULE__, :cached_body_reader, []}
                )
  defp conditional_parsers(%{request_path: "/health"} = conn, _opts), do: conn
  defp conditional_parsers(%{request_path: "/mcp" <> _} = conn, _opts), do: conn

  defp conditional_parsers(conn, _opts) do
    case SignedRequestAuth.cache_body(conn) do
      %{halted: true} = conn -> conn
      conn -> Plug.Parsers.call(conn, @parsers_opts)
    end
  end

  @doc false
  def cached_body_reader(conn, opts) do
    case conn.assigns do
      %{raw_body: body} when is_binary(body) -> {:ok, body, conn}
      _ -> Plug.Conn.read_body(conn, opts)
    end
  end

  @doc false
  def mcp_http_init_opts, do: @mcp_http_init_opts

  @doc """
  The principal that owns an `/mcp` session. `ExMCP.HttpPlug` calls this on
  every request, and answers 404 when it differs from the session's.

  It is the authenticated `:agent_id` (signed request or JWT) or else the
  fingerprint of the API key that `Arbor.Gateway.Auth` accepted. The gateway
  has one API key, so all its holders are the same principal.

  Raises when the request has neither, which the authentication plugs rule
  out. ExMCP then answers 500. Returning `nil` instead would create a session
  that every other request without a principal could use.
  """
  @spec mcp_principal_id(Plug.Conn.t(), term(), term()) :: String.t()
  def mcp_principal_id(%Plug.Conn{assigns: assigns}, _request, _token_info) do
    case assigns do
      %{agent_id: agent_id} when is_binary(agent_id) and agent_id != "" -> agent_id
      %{api_key_principal: principal} when is_binary(principal) -> principal
      _ -> raise ArgumentError, "MCP request has no authenticated principal"
    end
  end

  # Try SignedRequest auth before JWT — non-destructive passthrough.
  # External agents (Claude Code, etc.) authenticate per-request via Ed25519
  # signatures over method+path+body, with the public key registered via the
  # dashboard "External Agents" UI.
  defp try_signed_request_auth(%{request_path: "/health"} = conn, _opts), do: conn

  # Agent-lifecycle routes that need a human's lifecycle authority (decision
  # 2026-10-08 D2) verify their signature through the one-step
  # verify-and-open operation instead of the plain verifier: verification
  # consumes the nonce, so the authority cannot be opened afterwards.
  defp try_signed_request_auth(conn, _opts) do
    SignedRequestAuth.call(conn,
      agent_lifecycle_authority: Arbor.Gateway.Chat.Lifecycle.authority_route?(conn)
    )
  end

  # Try JWT bearer token auth before API key auth — non-destructive passthrough
  defp try_jwt_auth(%{request_path: "/health"} = conn, _opts), do: conn
  defp try_jwt_auth(%{assigns: %{signed_request_authenticated: true}} = conn, _opts), do: conn
  defp try_jwt_auth(conn, _opts), do: JwtAuth.call(conn, [])

  # Skip auth for health check only — all other endpoints require auth.
  # Three accepted credentials in priority order:
  #   1. SignedRequest (Ed25519 per-request signature, for external agents)
  #   2. JWT bearer (OIDC, for human dashboard sessions)
  #   3. API key (shared secret, for machine-to-machine clients)
  defp require_auth_unless_health(%{request_path: "/health"} = conn, _opts), do: conn

  defp require_auth_unless_health(
         %{
           method: "GET",
           request_path: "/api/chat/socket",
           private: %{terminal_conversation: true}
         } = conn,
         _opts
       ),
       do: conn

  defp require_auth_unless_health(
         %{assigns: %{signed_request_authenticated: true}} = conn,
         _opts
       ),
       do: conn

  defp require_auth_unless_health(%{assigns: %{jwt_authenticated: true}} = conn, _opts), do: conn
  defp require_auth_unless_health(conn, _opts), do: Auth.call(conn, [])
end
