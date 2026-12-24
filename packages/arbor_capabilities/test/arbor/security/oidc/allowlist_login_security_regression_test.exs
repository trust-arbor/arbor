defmodule Arbor.Security.OIDC.AllowlistLoginSecurityRegressionTest do
  @moduledoc """
  Logging in with the allowlist in force.

  Who may log in stands in the same provider entry as the issuer and the client
  ID. The protocol adapter refuses entries with settings it does not know, so an
  entry with an allowlist could not even build the login address. That left one
  way to make single sign-on work at all: opening registration to everybody the
  provider knows.

  No other test notices, because `config/test.exs` opens registration.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Arbor.Common.SensitiveData
  alias Arbor.Security
  alias Arbor.Security.OIDC
  alias Arbor.Security.OIDCTestHelper
  alias Arbor.Security.SigningKeyStore

  @moduletag :fast

  @redirect_uri "http://localhost:4001/auth/callback"

  defmodule TokenHTTP do
    @behaviour Arbor.Common.OAuth.HttpClient
    def request(_request) do
      {:ok,
       %Arbor.Common.OAuth.HttpClient.Response{
         status: 200,
         headers: [{"content-type", "application/json"}],
         body: Jason.encode!(%{"id_token" => "from-the-provider"})
       }}
    end
  end

  setup do
    for key <- [:oidc_registration_mode, :oidc] do
      previous = Application.fetch_env(:arbor_capabilities, key)

      on_exit(fn ->
        case previous do
          {:ok, value} -> Application.put_env(:arbor_capabilities, key, value)
          :error -> Application.delete_env(:arbor_capabilities, key)
        end
      end)
    end

    Application.put_env(:arbor_capabilities, :oidc_registration_mode, :allowlist)
    Application.put_env(:arbor_capabilities, :oidc, providers: [])
    :ok
  end

  describe "a provider entry with an allowlist" do
    for {label, lists} <- [
          {"of subjects", %{allowed_subjects: ["listed-person"]}},
          {"of e-mail domains", %{allowed_email_domains: ["listed.example"]}},
          {"with string keys",
           %{
             "allowed_subjects" => ["listed-person"],
             "allowed_email_domains" => ["listed.example"]
           }}
        ] do
      test "security regression: an allowlist #{label} does not stop the login" do
        entry = Map.merge(protocol_entry(), unquote(Macro.escape(lists)))

        assert {:ok, url, verifier} =
                 OIDC.build_authorize_url(entry, @redirect_uri, OIDC.generate_state(),
                   nonce: OIDC.generate_nonce()
                 )

        refute url =~ "listed", "the login address tells the provider who is on the list"

        assert {:ok, %{"id_token" => "from-the-provider"}} =
                 OIDC.exchange_code(entry, "code", @redirect_uri, verifier)
      end
    end

    test "security regression guard: any other unknown setting still stops it" do
      entry = Map.put(protocol_entry(), :allowed_subject, ["a-misspelt-setting"])

      assert {:error, {:invalid_provider, :unknown_key}} =
               OIDC.build_authorize_url(entry, @redirect_uri, OIDC.generate_state())
    end
  end

  test "security regression guard: the list is checked at every login, not only the first" do
    person = a_person()
    allow(person, [person.claims["sub"]])

    assert {:ok, human_id, authority} = OIDC.authenticate_token(person.id_token, person.provider)
    assert human_id == person.identity.agent_id
    :ok = Security.close_signing_authority(authority)

    assert {:ok, ^human_id, authority} = OIDC.authenticate_token(person.id_token, person.provider)
    :ok = Security.close_signing_authority(authority)

    allow(person, ["somebody-else"])

    capture_log(fn ->
      assert {:error,
              {:registration_failed, {:registration_denied, :oidc_subject_not_allowlisted}}} =
               OIDC.authenticate_token(person.id_token, person.provider)
    end)
  end

  test "security regression: a refused login leaves no key behind" do
    person = a_person()
    allow(person, ["somebody-else"])
    refused_login(person)

    assert {:error, :no_signing_key} =
             SigningKeyStore.load_public_identity_fixture(person.identity.agent_id)

    allow(person, [person.claims["sub"]])
    assert {:ok, human_id, authority} = OIDC.authenticate_token(person.id_token, person.provider)
    :ok = Security.close_signing_authority(authority)
    assert {:ok, _identity} = SigningKeyStore.load_public_identity_fixture(human_id)
  end

  test "security regression: a login does not replace a key that cannot be read" do
    person = a_person()
    allow(person, [person.claims["sub"]])
    assert {:ok, human_id, authority} = OIDC.authenticate_token(person.id_token, person.provider)
    :ok = Security.close_signing_authority(authority)
    keys = public_keys(human_id)

    # The store stands still until the login has given up reading (after 5 seconds).
    store = Process.whereis(:arbor_security_signing_keys)
    :ok = :sys.suspend(store)
    login = Task.async(fn -> OIDC.authenticate_token(person.id_token, person.provider) end)

    try do
      wait_for_the_end_or_a_second_request(login, store)
    after
      :sys.resume(store)
    end

    assert {:error, _reason} = Task.await(login, 30_000)
    assert public_keys(human_id) == keys

    assert {:ok, ^human_id, authority} = OIDC.authenticate_token(person.id_token, person.provider)
    :ok = Security.close_signing_authority(authority)
  end

  describe "the log after a refusal" do
    test "security regression: it names what the operator has to add" do
      person =
        a_person(
          subject: "163840776835432705",
          claim_overrides: %{"email" => "ada@listed.example", "email_verified" => true}
        )

      allow(person, [])

      # A running Arbor filters its log, and the hint has to survive that.
      log = person |> refused_login() |> SensitiveData.redact()

      assert log =~ ~s(subject "163840776835432705")
      assert log =~ ~s(e-mail domain "listed.example" \(verified\))
      assert log =~ "OIDC_ALLOWED_SUBJECTS"
      assert log =~ "OIDC_ALLOWED_EMAIL_DOMAINS"
    end

    test "security regression: an unverified address is marked, and cannot add lines of its own" do
      person =
        a_person(claim_overrides: %{"email" => "eve@listed.example\n[error] forged log line"})

      Application.put_env(:arbor_capabilities, :oidc,
        providers: [Map.put(person.provider, :allowed_email_domains, ["listed.example"])]
      )

      log = refused_login(person)

      assert log =~ ~s("listed.example\\n[error] forged log line" \(not verified\))
      refute log =~ "\n[error] forged log line"
    end

    test "security regression: it says so when the account has no e-mail address" do
      person = a_person(claim_overrides: %{"email" => nil})
      allow(person, [])

      assert refused_login(person) =~ "e-mail domain none (not verified)"
    end
  end

  defp protocol_entry do
    issuer = "https://allowlist-login.example/#{System.unique_integer([:positive])}"

    %{
      issuer: issuer,
      client_id: "dashboard",
      http_client: TokenHTTP,
      endpoints: %{
        authorization_endpoint: issuer <> "/authorize",
        token_endpoint: issuer <> "/token"
      }
    }
  end

  defp a_person(opts \\ []) do
    person = OIDCTestHelper.issue_identity(opts)

    on_exit(fn ->
      person.cleanup.()
      _ = Security.deregister_identity_fixture(person.identity.agent_id)
      _ = Arbor.Security.TestSigningKeys.delete(person.identity.agent_id)
    end)

    person
  end

  defp public_keys(human_id) do
    assert {:ok, identity} = SigningKeyStore.load_public_identity_fixture(human_id)
    {identity.public_key, identity.encryption_public_key}
  end

  # The first request is the read. A second one would store a new key.
  defp wait_for_the_end_or_a_second_request(login, store) do
    {:message_queue_len, requests} = Process.info(store, :message_queue_len)

    if Process.alive?(login.pid) and requests < 2 do
      Process.sleep(20)
      wait_for_the_end_or_a_second_request(login, store)
    end
  end

  defp allow(person, subjects) do
    Application.put_env(:arbor_capabilities, :oidc,
      providers: [Map.put(person.provider, :allowed_subjects, subjects)]
    )
  end

  defp refused_login(person) do
    capture_log(fn ->
      assert {:error,
              {:registration_failed, {:registration_denied, :oidc_subject_not_allowlisted}}} =
               OIDC.authenticate_token(person.id_token, person.provider)
    end)
  end
end
