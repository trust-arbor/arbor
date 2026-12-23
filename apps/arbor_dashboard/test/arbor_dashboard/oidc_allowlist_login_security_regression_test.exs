defmodule Arbor.Dashboard.OidcAllowlistLoginSecurityRegressionTest do
  # Single sign-on with the allowlist in force, as it is everywhere outside the
  # tests: `config/test.exs` opens registration, so every other login test here
  # runs without it. An entry with an allowlist used to answer 502 to every
  # login, and one without refused everybody. Opening registration to all of the
  # provider's accounts was the only setting that let anybody in.
  #
  # NOT async: changes the global OIDC settings.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog
  import Plug.Conn, only: [get_resp_header: 2, get_session: 2]

  alias Arbor.Dashboard.TestBrowser

  @moduletag :fast

  setup do
    subject = TestBrowser.start_stubbed_provider!()
    TestBrowser.start_pubsub!()

    previous = Application.fetch_env(:arbor_capabilities, :oidc_registration_mode)
    Application.put_env(:arbor_capabilities, :oidc_registration_mode, :allowlist)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:arbor_capabilities, :oidc_registration_mode, value)
        :error -> Application.delete_env(:arbor_capabilities, :oidc_registration_mode)
      end
    end)

    %{subject: subject}
  end

  test "security regression: with an allowlist the login still leads to the provider" do
    issuer = allow_subjects(["operator"])

    login = TestBrowser.request(:get, "/auth/login", nil)

    assert login.status == 302, "expected the provider's login page, got: #{login.resp_body}"
    assert [location] = get_resp_header(login, "location")
    assert String.starts_with?(location, issuer <> "/authorize?")
  end

  test "security regression: a person on the allowlist gets in", %{subject: subject} do
    allow_subjects(["somebody-else", "operator"])

    done = TestBrowser.log_in()

    assert get_session(done, "agent_id") == subject
    assert TestBrowser.request(:get, "/", done).status == 200
  end

  test "security regression: a person who is not on it stays out and learns why" do
    allow_subjects(["somebody-else"])

    {refused, log} = with_log(fn -> TestBrowser.attempt_login() end)

    assert refused.status == 403
    assert refused.resp_body =~ "not on the list"
    assert log =~ ~s(subject "operator")

    refute get_session(refused, "agent_id")
    refute get_session(refused, "session_token")

    page = TestBrowser.request(:get, "/", refused)
    assert page.status == 302
    assert get_resp_header(page, "location") == ["/auth/login"]
  end

  # The stubbed provider is reached through its token endpoint alone. The login
  # page needs an address too, or the dashboard would go looking for one.
  defp allow_subjects(subjects) do
    [entry] = Application.fetch_env!(:arbor_capabilities, :oidc)[:providers]

    entry =
      entry
      |> put_in([:endpoints, :authorization_endpoint], entry.issuer <> "/authorize")
      |> Map.put(:allowed_subjects, subjects)

    Application.put_env(:arbor_capabilities, :oidc, providers: [entry])
    entry.issuer
  end
end
