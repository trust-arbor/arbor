defmodule Arbor.Dashboard.TestBrowser do
  @moduledoc """
  The browser's side of a dashboard session, for tests that need all of it.

  `Phoenix.LiveViewTest` gives a LiveView the test conn as its connect info, so
  it skips what a browser's LiveView socket goes through: the origin check, the
  session cookie, the CSRF token and the disconnect topic. Every step here is a
  request to `Arbor.Dashboard.Endpoint`, and only cookies and page contents are
  carried from one step to the next.
  """

  import ExUnit.Assertions
  import ExUnit.Callbacks, only: [on_exit: 1, start_supervised!: 1]
  import Plug.Test

  alias Arbor.Dashboard.Endpoint
  alias Arbor.Security.OIDC.IdentityStore
  alias Arbor.Security.OIDCTestHelper
  alias Arbor.Security.TestOIDC

  @origin "http://localhost"
  @people_issuer "https://dashboard-test-people.example"
  @nonce "dashboard-test-browser-nonce"

  # What `/auth/login` leaves in the session before the provider round trip.
  @login_in_flight %{
    "oidc_state" => "state",
    "oidc_nonce" => @nonce,
    "oidc_code_verifier" => String.duplicate("v", 43)
  }

  defmodule TokenHTTP do
    @moduledoc false
    @behaviour Arbor.Common.OAuth.HttpClient

    def request(_request) do
      {:ok,
       %Arbor.Common.OAuth.HttpClient.Response{
         status: 200,
         headers: [{"content-type", "application/json"}],
         body: Jason.encode!(%{"id_token" => Process.get(:dashboard_test_browser_id_token)})
       }}
    end
  end

  @doc """
  Configure one stubbed OIDC provider for the calling test and undo it on exit.

  A locally signed ID token, a JWKS fixture and a token endpoint that never
  leaves the test process. Changes global environment: `async: false` only.
  Returns the principal that `log_in/1` authenticates.
  """
  def start_stubbed_provider! do
    :ok = Arbor.Security.TestBootstrap.start!()

    uid = System.unique_integer([:positive, :monotonic])
    root = Path.join(System.tmp_dir!(), "arbor-dashboard-test-browser-#{uid}")
    File.mkdir_p!(root)

    previous_home = System.get_env("ARBOR_HOME")
    System.put_env("ARBOR_HOME", root)

    previous =
      for {app, key} <- [
            {:arbor_capabilities, :oidc},
            {:arbor_capabilities, :master_key_path},
            {:arbor_capabilities, :session_token_secret},
            {:arbor_dashboard, :require_auth},
            {:arbor_dashboard, :session_auth_api}
          ],
          do: {app, key, Application.fetch_env(app, key)}

    Application.put_env(:arbor_capabilities, :master_key_path, Path.join(root, "master.key"))

    Application.put_env(
      :arbor_capabilities,
      :session_token_secret,
      "dashboard-test-browser-secret-32-bytes-minimum"
    )

    Application.put_env(:arbor_dashboard, :require_auth, false)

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

    issuer = "https://dashboard-test-browser.example/#{uid}"
    now = System.os_time(:second)

    claims = %{
      "iss" => issuer,
      "sub" => "operator",
      "aud" => "dashboard",
      "nonce" => @nonce,
      "iat" => now,
      "exp" => now + 3600
    }

    key = JOSE.JWK.generate_key({:ec, :secp256r1})
    {_, private} = JOSE.JWK.to_map(key)
    {_, public} = JOSE.JWK.to_public_map(key)
    kid = "dashboard-test-browser-key"
    signer = Joken.Signer.create("ES256", private, %{"kid" => kid})
    {:ok, id_token} = Joken.Signer.sign(claims, signer)
    Process.put(:dashboard_test_browser_id_token, id_token)

    provider = %{
      issuer: issuer,
      client_id: "dashboard",
      http_client: TokenHTTP,
      endpoints: %{token_endpoint: issuer <> "/token"}
    }

    jwks = %{"keys" => [Map.merge(public, %{"alg" => "ES256", "kid" => kid})]}
    :ok = TestOIDC.put_jwks(provider, jwks)
    Application.put_env(:arbor_capabilities, :oidc, providers: [provider])
    subject = IdentityStore.derive_agent_id(claims)

    on_exit(fn ->
      _ = Arbor.Security.deregister_identity_fixture(subject)

      if Process.whereis(:arbor_security_signing_keys),
        do: Arbor.Security.TestSigningKeys.delete(subject)

      :ok = TestOIDC.delete_jwks(provider)

      for {app, key, value} <- previous do
        case value do
          {:ok, value} -> Application.put_env(app, key, value)
          :error -> Application.delete_env(app, key)
        end
      end

      if previous_home,
        do: System.put_env("ARBOR_HOME", previous_home),
        else: System.delete_env("ARBOR_HOME")

      File.rm_rf!(root)
    end)

    subject
  end

  @doc """
  Register a person with a login provider's proof, for tests that put the
  session together themselves. The dashboard lets in nobody whom Arbor does not
  know or has suspended. Returns `person_id(name)`.
  """
  def register_person!(name) do
    :ok = Arbor.Security.TestBootstrap.start!()

    login = OIDCTestHelper.issue_identity(issuer: @people_issuer, subject: name)
    person = login.identity.agent_id
    :ok = Arbor.Security.register_oidc_identity(login.identity, login.id_token, login.provider)

    on_exit(fn ->
      _ = Arbor.Security.deregister_identity_fixture(person)
      login.cleanup.()
    end)

    person
  end

  @doc "The id `register_person!/1` gives to that name, always the same one."
  def person_id(name),
    do: IdentityStore.derive_agent_id(%{"iss" => @people_issuer, "sub" => name})

  @doc "Start the PubSub that LiveView sockets subscribe to, unless it is already up."
  def start_pubsub! do
    if Process.whereis(Arbor.Dashboard.PubSub) == nil,
      do: start_supervised!({Phoenix.PubSub, name: Arbor.Dashboard.PubSub})

    :ok
  end

  @doc """
  Finish a login at the stubbed provider and return the callback's response.

  Pass an earlier response to log in again in the same browser.
  """
  def log_in(previous \\ nil) do
    conn = attempt_login(previous)
    assert conn.status == 302
    conn
  end

  @doc "Like `log_in/1`, but for a login that the dashboard may refuse."
  def attempt_login(previous \\ nil) do
    :get
    |> conn(@origin <> "/auth/callback?code=code&state=state")
    |> carry_cookies(previous)
    |> init_test_session(@login_in_flight)
    |> Endpoint.call([])
  end

  @doc "One HTTP request with the cookies the browser holds after `previous`."
  def request(method, path, previous) do
    method |> conn(@origin <> path) |> carry_cookies(previous) |> Endpoint.call([])
  end

  @doc """
  Open the LiveView socket of a rendered page, as its script would.

  The calling process stands in for the transport process, so whatever is sent
  to the socket arrives in the test's mailbox.
  """
  def open_live_socket(page) do
    query = URI.encode_query(%{"vsn" => "2.0.0", "_csrf_token" => csrf_token(page)})

    # Set directly because Plug refuses put_req_header/3 for "host", and the
    # upgrade is only accepted with one.
    upgrade_headers = [
      {"host", "localhost"},
      {"origin", @origin},
      {"connection", "upgrade"},
      {"upgrade", "websocket"},
      {"sec-websocket-version", "13"},
      {"sec-websocket-key", "dGhlIHNhbXBsZSBub25jZQ=="}
    ]

    conn = :get |> conn(@origin <> "/live/websocket?" <> query) |> carry_cookies(page)
    conn = Endpoint.call(%{conn | req_headers: upgrade_headers ++ conn.req_headers}, [])

    assert conn.state == :upgraded,
           "the LiveView socket was refused: #{conn.status} #{inspect(conn.resp_body)}"

    [websocket: {Phoenix.LiveView.Socket, state, _opts}] = sent_upgrades(conn)
    {:ok, state} = Phoenix.LiveView.Socket.init(state)
    state
  end

  defp carry_cookies(conn, nil), do: conn
  defp carry_cookies(conn, previous), do: recycle_cookies(conn, previous)

  defp csrf_token(page) do
    assert page.status == 200

    [token] =
      page.resp_body
      |> Floki.parse_document!()
      |> Floki.attribute("meta[name=csrf-token]", "content")

    token
  end
end
