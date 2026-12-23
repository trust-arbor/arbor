defmodule Arbor.Dashboard.OidcReturnToSecurityRegressionTest do
  # Post-login open redirect. `OidcAuth` remembers where an unauthenticated
  # browser was heading (`return_to`) and sends it there once the provider
  # callback succeeds. That value is attacker-influenced on both sides: it is
  # written from the raw request target of an unauthenticated request and read
  # back out of the session cookie. `GET //evil.example/x` used to finish a
  # genuine login with `location: //evil.example/x`, which a browser follows to
  # another host.
  #
  # The two halves of the fix are pinned separately, so removing either one
  # fails here, and one flow is driven end to end over a real socket:
  #
  #   * write time: what an unauthenticated request stores,
  #   * read time: what the callback does with a value already in the session,
  #   * the wire: a real HTTP request line through the real endpoint, then the
  #     callback, with nothing but the session cookie carried in between.
  #
  # The "guard" tests pass with or without the fix. They keep the gate from
  # being satisfied by refusing everything: ordinary deep links must survive.
  #
  # NOT async: like the other dashboard OIDC tests this mutates the global
  # `:arbor_capabilities` OIDC environment.
  use ExUnit.Case, async: false

  import Plug.Conn
  import Plug.Test

  alias Arbor.Dashboard.OidcAuth
  alias Arbor.Security
  alias Arbor.Security.OIDC.IdentityStore
  alias Arbor.Security.TestOIDC

  @moduletag :fast

  @nonce "dashboard-return-to-nonce"

  # What `/auth/login` leaves in the session before the provider round trip.
  @login_in_flight %{
    "oidc_state" => "state",
    "oidc_nonce" => @nonce,
    "oidc_code_verifier" => String.duplicate("v", 43)
  }

  # Request targets in the shape the Cowboy adapter gives the plug: an
  # origin-form target is copied into `request_path` byte for byte. The "write
  # time" tests put these into the conn directly; only the two targets in the
  # "real socket" describe are sent over HTTP. The newline row is plug-level
  # only: the pinned Cowboy answers 400 to a request line with a bare LF, so
  # that one never arrives over HTTP/1.1. It stays because this gate should not
  # depend on which bytes the server in front of it happens to refuse.
  @hostile_request_targets [
    {"a protocol-relative", "//evil.example/x", ""},
    {"a protocol-relative with a query", "//evil.example/x", "next=1"},
    {"a bare protocol-relative", "//evil.example", ""},
    {"a triple-slash", "///evil.example/x", ""},
    {"a backslash", "/\\evil.example", ""},
    {"a backslash-then-slash", "/\\/evil.example", ""},
    {"a double-backslash", "/\\\\evil.example", ""},
    {"a tab-separated", "/\t/evil.example", ""},
    {"a newline-separated", "/\n/evil.example", ""},
    # Refused by Phoenix's own local-redirect guard, so refused here too.
    {"a percent-encoded-tab", "/%09/evil.example", ""}
  ]

  # Values planted straight into the session, bypassing the write-time check.
  @hostile_session_values [
    {"an absolute https URL", "https://evil.example"},
    {"an absolute https URL with a local-looking path", "https://evil.example/agents?tab=memory"},
    {"an absolute http URL", "http://evil.example/"},
    {"a protocol-relative host", "//evil.example/x"},
    {"a triple-slash host", "///evil.example/x"},
    {"a backslash host", "/\\evil.example"},
    {"a backslash deeper in the path", "/agents\\..\\evil.example"},
    {"a scheme without slashes", "javascript:alert(document.domain)"},
    {"a relative path", "evil.example/x"},
    {"an empty string", ""},
    {"a tab control character", "/\t/evil.example"},
    {"a percent-encoded tab after a slash", "/%09/evil.example"},
    {"a leading tab", "\t//evil.example"},
    {"a leading space", " //evil.example"},
    {"a CRLF header injection", "/agents\r\nlocation: https://evil.example"},
    {"a NUL byte", "/agents\0//evil.example"},
    {"a DEL control character", "/\x7F/evil.example"},
    {"a C1 control character", "/\u0085/evil.example"},
    {"an invalid UTF-8 byte", <<"/", 0xFF, "/evil.example">>},
    {"a list", ["//evil.example/x"]},
    {"a map", %{"to" => "//evil.example/x"}},
    {"an integer", 42}
  ]

  # Raw "[", "]" and "|" are what a browser really sends in a query string, and
  # a strict RFC 3986 parser would refuse them.
  @local_deep_links [
    {"/agents", "tab=memory"},
    {"/", ""},
    {"/console", ""},
    {"/conversation/agent_selected", ""},
    {"/chat", "agent_id=agent_target"},
    {"/memory/agent_abc", "view=graph&q=a%20b%2Fc&filter%5Bstatus%5D=open"},
    {"/agents", "filter[status]=open&q=a|b&next=/console"}
  ]

  defmodule TokenHTTP do
    @behaviour Arbor.Common.OAuth.HttpClient
    def request(_request) do
      {:ok,
       %Arbor.Common.OAuth.HttpClient.Response{
         status: 200,
         headers: [{"content-type", "application/json"}],
         body: Jason.encode!(%{"id_token" => Process.get(:dashboard_return_to_id_token)})
       }}
    end
  end

  # Same stubbed provider as oidc_conversation_identity_test.exs: a locally
  # signed ID token, a JWKS fixture and a token endpoint that never leaves the
  # test process.
  setup do
    :ok = Arbor.Security.TestBootstrap.start!()

    uid = System.unique_integer([:positive, :monotonic])
    root = Path.join(System.tmp_dir!(), "arbor-dashboard-return-to-#{uid}")
    File.mkdir_p!(root)

    env =
      Map.new(
        [:oidc, :master_key_path, :session_token_secret],
        &{&1, Application.fetch_env(:arbor_capabilities, &1)}
      )

    previous_home = System.get_env("ARBOR_HOME")
    System.put_env("ARBOR_HOME", root)
    Application.put_env(:arbor_capabilities, :master_key_path, Path.join(root, "master.key"))

    Application.put_env(
      :arbor_capabilities,
      :session_token_secret,
      "dashboard-return-to-regression-secret"
    )

    if Process.whereis(:arbor_security_signing_keys) == nil do
      start_supervised!(
        {Arbor.Security.AuthorityStore,
         name: :arbor_security_signing_keys,
         backend: nil,
         namespace: "signing_keys",
         hydration_limit: 100}
      )
    end

    if Process.whereis(:arbor_user_config) == nil do
      start_supervised!({Arbor.Persistence.BufferedStore, name: :arbor_user_config, backend: nil})
    end

    issuer = "https://dashboard-return-to.example/#{uid}"

    claims = %{
      "iss" => issuer,
      "sub" => "operator",
      "aud" => "dashboard",
      "nonce" => @nonce,
      "iat" => System.os_time(:second),
      "exp" => System.os_time(:second) + 3600
    }

    key = JOSE.JWK.generate_key({:ec, :secp256r1})
    {_, private} = JOSE.JWK.to_map(key)
    {_, public} = JOSE.JWK.to_public_map(key)
    kid = "dashboard-return-to-key"
    signer = Joken.Signer.create("ES256", private, %{"kid" => kid})
    {:ok, token} = Joken.Signer.sign(claims, signer)
    Process.put(:dashboard_return_to_id_token, token)

    provider = %{
      issuer: issuer,
      client_id: "dashboard",
      http_client: TokenHTTP,
      endpoints: %{token_endpoint: issuer <> "/token"}
    }

    :ok =
      TestOIDC.put_jwks(
        provider,
        %{"keys" => [Map.merge(public, %{"alg" => "ES256", "kid" => kid})]}
      )

    Application.put_env(:arbor_capabilities, :oidc, providers: [provider])
    subject = IdentityStore.derive_agent_id(claims)

    on_exit(fn ->
      _ = Security.deregister_identity_fixture(subject)

      if Process.whereis(:arbor_security_signing_keys),
        do: Arbor.Security.TestSigningKeys.delete(subject)

      :ok = TestOIDC.delete_jwks(provider)

      Enum.each(env, fn
        {key, {:ok, value}} -> Application.put_env(:arbor_capabilities, key, value)
        {key, :error} -> Application.delete_env(:arbor_capabilities, key)
      end)

      if previous_home,
        do: System.put_env("ARBOR_HOME", previous_home),
        else: System.delete_env("ARBOR_HOME")

      File.rm_rf!(root)
    end)

    %{subject: subject}
  end

  describe "write time" do
    for {label, path, query} <- @hostile_request_targets do
      test "security regression: #{label} request target is neither stored nor followed after login",
           %{subject: subject} do
        first = unauthenticated_get(unquote(path), unquote(query))

        assert first.halted
        assert first.status == 302
        assert get_resp_header(first, "location") == ["/auth/login"]

        assert get_session(first, "return_to") == "/",
               "an unauthenticated request stored a post-login destination the gate must refuse: " <>
                 inspect(get_session(first, "return_to"))

        first |> get_session() |> callback() |> assert_lands_on_dashboard_root(subject)
      end
    end
  end

  describe "read time" do
    for {label, value} <- @hostile_session_values do
      test "security regression: #{label} planted in the session is not followed after login",
           %{subject: subject} do
        %{"return_to" => unquote(Macro.escape(value))}
        |> callback()
        |> assert_lands_on_dashboard_root(subject)
      end
    end

    test "security regression guard: a login with no stored destination lands on the dashboard root",
         %{subject: subject} do
      %{} |> callback() |> assert_lands_on_dashboard_root(subject)
    end
  end

  describe "legitimate deep links" do
    test "security regression guard: ordinary local deep links still round-trip through login",
         %{subject: subject} do
      for {path, query} <- @local_deep_links do
        expected = if query == "", do: path, else: path <> "?" <> query
        first = unauthenticated_get(path, query)

        assert get_resp_header(first, "location") == ["/auth/login"]
        assert get_session(first, "return_to") == expected

        done = first |> get_session() |> callback()

        assert done.status == 302
        assert get_resp_header(done, "location") == [expected]
        assert get_session(done, "agent_id") == subject
      end
    end
  end

  describe "through the dashboard endpoint on a real socket" do
    setup do
      previous = Application.fetch_env(:arbor_dashboard, :require_auth)
      Application.put_env(:arbor_dashboard, :require_auth, false)
      listener = {__MODULE__, make_ref()}

      on_exit(fn ->
        Plug.Cowboy.shutdown(listener)

        case previous do
          {:ok, value} -> Application.put_env(:arbor_dashboard, :require_auth, value)
          :error -> Application.delete_env(:arbor_dashboard, :require_auth)
        end
      end)

      {:ok, _} =
        Plug.Cowboy.http(Arbor.Dashboard.Endpoint, [], ref: listener, ip: {127, 0, 0, 1}, port: 0)

      %{port: :ranch.get_port(listener)}
    end

    for {label, target} <- [
          {"GET //evil.example/x", "//evil.example/x"},
          {"GET /\\evil.example", "/\\evil.example"}
        ] do
      test "security regression: #{label} on the wire cannot steer the post-login redirect",
           %{port: port, subject: subject} do
        port
        |> wire_get(unquote(target))
        |> session_cookie_after_login_redirect()
        |> endpoint_callback()
        |> assert_lands_on_dashboard_root(subject)
      end
    end

    test "security regression guard: GET /agents?tab=memory on the wire still returns there after login",
         %{port: port, subject: subject} do
      done =
        port
        |> wire_get("/agents?tab=memory")
        |> session_cookie_after_login_redirect()
        |> endpoint_callback()

      assert done.status == 302
      assert get_resp_header(done, "location") == ["/agents?tab=memory"]
      assert get_session(done, "agent_id") == subject
    end
  end

  # The callback really succeeded (this is the freshly authenticated operator)
  # and the only place the browser is sent is the dashboard root.
  defp assert_lands_on_dashboard_root(conn, subject) do
    assert conn.status == 302
    assert get_session(conn, "agent_id") == subject

    assert get_resp_header(conn, "location") == ["/"],
           "the post-login redirect did not fall back to the dashboard root: " <>
             inspect(get_resp_header(conn, "location"))

    refute get_session(conn, "return_to")
  end

  # Shape the conn the way the Cowboy adapter does (Plug.Cowboy.Conn.conn/1):
  # the request target lands in `request_path` verbatim. `conn(:get,
  # "//evil.example/x")` cannot express that, because the Plug test adapter
  # runs its argument through `URI.parse/1` and turns it into host
  # "evil.example" plus path "/x".
  defp unauthenticated_get(path, query) do
    %{
      conn(:get, "/")
      | request_path: path,
        path_info: String.split(path, "/", trim: true),
        query_string: query
    }
    |> init_test_session(%{})
    |> OidcAuth.call([])
  end

  defp callback(session) do
    conn(:get, "/auth/callback?code=code&state=state")
    |> init_test_session(Map.merge(session, @login_in_flight))
    |> OidcAuth.call([])
  end

  # The session cookie is the only thing carried over from the wire request, so
  # `return_to` reaches the callback exactly as the endpoint signed it.
  defp endpoint_callback(cookie) do
    conn(:get, "http://localhost/auth/callback?code=code&state=state")
    |> put_req_header("cookie", cookie)
    |> init_test_session(@login_in_flight)
    |> Arbor.Dashboard.Endpoint.call([])
  end

  defp session_cookie_after_login_redirect(head) do
    assert head =~ ~r{\AHTTP/1\.1 302 }
    assert wire_header(head, "location") == ["/auth/login"]
    assert [set_cookie] = wire_header(head, "set-cookie")

    set_cookie |> String.split(";", parts: 2) |> hd()
  end

  defp wire_get(port, target) do
    {:ok, socket} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false], 5_000)

    try do
      :ok =
        :gen_tcp.send(socket, [
          "GET ",
          target,
          " HTTP/1.1\r\nhost: 127.0.0.1:",
          Integer.to_string(port),
          "\r\nconnection: close\r\n\r\n"
        ])

      read_head(socket, <<>>)
    after
      :gen_tcp.close(socket)
    end
  end

  defp read_head(socket, bytes) when byte_size(bytes) <= 16_384 do
    case :binary.split(bytes, "\r\n\r\n") do
      [head, _body] ->
        head

      [_incomplete] ->
        {:ok, more} = :gen_tcp.recv(socket, 0, 5_000)
        read_head(socket, bytes <> more)
    end
  end

  defp wire_header(head, name) do
    for line <- String.split(head, "\r\n"),
        [key, value] <- [String.split(line, ":", parts: 2)],
        String.downcase(key) == name,
        do: String.trim(value)
  end
end
