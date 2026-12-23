defmodule Arbor.Web.SessionCookieSecurityRegressionTest do
  # The session cookie was signed but not encrypted, so whoever saw one could read
  # the login token inside, and an endpoint could not set its SameSite or Secure.
  use ExUnit.Case, async: false

  import Plug.Test

  @moduletag :fast
  @secret "private-session-marker"

  # Keeps `?remember=` in the session and answers with what the session holds.
  defmodule Notebook do
    import Plug.Conn

    def init(opts), do: opts

    def call(conn, _opts) do
      conn = conn |> fetch_session() |> fetch_query_params()

      conn =
        case conn.query_params do
          %{"remember" => value} -> put_session(conn, "note", value)
          _ -> conn
        end

      send_resp(conn, 200, get_session(conn, "note") || "")
    end
  end

  defmodule Endpoint do
    use Arbor.Web.Endpoint, otp_app: :arbor_web
    plug(Notebook)
  end

  defmodule CustomEndpoint do
    use Arbor.Web.Endpoint,
      otp_app: :arbor_web,
      same_site: "Strict",
      secure: true,
      max_age: 600

    plug(Notebook)
  end

  setup do
    for endpoint <- [Endpoint, CustomEndpoint] do
      previous = Application.fetch_env(:arbor_web, endpoint)

      Application.put_env(:arbor_web, endpoint,
        server: false,
        secret_key_base: String.duplicate("test-only-secret", 8)
      )

      start_supervised!(endpoint)

      on_exit(fn ->
        case previous do
          {:ok, value} -> Application.put_env(:arbor_web, endpoint, value)
          :error -> Application.delete_env(:arbor_web, endpoint)
        end
      end)
    end

    :ok
  end

  test "security regression: the session cookie does not show what it holds" do
    response = remember(Endpoint)
    cookie = response.resp_cookies["_arbor_arbor_web_key"].value

    refute readable(cookie) =~ @secret
    assert Endpoint.call(recycle_cookies(conn(:get, "/"), response), []).resp_body == @secret
  end

  test "security regression: the cookie is SameSite=Lax and hidden from scripts by default" do
    attributes = cookie_attributes(remember(Endpoint))

    assert "samesite=lax" in attributes
    assert "httponly" in attributes
    refute "secure" in attributes
  end

  test "security regression: an endpoint can set SameSite, Secure and the cookie's age" do
    attributes = cookie_attributes(remember(CustomEndpoint))

    assert "samesite=strict" in attributes
    assert "secure" in attributes
    assert "max-age=600" in attributes
  end

  test "security regression: Secure can be turned on in the running system's configuration" do
    config = Application.fetch_env!(:arbor_web, Endpoint)
    secure = Keyword.put(config, :session_options, secure: true)
    Endpoint.config_change([{Endpoint, secure}], [])

    attributes = cookie_attributes(remember(Endpoint))

    assert "secure" in attributes
    assert "samesite=lax" in attributes
  end

  test "the cookie is Secure without being told when the connection itself is HTTPS" do
    assert "secure" in cookie_attributes(remember(Endpoint, "https://localhost"))
  end

  defp remember(endpoint, origin \\ "http://localhost"),
    do: endpoint.call(conn(:get, origin <> "/?remember=" <> @secret), [])

  defp cookie_attributes(conn) do
    [header] = Plug.Conn.get_resp_header(conn, "set-cookie")
    [_name_and_value | attributes] = String.split(header, "; ")
    Enum.map(attributes, &String.downcase/1)
  end

  # Everything in a cookie value that can be read without a key.
  defp readable(cookie) do
    cookie
    |> String.split(".")
    |> Enum.map_join(fn part ->
      case Base.url_decode64(part, padding: false) do
        {:ok, decoded} -> part <> decoded
        :error -> part
      end
    end)
  end
end
