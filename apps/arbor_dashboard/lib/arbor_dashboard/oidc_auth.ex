defmodule Arbor.Dashboard.OidcAuth do
  @moduledoc """
  OIDC authentication plug for the Arbor Dashboard.

  Replaces HTTP Basic Auth with OIDC Authorization Code + PKCE flow.

  ## Routes handled

  - `GET /auth/login` — redirects to OIDC provider
  - `GET /auth/callback` — handles provider callback, establishes session
  - `GET /auth/logout` — revokes the session token, closes the browser's open
    LiveViews and drops the session cookie

  ## Behavior

  - If OIDC is configured and user has no session → redirect to `/auth/login`
  - After a successful callback → redirect back to the path the browser was
    asking for when it was sent to log in, but only if that is a local path on
    this dashboard; a destination on another host, or one carrying a scheme, a
    backslash or a control character, lands on `/` instead
  - If OIDC is configured and user has session → pass through with `current_agent_id` assign
  - If OIDC is not configured and `require_auth` is false → establish a stable
    local-dev operator session so External Agents registration has a principal,
    but only for a Host that `Arbor.Web.LoopbackHost` allows
  - If OIDC is not configured and `require_auth` is true → fail closed (503)
  """

  import Plug.Conn

  alias Arbor.Dashboard.SessionAuth
  alias Arbor.Security.OIDC

  require Logger

  @behaviour Plug

  # Reuse the dashboard's existing no-OIDC principal. The `human_` prefix is
  # load-bearing for AuthDecision identity checks; do not invent a second id.
  #
  # The literal now lives in `Arbor.Contracts.Security.Identity` (L0) because
  # CLI Mix tasks in arbor_agent (L7) need the same principal and cannot depend
  # on this app (L9). Delegate rather than duplicate.
  @local_dev_operator_id Arbor.Contracts.Security.Identity.local_operator_id()
  @local_dev_operator_name "Local operator"

  @impl true
  def init(opts), do: opts

  @impl true
  def call(%{request_path: "/auth/login"} = conn, _opts) do
    handle_login(conn)
  end

  def call(%{request_path: "/auth/callback"} = conn, _opts) do
    handle_callback(conn)
  end

  def call(%{request_path: "/auth/logout"} = conn, _opts) do
    # Accept both GET and DELETE (Phoenix <.link method="delete"> sends DELETE)
    handle_logout(conn)
  end

  def call(conn, opts) do
    case oidc_provider() do
      nil ->
        if require_auth?(opts) do
          # P0-1: fail closed when no OIDC provider is configured but auth is required
          # (production sets require_auth: true). Returning the connection unchanged
          # here would expose the dashboard with no authentication at all.
          Logger.error(
            "[OidcAuth] require_auth is true but no OIDC provider is configured — denying access"
          )

          conn
          |> send_resp(
            503,
            "Dashboard authentication required but no OIDC provider configured"
          )
          |> halt()
        else
          # OIDC not configured and auth is not required — local-dev operator
          # session so dashboard actions that need a principal (External Agents)
          # work without inventing a second identity facade.
          maybe_establish_local_dev_operator(conn, opts)
        end

      _provider ->
        conn = fetch_session(conn)

        agent_id = get_session(conn, "agent_id")
        session_token = get_session(conn, "session_token")

        case SessionAuth.verify(agent_id, session_token) do
          :ok ->
            display_name = get_session(conn, "user_display_name")

            conn
            |> put_session("local_dev_operator", false)
            |> assign(:current_agent_id, agent_id)
            |> assign(:current_user_display_name, display_name)

          {:error, :unauthorized} ->
            return_to = safe_return_to(conn.request_path <> encode_query_string(conn))

            conn
            |> delete_session("agent_id")
            |> delete_session("user_display_name")
            |> delete_session("session_token")
            |> delete_session("local_dev_operator")
            |> assign(:current_agent_id, nil)
            |> assign(:current_user_display_name, nil)
            |> put_session("return_to", return_to)
            |> redirect_to("/auth/login")
            |> halt()
        end
    end
  end

  # --- Route handlers ---

  defp handle_login(conn) do
    case oidc_provider() do
      nil ->
        conn
        |> send_resp(404, "OIDC not configured")
        |> halt()

      provider ->
        state = OIDC.generate_state()
        nonce = OIDC.generate_nonce()
        redirect_uri = callback_uri(conn)

        case OIDC.build_authorize_url(provider, redirect_uri, state, nonce: nonce) do
          {:ok, authorize_url, code_verifier} ->
            conn
            |> fetch_session()
            |> put_session("oidc_state", state)
            |> put_session("oidc_nonce", nonce)
            |> put_session("oidc_code_verifier", code_verifier)
            |> redirect_to(authorize_url)
            |> halt()

          {:error, {:invalid_issuer, :scheme_not_allowed}} ->
            Logger.error(
              "[OidcAuth] Failed to build authorize URL: {:invalid_issuer, :scheme_not_allowed}"
            )

            conn
            |> send_resp(
              502,
              "OIDC issuer uses http://; set OIDC_ALLOW_HTTP=true for local providers"
            )
            |> halt()

          {:error, reason} ->
            Logger.error("[OidcAuth] Failed to build authorize URL: #{inspect(reason)}")

            conn
            |> send_resp(502, "Failed to reach OIDC provider")
            |> halt()
        end
    end
  end

  defp handle_callback(conn) do
    case oidc_provider() do
      nil ->
        conn
        |> send_resp(404, "OIDC not configured")
        |> halt()

      provider ->
        conn = conn |> fetch_session() |> fetch_query_params()
        params = conn.query_params
        stored_state = get_session(conn, "oidc_state")
        stored_nonce = get_session(conn, "oidc_nonce")
        code_verifier = get_session(conn, "oidc_code_verifier")
        verifying_provider = Map.put(provider, :expected_nonce, stored_nonce)

        with :ok <- verify_state(params["state"], stored_state),
             :ok <- verify_nonce_session(stored_nonce),
             {:ok, token_response} <-
               OIDC.exchange_code(
                 provider,
                 params["code"],
                 callback_uri(conn),
                 code_verifier
               ),
             {:ok, claims} <-
               OIDC.verify_token(
                 token_response["id_token"],
                 verifying_provider
               ),
             {:ok, agent_id, session_token} <-
               authenticate_browser_session(
                 token_response["id_token"],
                 verifying_provider,
                 claims
               ) do
          # The proof authenticates the login subject. Conversation ownership
          # resolves aliases after exact-subject authentication in Security.
          # Ensure user workspace directory exists
          ensure_workspace(agent_id)

          return_to = safe_return_to(get_session(conn, "return_to"))

          # Extract display name from OIDC claims (try common claim names)
          display_name =
            claims["name"] || claims["preferred_username"] || claims["email"] || agent_id

          conn
          |> delete_session("oidc_state")
          |> delete_session("oidc_nonce")
          |> delete_session("oidc_code_verifier")
          |> delete_session("return_to")
          |> put_session("agent_id", agent_id)
          |> put_session("user_display_name", display_name)
          |> put_session("session_token", session_token)
          |> put_session("live_socket_id", live_socket_id(conn))
          |> put_session("local_dev_operator", false)
          |> redirect_to(return_to)
          |> halt()
        else
          {:error, reason} ->
            Logger.error("[OidcAuth] Callback failed: #{inspect(reason)}")
            {status, message} = refusal(reason)

            conn
            |> delete_session("oidc_state")
            |> delete_session("oidc_nonce")
            |> delete_session("oidc_code_verifier")
            |> delete_session("agent_id")
            |> delete_session("session_token")
            |> delete_session("user_display_name")
            |> delete_session("local_dev_operator")
            |> send_resp(status, message)
            |> halt()
        end
    end
  end

  # The provider knows this person and Arbor's operator has not listed them.
  # Logging in again changes nothing, asking the operator does.
  defp refusal({:registration_failed, {:registration_denied, :oidc_subject_not_allowlisted}}) do
    {403,
     "Your login worked, but you are not on the list of people who may use this Arbor. " <>
       "Its operator can add you: Arbor's log says how."}
  end

  defp refusal(_reason), do: {401, "Authentication failed"}

  defp handle_logout(conn) do
    Logger.info("[OidcAuth] Logout requested, dropping session")

    conn = fetch_session(conn)

    # The cookie is only this browser's copy of the login, so end what it stands
    # for before dropping it. The token goes first: a LiveView that is closed
    # reconnects at once and must find it already dead.
    revoke_session_token(get_session(conn, "agent_id"), get_session(conn, "session_token"))
    close_live_sockets(conn, get_session(conn, "live_socket_id"))

    # Build OIDC end-session URL to also log out of the provider
    logout_url = build_end_session_url(conn)

    conn
    |> configure_session(drop: true)
    |> redirect_to(logout_url)
    |> halt()
  end

  # Neither of these may raise: the cookie has to be dropped whatever happens.
  defp revoke_session_token(_agent_id, nil), do: :ok

  defp revoke_session_token(agent_id, session_token) do
    with {:error, reason} <- SessionAuth.revoke(agent_id, session_token) do
      Logger.warning(
        "[OidcAuth] Logout: the session token was not revoked (#{inspect(reason)}); " <>
          "a copy of it can stay valid until it expires"
      )
    end
  end

  defp close_live_sockets(_conn, nil), do: :ok

  defp close_live_sockets(conn, live_socket_id) do
    :ok = Phoenix.Controller.endpoint_module(conn).broadcast(live_socket_id, "disconnect", %{})
  catch
    kind, reason ->
      Logger.warning(
        "[OidcAuth] Logout: open LiveViews were not closed (#{inspect({kind, reason})})"
      )
  end

  # The PubSub topic that closes this browser's LiveView sockets. It is kept
  # across a second login in the same browser, so that logout also reaches the
  # tabs opened before it.
  defp live_socket_id(conn) do
    get_session(conn, "live_socket_id") ||
      "dashboard_session:" <> Base.url_encode64(:crypto.strong_rand_bytes(16), padding: false)
  end

  defp build_end_session_url(conn) do
    case oidc_provider() do
      nil ->
        "/"

      provider ->
        issuer = provider[:issuer] || provider["issuer"]
        # Zitadel and most OIDC providers support the end_session_endpoint
        end_session = "#{issuer}/oidc/v1/end_session"
        post_logout = "#{conn.scheme}://#{conn.host}#{port_suffix(conn.scheme, conn.port)}/"

        "#{end_session}?post_logout_redirect_uri=#{URI.encode_www_form(post_logout)}"
    end
  end

  # --- Helpers ---

  defp verify_state(nil, _stored), do: {:error, :missing_state}
  defp verify_state(_given, nil), do: {:error, :no_stored_state}

  defp verify_state(given, stored) do
    if Plug.Crypto.secure_compare(given, stored) do
      :ok
    else
      {:error, :state_mismatch}
    end
  end

  defp verify_nonce_session(nonce)
       when is_binary(nonce) and byte_size(nonce) in 1..1_024 do
    if String.valid?(nonce), do: :ok, else: {:error, :invalid_nonce}
  end

  defp verify_nonce_session(_nonce), do: {:error, :invalid_nonce}

  defp ensure_workspace(agent_id) do
    workspace = Arbor.Contracts.TenantContext.default_workspace_root(agent_id)
    File.mkdir_p(workspace)
  rescue
    _ -> :ok
  end

  defp authenticate_browser_session(id_token, provider, claims) do
    with {:ok, agent_id, authority} <- Arbor.Security.OIDC.authenticate_token(id_token, provider) do
      try do
        case Arbor.Security.issue_human_session_token(
               agent_id,
               authority,
               session_token_expiry_opts(claims)
             ) do
          {:ok, token} -> {:ok, agent_id, token}
          {:error, _} = error -> error
        end
      after
        _ = Arbor.Security.close_signing_authority(authority)
      end
    end
  end

  defp session_token_expiry_opts(claims) do
    case Map.get(claims, "exp") || Map.get(claims, :exp) do
      expires_at when is_integer(expires_at) -> [max_expires_at: expires_at]
      _ -> []
    end
  end

  @doc false
  def configured?, do: oidc_provider() != nil

  defp oidc_provider do
    case OIDC.providers() do
      [provider | _] -> provider
      _ -> nil
    end
  end

  # `require_auth` resolution, in precedence order:
  #
  #   1. an explicit `:require_auth` plug option (compile-time, per-call) — used
  #      by tests to exercise the fail-closed branch WITHOUT mutating the global
  #      `:arbor_dashboard, :require_auth` app env. The global env is process-wide
  #      mutable state; flipping it from one (even `async: false`) test races with
  #      concurrently-running LiveView mount requests in other test modules, which
  #      then hit the 503 fail-closed path mid-request. That race is exactly what
  #      produced the CI-only ConsensusLive `Arbor.ErrorView` 500s.
  #   2. the application env (production sets `require_auth: true` via runtime.exs).
  #   3. default: false (dev/test open access).
  defp require_auth?(opts) do
    case Keyword.fetch(opts, :require_auth) do
      {:ok, value} -> value
      :error -> Application.get_env(:arbor_dashboard, :require_auth, false)
    end
  end

  @doc """
  Stable principal used when OIDC is unset and `require_auth` is false.

  Exposed so dashboard tests can assert the same id the plug writes.
  """
  @spec local_dev_operator_id() :: String.t()
  def local_dev_operator_id, do: @local_dev_operator_id

  @doc "Whether this dashboard works without a login and lets a local operator in."
  @spec local_dev_operator_enabled?() :: boolean()
  def local_dev_operator_enabled?, do: not configured?() and local_dev_operator?([]) == true

  defp local_dev_operator?(opts) do
    case Keyword.fetch(opts, :local_dev_operator) do
      {:ok, value} ->
        value

      :error ->
        Application.get_env(:arbor_dashboard, :local_dev_operator, false)
    end
  end

  # The endpoint has already refused any other Host. This is the step that turns
  # a bare request into the operator, so it does not rely on that alone.
  defp maybe_establish_local_dev_operator(conn, opts) do
    if local_dev_operator?(opts) and Arbor.Web.LoopbackHost.allowed_host?(conn.host) do
      conn = fetch_session(conn)
      agent_id = get_session(conn, "agent_id") || @local_dev_operator_id
      display_name = get_session(conn, "user_display_name") || @local_dev_operator_name
      local_dev_operator? = agent_id == @local_dev_operator_id

      conn
      |> put_session("agent_id", agent_id)
      |> put_session("user_display_name", display_name)
      |> put_session("local_dev_operator", local_dev_operator?)
      |> assign(:current_agent_id, agent_id)
      |> assign(:current_user_display_name, display_name)
    else
      conn
    end
  end

  @doc """
  Capabilities granted on every OIDC login.

  This list is the OIDC login policy: any resource here is granted to *every*
  user who completes the OIDC flow, regardless of role. It must remain
  least-privilege — only capabilities that genuinely apply to all authenticated
  users (e.g. ambient signal subscriptions) belong here. Administrative
  capabilities must come from explicit role-to-capability mapping via
  `Arbor.Security.assign_role/2`, not from the act of logging in.

  Exposed as a public function so the H11 regression test can inspect the
  policy directly without needing the full `Arbor.Security` runtime in
  dashboard tests.
  """
  @spec login_grant_resources() :: [String.t()]
  def login_grant_resources do
    [
      "arbor://signals/subscribe/security"
    ]
  end

  defp callback_uri(conn) do
    scheme = if conn.scheme == :https, do: "https", else: "http"
    host = conn.host
    port_suffix = port_suffix(conn.scheme, conn.port)
    "#{scheme}://#{host}#{port_suffix}/auth/callback"
  end

  defp port_suffix(:https, 443), do: ""
  defp port_suffix(:http, 80), do: ""
  defp port_suffix(_, port), do: ":#{port}"

  defp redirect_to(conn, url) do
    conn
    |> put_resp_header("location", url)
    |> send_resp(302, "")
  end

  # Post-login destination gate. `return_to` is attacker-influenced on both
  # sides: it is written from the raw request target of an unauthenticated
  # request and read back out of the session cookie after the provider
  # callback. Both sides go through this function, so only a path on this
  # dashboard can reach the `location` header; anything else lands on "/".
  #
  # A local path is "/" followed by visible ASCII, with no second leading slash
  # and no backslash anywhere:
  #
  #   * browsers resolve "//host" and "/\host" against another host;
  #   * they drop tab, CR and LF before resolving and trim leading controls and
  #     spaces, so "/<tab>/host" is "//host" to them;
  #   * a browser percent-encodes spaces, controls and non-ASCII in the request
  #     target it sends, so refusing those bytes costs no legitimate deep link.
  #
  # "/%09" is refused as well, matching the local-redirect guard behind
  # `Phoenix.Controller.redirect(conn, to: path)`. `URI.parse/1` is a second,
  # independent check that no scheme or authority is left.
  defp safe_return_to(value) when is_binary(value) do
    if local_path?(value), do: value, else: "/"
  end

  defp safe_return_to(_value), do: "/"

  defp local_path?("/" <> rest = path) do
    not String.starts_with?(rest, ["/", "\\"]) and
      visible_ascii_without_backslash?(rest) and
      not String.contains?(path, "/%09") and
      match?(%URI{scheme: nil, userinfo: nil, host: nil, port: nil}, URI.parse(path))
  end

  defp local_path?(_value), do: false

  defp visible_ascii_without_backslash?(<<byte, rest::binary>>)
       when byte in 0x21..0x7E and byte != ?\\,
       do: visible_ascii_without_backslash?(rest)

  defp visible_ascii_without_backslash?(rest), do: rest == <<>>

  defp encode_query_string(%{query_string: ""}), do: ""
  defp encode_query_string(%{query_string: qs}), do: "?" <> qs
end
