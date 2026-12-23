defmodule Arbor.Dashboard.AuthTest do
  # async: false — toggles :arbor_dashboard app env (auth credentials).
  use ExUnit.Case, async: false
  import Plug.Test
  import Plug.Conn

  alias Arbor.Dashboard.Auth

  @moduletag :fast
  @opts Auth.init([])

  setup do
    prev_user = Application.get_env(:arbor_dashboard, :auth_user)
    prev_pass = Application.get_env(:arbor_dashboard, :auth_pass)

    on_exit(fn ->
      restore(:auth_user, prev_user)
      restore(:auth_pass, prev_pass)
    end)

    :ok
  end

  defp restore(key, nil), do: Application.delete_env(:arbor_dashboard, key)
  defp restore(key, val), do: Application.put_env(:arbor_dashboard, key, val)

  defp basic(user, pass), do: "Basic " <> Base.encode64("#{user}:#{pass}")

  # H6 (2026-02-16 review): the dashboard BasicAuth plug must ENFORCE configured
  # credentials and compare them in constant time (Plug.Crypto.secure_compare).
  #
  # Scope note: the constant-time property itself can't be asserted behaviorally
  # — a regression from secure_compare back to `==` is invisible to a functional
  # test (both reject wrong creds). These tests guard the *enforcement* behavior
  # (configured creds → wrong/missing credentials are rejected; correct pass),
  # which catches the larger regression class of the auth check being weakened or
  # removed. The constant-time comparison remains a code-review invariant.
  describe "H6: dashboard basic-auth enforcement (regression)" do
    setup do
      Application.put_env(:arbor_dashboard, :auth_user, "arbor")
      Application.put_env(:arbor_dashboard, :auth_pass, "s3cret")
      :ok
    end

    test "security regression (H6): correct credentials are allowed through" do
      conn =
        conn(:get, "/")
        |> put_req_header("authorization", basic("arbor", "s3cret"))
        |> Auth.call(@opts)

      refute conn.halted, "correct credentials must pass the auth plug"
    end

    test "security regression (H6): a wrong password is rejected (401)" do
      conn =
        conn(:get, "/")
        |> put_req_header("authorization", basic("arbor", "wrong"))
        |> Auth.call(@opts)

      assert conn.halted and conn.status == 401,
             "wrong password must be rejected — H6 regression. Got halted=#{conn.halted}, status=#{conn.status}"
    end

    test "security regression (H6): a wrong username is rejected (401)" do
      conn =
        conn(:get, "/")
        |> put_req_header("authorization", basic("intruder", "s3cret"))
        |> Auth.call(@opts)

      assert conn.halted and conn.status == 401
    end

    test "security regression (H6): a request with no credentials is rejected (401)" do
      conn = conn(:get, "/") |> Auth.call(@opts)

      assert conn.halted and conn.status == 401,
             "missing credentials must be rejected when auth is configured — H6 regression"
    end
  end

  # When `require_auth` was on and no credentials were configured, the plug
  # compared the request with a fixed pair and so accepted
  # `__blocked__:__blocked__`. A password without a user name counted as no
  # credentials at all, which left a dev dashboard open although the documented
  # user name default says it is protected.
  describe "partly configured or unconfigured credentials" do
    setup :clear_dashboard_credentials

    test "security regression: require_auth without a password refuses the old __blocked__ pair" do
      Application.put_env(:arbor_dashboard, :require_auth, true)

      assert_refused(request("__blocked__", "__blocked__"))
    end

    test "security regression: require_auth without a password refuses every credential" do
      Application.put_env(:arbor_dashboard, :require_auth, true)

      for user <- [nil, "", "admin"] do
        put_or_delete(:auth_user, user)

        assert_refused(Auth.call(conn(:get, "/"), @opts))

        for given_user <- ["", "admin", "arbor", "__blocked__"],
            given_pass <- ["", "admin", "arbor", "nil", "__blocked__"] do
          assert_refused(request(given_user, given_pass))
        end
      end
    end

    # No password could be right here, so asking the browser for one would only
    # loop. OidcAuth answers its own unconfigured case the same way.
    test "require_auth without a password answers 503 and names the missing setting" do
      Application.put_env(:arbor_dashboard, :require_auth, true)

      conn = Auth.call(conn(:get, "/"), @opts)

      assert conn.halted
      assert conn.status == 503
      assert conn.resp_body =~ "DASHBOARD_PASS"
      assert get_resp_header(conn, "www-authenticate") == []
    end

    test "security regression: a blank password is never accepted as a password" do
      Application.put_env(:arbor_dashboard, :auth_pass, "")

      # With auth required, blank means "not configured".
      Application.put_env(:arbor_dashboard, :require_auth, true)
      assert_refused(request("arbor", ""))
      Application.put_env(:arbor_dashboard, :auth_user, "admin")
      assert_refused(request("admin", ""))

      # `DASHBOARD_USER=admin` with `DASHBOARD_PASS=` left blank asked for
      # credentials before, so it must not fall open now.
      Application.put_env(:arbor_dashboard, :require_auth, false)
      assert_refused(request("admin", ""))
      assert_refused(Auth.call(conn(:get, "/"), @opts))
    end

    for {source, setting} <- [
          {"the application environment", :app},
          {"DASHBOARD_PASS", :system}
        ],
        require_auth? <- [false, true] do
      test "security regression: a password alone from #{source} protects the default user (require_auth: #{require_auth?})" do
        Application.put_env(:arbor_dashboard, :require_auth, unquote(require_auth?))

        case unquote(setting) do
          :app -> Application.put_env(:arbor_dashboard, :auth_pass, "s3cret")
          :system -> System.put_env("DASHBOARD_PASS", "s3cret")
        end

        assert_challenged(Auth.call(conn(:get, "/"), @opts))
        assert_challenged(request("arbor", "wrong"))
        assert_challenged(request("arbor", ""))
        assert_challenged(request("", "s3cret"))
        assert_challenged(request("admin", "s3cret"))
        assert_challenged(request("__blocked__", "__blocked__"))

        refute request("arbor", "s3cret").halted
      end
    end

    # Whoever sets a user name expects a login. Without a password the dashboard
    # stayed open and nothing said so.
    test "security regression: a user name without a password refuses every request" do
      Application.put_env(:arbor_dashboard, :require_auth, false)
      System.put_env("DASHBOARD_USER", "admin")

      conn = Auth.call(conn(:get, "/"), @opts)
      assert_refused(conn)
      assert conn.resp_body =~ "DASHBOARD_PASS"
      assert_refused(request("admin", ""))

      System.delete_env("DASHBOARD_USER")
      Application.put_env(:arbor_dashboard, :auth_user, "admin")
      assert_refused(Auth.call(conn(:get, "/"), @opts))
    end

    test "security regression: a blank user name still means the default user" do
      Application.put_env(:arbor_dashboard, :auth_user, "")
      Application.put_env(:arbor_dashboard, :auth_pass, "s3cret")

      assert_challenged(request("", "s3cret"))
      refute request("arbor", "s3cret").halted
    end

    test "security regression: a password alone gates the mounted dashboard endpoint" do
      Application.put_env(:arbor_dashboard, :auth_pass, "s3cret")
      # Cleared for the reason ConnCase gives: a developer's .env must not
      # turn these requests into OIDC redirects.
      oidc = Application.fetch_env(:arbor_capabilities, :oidc)
      Application.put_env(:arbor_capabilities, :oidc, [])
      on_exit(fn -> restore_env(:arbor_capabilities, :oidc, oidc) end)

      denied = Arbor.Dashboard.Endpoint.call(conn(:get, "http://localhost/settings"), [])
      assert_challenged(denied)

      allowed =
        conn(:get, "http://localhost/settings")
        |> put_req_header("authorization", basic("arbor", "s3cret"))
        |> Arbor.Dashboard.Endpoint.call([])

      assert allowed.status == 200
    end

    test "security regression guard: with nothing configured the local dev dashboard stays open" do
      Application.put_env(:arbor_dashboard, :require_auth, false)
      refute Auth.call(conn(:get, "/"), @opts).halted

      # A template line left blank is not a configured password.
      System.put_env("DASHBOARD_PASS", "")
      refute Auth.call(conn(:get, "/"), @opts).halted
    end
  end

  defp request(user, pass) do
    conn(:get, "/")
    |> put_req_header("authorization", basic(user, pass))
    |> Auth.call(@opts)
  end

  # A configured password was not presented: the browser is asked for it.
  defp assert_challenged(conn) do
    assert conn.halted
    assert conn.status == 401
    assert ["Basic " <> _] = get_resp_header(conn, "www-authenticate")
  end

  defp assert_refused(conn) do
    assert conn.halted,
           "a request got through although no password is configured: " <>
             inspect(get_req_header(conn, "authorization"))
  end

  # Both places the plug reads from, because runtime.exs copies a developer's
  # .env into the system environment before the tests start.
  defp clear_dashboard_credentials(_context) do
    app = Map.new([:auth_user, :auth_pass, :require_auth], &{&1, fetch_dashboard_env(&1)})
    system = Map.new(["DASHBOARD_USER", "DASHBOARD_PASS"], &{&1, System.get_env(&1)})

    on_exit(fn ->
      Enum.each(app, fn {key, previous} -> restore_env(:arbor_dashboard, key, previous) end)

      Enum.each(system, fn
        {name, nil} -> System.delete_env(name)
        {name, value} -> System.put_env(name, value)
      end)
    end)

    Enum.each(app, fn {key, _previous} -> Application.delete_env(:arbor_dashboard, key) end)
    Enum.each(system, fn {name, _previous} -> System.delete_env(name) end)
  end

  defp fetch_dashboard_env(key), do: Application.fetch_env(:arbor_dashboard, key)

  defp restore_env(app, key, {:ok, value}), do: Application.put_env(app, key, value)
  defp restore_env(app, key, :error), do: Application.delete_env(app, key)

  defp put_or_delete(key, nil), do: Application.delete_env(:arbor_dashboard, key)
  defp put_or_delete(key, value), do: Application.put_env(:arbor_dashboard, key, value)
end
