defmodule Arbor.Dashboard.Auth do
  @moduledoc """
  HTTP Basic Auth plug for the Arbor Dashboard.

  Reads credentials from environment variables:
  - `DASHBOARD_USER` (default: "arbor")
  - `DASHBOARD_PASS` (required in prod — no default)

  A password alone turns authentication on, in every environment. A blank
  password is never accepted.

  Without a password there is nothing to check a request against:
  - prod (`require_auth: true`) refuses every request with a 503, whatever
    credentials it carries
  - dev/test skips authentication, unless there is a user name. That asks for a
    login, so it is refused like in prod
  """

  import Plug.Conn

  @behaviour Plug

  @default_user "arbor"

  @impl true
  def init(opts), do: opts

  @impl true
  def call(conn, _opts) do
    case get_credentials() do
      :skip ->
        # Dev/test without credentials configured — allow access
        conn

      :deny_all ->
        # There is no password to compare with, so no credential may pass.
        conn
        |> send_resp(503, "Dashboard authentication required but DASHBOARD_PASS is not set")
        |> halt()

      {username, password} ->
        # H6: Use constant-time comparison to prevent timing attacks.
        case Plug.BasicAuth.parse_basic_auth(conn) do
          {given_user, given_pass}
          when is_binary(given_user) and is_binary(given_pass) ->
            if Plug.Crypto.secure_compare(given_user, username) and
                 Plug.Crypto.secure_compare(given_pass, password) do
              conn
            else
              conn
              |> Plug.BasicAuth.request_basic_auth(realm: "Arbor Dashboard")
              |> halt()
            end

          _ ->
            conn
            |> Plug.BasicAuth.request_basic_auth(realm: "Arbor Dashboard")
            |> halt()
        end
    end
  end

  defp get_credentials do
    user = Application.get_env(:arbor_dashboard, :auth_user) || System.get_env("DASHBOARD_USER")
    pass = Application.get_env(:arbor_dashboard, :auth_pass) || System.get_env("DASHBOARD_PASS")

    cond do
      # Password configured — enforce auth
      pass not in [nil, ""] ->
        {if(user in [nil, ""], do: @default_user, else: user), pass}

      # Production requires credentials
      Application.get_env(:arbor_dashboard, :require_auth, false) ->
        :deny_all

      # A user name asks for auth, and so do two blank values. Neither gives a
      # password to check
      user not in [nil, ""] or (user && pass) ->
        :deny_all

      # Dev/test without credentials — skip auth
      true ->
        :skip
    end
  end
end
